import SwiftUI
import MapKit
import CoreLocation

struct RideTab: View {
    @ObservedObject var client: ECD01Client
    @ObservedObject var nav: NavController

    @State private var query = ""
    @State private var isSearching = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if client.status != .connected {
                    ConnectionPanel(client: client)
                        .padding(.horizontal)
                        .padding(.top, 8)
                }

                destinationBar
                    .padding(.horizontal)
                    .padding(.top, 8)

                RouteMapView(route: nav.routeCoordinates)
                    .overlay(alignment: .top) {
                        if nav.isNavigating {
                            instructionBanner
                                .padding(.horizontal)
                                .padding(.top, 8)
                        }
                    }

                bottomBar
                    .padding()
            }
            .navigationTitle("Navigation")
        }
    }

    // MARK: Destination search

    private var destinationBar: some View {
        HStack {
            TextField("Søg destination…", text: $query)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.search)
                .onSubmit(searchDestination)
            Button {
                searchDestination()
            } label: {
                if isSearching {
                    ProgressView()
                } else {
                    Image(systemName: "magnifyingglass")
                }
            }
            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
        }
    }

    private func searchDestination() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !isSearching else { return }
        isSearching = true
        Task {
            defer { isSearching = false }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = text
            do {
                let response = try await MKLocalSearch(request: request).start()
                guard let item = response.mapItems.first,
                      let coord = item.placemark.location?.coordinate else {
                    client.log(.error, "Destination ikke fundet: \(text)")
                    return
                }
                nav.startNavigation(to: coord, name: item.name ?? text)
            } catch {
                client.log(.error, "Søgning fejlede: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Instruction banner

    private var instructionBanner: some View {
        VStack(spacing: 6) {
            if let first = nav.instructions.first {
                HStack(spacing: 12) {
                    Image(systemName: ManeuverMapper.symbol(first.maneuver))
                        .font(.system(size: 34, weight: .bold))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(formatDistance(first.distance))
                            .font(.title2.bold())
                        Text(ManeuverMapper.label(first.maneuver))
                            .font(.headline)
                        if let street = first.streetName {
                            Text(street)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                }
                let upcoming = Array(nav.instructions.dropFirst().prefix(2))
                if !upcoming.isEmpty {
                    HStack(spacing: 10) {
                        ForEach(Array(upcoming.enumerated()), id: \.offset) { _, instr in
                            HStack(spacing: 4) {
                                Image(systemName: ManeuverMapper.symbol(instr.maneuver))
                                    .font(.footnote)
                                Text("\(formatDistance(instr.distance)) · \(ManeuverMapper.label(instr.maneuver))")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                if let remaining = nav.remainingDistance {
                    Label(formatDistance(remaining), systemImage: "location")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if nav.status == .arrived {
                    Text("Du er fremme!")
                        .font(.footnote.bold())
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var bottomBar: some View {
        HStack {
            if let err = nav.lastError {
                Text(err)
                    .font(.footnote)
                    .foregroundStyle(.red)
                Spacer()
            }
            if nav.isNavigating {
                Button(role: .destructive) {
                    nav.stopNavigation()
                } label: {
                    Label("Stop navigation", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Text(client.status == .connected
                     ? "Klar — søg en destination"
                     : "Forbind til displayet for at navigere")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func formatDistance(_ meters: Double) -> String {
        if meters < 1000 {
            return "\(Int(meters.rounded())) m"
        }
        return String(format: "%.1f km", meters / 1000)
    }
}

// MARK: - Connection panel

struct ConnectionPanel: View {
    @ObservedObject var client: ECD01Client
    @State private var isConnecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(client.status.rawValue, systemImage: statusIcon)
                    .font(.headline)
                    .foregroundStyle(statusColor)
                Spacer()
                if client.status == .connected {
                    Button {
                        client.disconnect()
                    } label: {
                        Text("Afbryd")
                    }
                } else {
                    Button {
                        if client.status == .scanning {
                            client.stopScan()
                        } else {
                            isConnecting = false
                            client.startScan()
                        }
                    } label: {
                        Text(client.status == .scanning ? "Stop søgning" : "Søg efter EKD01")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(client.status == .connecting || client.status == .reconnecting)
                }
            }

            if client.status == .scanning {
                ForEach(client.discovered) { device in
                    Button {
                        isConnecting = true
                        Task {
                            defer { isConnecting = false }
                            try? await client.connectAndInitialize(deviceId: device.id)
                        }
                    } label: {
                        HStack {
                            Image(systemName: "bike")
                            Text(device.name)
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(isConnecting)
                }
                if client.discovered.isEmpty {
                    HStack {
                        ProgressView()
                        Text("Søger efter EKD01-displays…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if client.isInitializing {
                HStack {
                    ProgressView()
                    Text("Forbinder og initialiserer display…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if let info = client.deviceInfo.modelName ?? client.deviceInfo.deviceName {
                Text("Forbundet til: \(info)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let err = client.radioError ?? client.lastError {
                Text(err)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var statusIcon: String {
        switch client.status {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reconnecting: return "arrow.triangle.2.circlepath"
        case .scanning: return "magnifyingglass"
        case .disconnected: return "xmark.circle"
        }
    }

    private var statusColor: Color {
        switch client.status {
        case .connected: return .green
        case .connecting, .reconnecting, .scanning: return .orange
        case .disconnected: return .secondary
        }
    }
}

// MARK: - Map

struct RouteMapView: UIViewRepresentable {
    var route: [CLLocationCoordinate2D]

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.showsUserLocation = true
        map.delegate = context.coordinator
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        // Only redraw when the route actually changed (instructions update
        // every 2 s and must not re-center the camera).
        if routesEqual(context.coordinator.lastRoute, route) { return }
        context.coordinator.lastRoute = route
        map.removeOverlays(map.overlays)
        guard route.count > 1 else { return }
        let coords = route
        let polyline = coords.withUnsafeBufferPointer { buffer -> MKPolyline in
            // route.count > 1 (checked above) guarantees a non-empty buffer.
            MKPolyline(coordinates: buffer.baseAddress!, count: coords.count)
        }
        map.addOverlay(polyline)
        map.setVisibleMapRect(polyline.boundingMapRect,
                              edgePadding: UIEdgeInsets(top: 150, left: 40, bottom: 220, right: 40),
                              animated: true)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastRoute: [CLLocationCoordinate2D] = []

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let renderer = MKPolylineRenderer(overlay: overlay)
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = 5
            return renderer
        }
    }
}

/// CLLocationCoordinate2D is not Equatable, so compare coordinates field by field.
private func routesEqual(_ a: [CLLocationCoordinate2D], _ b: [CLLocationCoordinate2D]) -> Bool {
    guard a.count == b.count else { return false }
    for i in 0..<a.count where a[i].latitude != b[i].latitude || a[i].longitude != b[i].longitude {
        return false
    }
    return true
}