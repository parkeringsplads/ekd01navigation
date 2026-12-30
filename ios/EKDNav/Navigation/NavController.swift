import Foundation
import CoreLocation
import Combine

enum NavStatus: String {
    case idle = "Ingen navigation"
    case routing = "Beregner rute…"
    case navigating = "Navigatorer"
    case arrived = "Du er fremme"
}

/// Drives the navigation session: GPS → snap to route → maneuver distances →
/// periodic 0xF1 nav-data pushes to the display (PROTOCOL.md §8).
///
/// Timing constants (§8.3, §8.4, §11):
/// - push every 2000 ms while the app is foregrounded
/// - snap acceptance 30 m (implicit via 50 m off-route threshold + 3 misses)
/// - off route: 3 consecutive misses > 50 m → recalculate (30 s cooldown)
/// - arrival: remaining < 30 m → ARRIVE burst (§8.2)
@MainActor
final class NavController: NSObject, ObservableObject {

    @Published private(set) var status: NavStatus = .idle
    @Published private(set) var instructions: [RoutePlan.NavInstruction] = []
    @Published private(set) var remainingDistance: Double?
    @Published private(set) var routeCoordinates: [CLLocationCoordinate2D] = []
    @Published private(set) var destinationName: String = ""
    @Published private(set) var lastError: String?

    let locationManager = CLLocationManager()

    private let client: ECD01Client
    private var routePlan: RoutePlan?
    private var destination: CLLocationCoordinate2D?
    private var pushTimer: Timer?
    private var lastSnapArc: Double?
    private var consecutiveOffRoute = 0
    private var lastRerouteDate: Date?
    private var arrivalHandled = false
    private var cancellables = Set<AnyCancellable>()

    init(client: ECD01Client) {
        self.client = client
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest

        // §8.6: after a reconnect while navigating, resume pushing the last state.
        client.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in
                Task { @MainActor in
                    guard let self else { return }
                    if s == .connected, self.status == .navigating {
                        self.resumeNavStream()
                    }
                }
            }
            .store(in: &cancellables)
    }

    var isNavigating: Bool { status == .navigating || status == .routing }

    var currentLocation: CLLocation? {
        locationManager.location
    }

    func requestPermission() {
        locationManager.requestWhenInUseAuthorization()
    }

    // MARK: Session control

    func startNavigation(to coordinate: CLLocationCoordinate2D, name: String) {
        destination = coordinate
        destinationName = name
        lastError = nil
        arrivalHandled = false
        consecutiveOffRoute = 0
        lastRerouteDate = nil
        status = .routing

        guard let origin = locationManager.location else {
            // Wait for the first fix, then route.
            status = .idle
            lastError = "Venter på GPS-position — prøv igen når du har signal"
            return
        }
        Task { await fetchAndStartRoute(from: origin.coordinate) }
    }

    private func fetchAndStartRoute(from origin: CLLocationCoordinate2D) async {
        guard let dest = destination else { return }
        do {
            let service = RoutingService()
            let response = try await service.fetchRoute(from: origin, to: dest)
            guard let plan = RoutePlan.build(from: response) else {
                throw RoutingError.noRoute
            }
            routePlan = plan
            routeCoordinates = plan.coordinates
            lastSnapArc = nil
            status = .navigating
            client.log(.info, "Route: \(Int(plan.totalDistance)) m, \(plan.steps.count) steps")
            startLocationUpdates()
            startPushTimer()
            pushNow() // first frame immediately
        } catch {
            status = .idle
            lastError = error.localizedDescription
            client.log(.error, "Routing fejlede: \(error.localizedDescription)")
        }
    }

    func stopNavigation() {
        pushTimer?.invalidate()
        pushTimer = nil
        locationManager.stopUpdatingLocation()
        routePlan = nil
        routeCoordinates = []
        instructions = []
        remainingDistance = nil
        lastSnapArc = nil
        arrivalHandled = false
        status = .idle
        client.stopNavSession()
    }

    // MARK: Location updates

    private func startLocationUpdates() {
        locationManager.startUpdatingLocation()
    }

    // MARK: Push loop (§8.3: every 2000 ms while screen on)

    private func startPushTimer() {
        pushTimer?.invalidate()
        pushTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushNow() }
        }
    }

    private func resumeNavStream() {
        guard status == .navigating else { return }
        client.log(.info, "Genopfinder nav-stream efter reconnect (§8.6)")
        pushNow()
    }

    private func pushNow() {
        guard status == .navigating,
              client.status == .connected,
              let plan = routePlan,
              let s = lastSnapArc else { return }

        let instr = plan.upcomingManeuvers(from: s, count: 3)
        instructions = instr
        remainingDistance = max(0, plan.totalDistance - s)

        client.pushNav(
            curDist: Int(instr[0].distance), curMan: instr[0].maneuver,
            nextDist: Int(instr[1].distance), nextMan: instr[1].maneuver,
            nnextDist: Int(instr[2].distance), nnextMan: instr[2].maneuver,
            totalDist: Int(remainingDistance ?? 0)
        )
    }

    // MARK: Arrival (§8.2, §8.4)

    private func handleArrival() {
        guard !arrivalHandled else { return }
        arrivalHandled = true
        status = .arrived
        pushTimer?.invalidate()
        pushTimer = nil
        client.pushArrivalBurst() // 3× ARRIVE @500 ms, auto-stop 10 s later
    }

    // MARK: Reroute (§8.4)

    private func handleOffRoute() {
        consecutiveOffRoute += 1
        client.log(.info, "Off route — miss \(consecutiveOffRoute)/3")
        guard consecutiveOffRoute >= 3 else { return }
        let now = Date()
        if let last = lastRerouteDate, now.timeIntervalSince(last) < 30 { return } // 30 s cooldown
        lastRerouteDate = now
        consecutiveOffRoute = 0
        guard let dest = destination, let loc = locationManager.location else { return }
        client.log(.info, "Off route — beregner ruten forfra")
        Task { await fetchAndStartRoute(from: loc.coordinate) }
    }
}

// MARK: - CLLocationManagerDelegate

extension NavController: CLLocationManagerDelegate {

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, status == .navigating, let plan = routePlan else { return }

        if let snap = plan.snap(loc) {
            consecutiveOffRoute = 0
            lastSnapArc = snap.arcLength

            // Arrival threshold: remaining < 30 m (§8.4).
            let remaining = max(0, plan.totalDistance - snap.arcLength)
            if remaining < 30 {
                handleArrival()
            }
        } else {
            handleOffRoute()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        client.log(.error, "GPS-fejl: \(error.localizedDescription)")
    }
}