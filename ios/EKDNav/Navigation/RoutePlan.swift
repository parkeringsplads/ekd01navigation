import Foundation
import CoreLocation

/// A decoded route plan: polyline geometry, cumulative arc lengths and steps
/// with precomputed maneuver positions.
struct RoutePlan {

    struct Step {
        let name: String
        let maneuverType: String
        let maneuverModifier: String?
        let maneuverLocation: CLLocationCoordinate2D?
        let maneuverArcLength: Double? // projection of the maneuver point onto the polyline
        let endArcLength: Double       // cumulative distance at the end of this step
    }

    let coordinates: [CLLocationCoordinate2D]
    let cumulative: [Double]  // cumulative arc length at each coordinate (meters)
    let steps: [Step]
    let totalDistance: Double

    // MARK: Build

    static func build(from response: OSRMResponse) -> RoutePlan? {
        guard let route = response.routes.first else { return nil }
        let coords = Polyline.decode(route.geometry, precision: 6)
        guard coords.count >= 2 else { return nil }

        var cumulative: [Double] = [0]
        for i in 1..<coords.count {
            cumulative.append(cumulative[i - 1] + Geo.distance(coords[i - 1], coords[i]))
        }

        var steps: [Step] = []
        var acc = 0.0
        for step in route.legs.first?.steps ?? [] {
            acc += step.distance
            let manLoc: CLLocationCoordinate2D?
            if let loc = step.maneuver.location, loc.count == 2 {
                manLoc = CLLocationCoordinate2D(latitude: loc[1], longitude: loc[0])
            } else {
                manLoc = nil
            }
            let manArc = manLoc.map { arcLength(of: $0, coordinates: coords, cumulative: cumulative) }
            steps.append(Step(name: step.name,
                              maneuverType: step.maneuver.type,
                              maneuverModifier: step.maneuver.modifier,
                              maneuverLocation: manLoc,
                              maneuverArcLength: manArc,
                              endArcLength: acc))
        }

        return RoutePlan(coordinates: coords, cumulative: cumulative,
                         steps: steps, totalDistance: route.distance)
    }

    /// Arc length along the polyline of the point nearest to `target`.
    private static func arcLength(of target: CLLocationCoordinate2D,
                                  coordinates: [CLLocationCoordinate2D],
                                  cumulative: [Double]) -> Double {
        var bestDist = Double.greatestFiniteMagnitude
        var bestArc = 0.0
        for i in 0..<(coordinates.count - 1) {
            let (t, _, dist) = Geo.project(target, a: coordinates[i], b: coordinates[i + 1])
            if dist < bestDist {
                bestDist = dist
                let segLen = cumulative[i + 1] - cumulative[i]
                bestArc = cumulative[i] + t * segLen
            }
        }
        return bestArc
    }

    // MARK: Snapping (§8.4)

    struct SnapResult {
        let point: CLLocationCoordinate2D
        let arcLength: Double   // s — position along the route in meters
        let offRouteDistance: Double
    }

    /// Project a GPS fix onto the route. Returns nil when the fix is further
    /// than `offRouteThreshold` (50 m) from the polyline — i.e. off route.
    func snap(_ location: CLLocation, offRouteThreshold: Double = 50) -> SnapResult? {
        var bestT = 0.0
        var bestI = 0
        var bestDist = Double.greatestFiniteMagnitude
        var bestPoint = coordinates[0]
        for i in 0..<(coordinates.count - 1) {
            let (t, point, dist) = Geo.project(location.coordinate,
                                               a: coordinates[i], b: coordinates[i + 1])
            if dist < bestDist {
                bestDist = dist
                bestT = t
                bestI = i
                bestPoint = point
            }
        }
        guard bestDist <= offRouteThreshold else { return nil }
        let segLen = cumulative[bestI + 1] - cumulative[bestI]
        let s = cumulative[bestI] + bestT * segLen
        return SnapResult(point: bestPoint, arcLength: s, offRouteDistance: bestDist)
    }

    // MARK: Maneuvers (§8.2)

    struct NavInstruction {
        let distance: Double     // meters to the maneuver
        let maneuver: ManeuverCode
        let streetName: String?
    }

    /// The next `count` maneuvers ahead of arc position `s`, with distances.
    /// Pads with (distance 0, STRAIGHT) when fewer remain (§8.2).
    func upcomingManeuvers(from s: Double, count: Int = 3) -> [NavInstruction] {
        var result: [NavInstruction] = []
        for step in steps {
            guard let manArc = step.maneuverArcLength else { continue }
            let dist = manArc - s
            guard dist > 1.0 else { continue } // already passed
            result.append(NavInstruction(distance: dist,
                                         maneuver: ManeuverMapper.map(type: step.maneuverType,
                                                                      modifier: step.maneuverModifier),
                                         streetName: step.name.isEmpty ? nil : step.name))
            if result.count == count { break }
        }
        while result.count < count {
            result.append(NavInstruction(distance: 0, maneuver: .straight, streetName: nil))
        }
        return result
    }
}

/// Maps OSRM/ORS turn descriptions to EKD01 display maneuver codes (PROTOCOL.md §8.2).
enum ManeuverMapper {
    static func map(type: String, modifier: String?) -> ManeuverCode {
        switch type {
        case "arrive":
            return .arrive
        case "depart", "continue":
            return .straight
        case "roundabout", "roundabout exit", "rotary":
            switch modifier {
            case "left": return .left
            case "right": return .right
            default: return .straight
            }
        case "turn", "new name", "merge", "fork":
            guard let modifier else { return .straight }
            switch modifier {
            case "left": return .left
            case "right": return .right
            case "slight left": return .slightLeft
            case "slight right": return .slightRight
            case "sharp left": return .sharpLeft
            case "sharp right": return .sharpRight
            case "uturn": return .uturn
            case "straight": return .straight
            default: return .straight
            }
        default:
            return .straight
        }
    }

    /// Danish label for UI display.
    static func label(_ code: ManeuverCode) -> String {
        switch code {
        case .straight: return "Fortsæt ligeud"
        case .left: return "Svn til venstre"
        case .right: return "Svn til højre"
        case .slightLeft: return "Forsigtigt til venstre"
        case .slightRight: return "Forsigtigt til højre"
        case .sharpLeft: return "Skarpt til venstre"
        case .sharpRight: return "Skarpt til højre"
        case .uturn: return "U-vending"
        case .arrive: return "Du er fremme"
        }
    }

    /// SF Symbol for the maneuver (UI).
    static func symbol(_ code: ManeuverCode) -> String {
        switch code {
        case .straight: return "arrow.up"
        case .left: return "arrow.turn.up.left"
        case .right: return "arrow.turn.up.right"
        case .slightLeft: return "arrow.up.left"
        case .slightRight: return "arrow.up.right"
        case .sharpLeft: return "arrow.turn.up.left"
        case .sharpRight: return "arrow.turn.up.right"
        case .uturn: return "arrow.uturn.backward"
        case .arrive: return "flag.fill"
        }
    }
}