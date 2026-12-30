import Foundation
import CoreLocation

// MARK: - OSRM API models

struct OSRMResponse: Decodable {
    struct Route: Decodable {
        struct Leg: Decodable {
            struct Step: Decodable {
                struct Maneuver: Decodable {
                    let type: String
                    let modifier: String?
                    let exit: Int?
                    let location: [Double]? // [lon, lat]
                }
                let distance: Double
                let name: String
                let maneuver: Maneuver
            }
            let steps: [Step]
        }
        let distance: Double
        let duration: Double
        let geometry: String
        let legs: [Leg]
    }
    let code: String
    let routes: [Route]
}

enum RoutingError: LocalizedError {
    case badResponse(String)
    case noRoute

    var errorDescription: String? {
        switch self {
        case .badResponse(let msg): return "Routing-fejl: \(msg)"
        case .noRoute: return "Ingen route fundet"
        }
    }
}

/// Routes via the public OSRM demo server (driving profile).
///
/// NOTE: the demo server has no key requirement but rate-limits and only offers
/// the car profile. For production, point `baseURL` at your own OSRM/ORS instance
/// (ORS supports bicycle profiles and needs a free API key).
struct RoutingService {

    var baseURL = URL(string: "https://router.project-osrm.org")!

    func fetchRoute(from: CLLocationCoordinate2D,
                    to: CLLocationCoordinate2D) async throws -> OSRMResponse {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = baseURL.host
        comps.path = "/route/v1/driving/\(from.longitude),\(from.latitude);\(to.longitude),\(to.latitude)"
        comps.queryItems = [
            URLQueryItem(name: "alternatives", value: "false"),
            URLQueryItem(name: "steps", value: "true"),
            URLQueryItem(name: "geometries", value: "polyline6"),
            URLQueryItem(name: "overview", value: "full"),
        ]
        guard let url = comps.url else { throw RoutingError.badResponse("Ugyldig URL") }

        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw RoutingError.badResponse("HTTP \(http.statusCode)")
        }
        let decoded = try JSONDecoder().decode(OSRMResponse.self, from: data)
        guard decoded.code == "Ok", !decoded.routes.isEmpty else {
            throw RoutingError.noRoute
        }
        return decoded
    }
}

// MARK: - Polyline decoding (Google encoded polyline, precision 6)

enum Polyline {
    static func decode(_ encoded: String, precision: Int = 6) -> [CLLocationCoordinate2D] {
        var coordinates: [CLLocationCoordinate2D] = []
        var index = encoded.startIndex
        var latitude = 0
        var longitude = 0
        let factor = pow(10.0, Double(precision))

        func readValue() -> Int? {
            var result = 0
            var shift = 0
            while index < encoded.endIndex {
                let scalar = encoded[index]
                guard let ascii = scalar.asciiValue else { return nil }
                index = encoded.index(after: index)
                let b = Int(ascii) - 63
                result |= (b & 0x1F) << shift
                shift += 5
                if b < 0x20 { break }
            }
            return result
        }

        while index < encoded.endIndex {
            guard let rawLat = readValue() else { break }
            var dLat = rawLat >> 1
            if rawLat & 1 == 1 { dLat = ~dLat }
            latitude += dLat

            guard let rawLon = readValue() else { break }
            var dLon = rawLon >> 1
            if rawLon & 1 == 1 { dLon = ~dLon }
            longitude += dLon

            coordinates.append(CLLocationCoordinate2D(latitude: Double(latitude) / factor,
                                                      longitude: Double(longitude) / factor))
        }
        return coordinates
    }
}

// MARK: - Small geo helpers

enum Geo {

    /// Project point P onto segment AB using a local equirectangular meter frame.
    /// Returns interpolation t ∈ [0,1], the projected coordinate and distance P→segment in meters.
    static func project(_ p: CLLocationCoordinate2D,
                        a: CLLocationCoordinate2D,
                        b: CLLocationCoordinate2D) -> (t: Double, point: CLLocationCoordinate2D, distance: Double) {
        let latMid = (a.latitude + b.latitude) / 2.0
        let mPerDegLat = 110_540.0
        let mPerDegLon = 111_320.0 * cos(latMid * .pi / 180.0)

        func toMeters(_ c: CLLocationCoordinate2D, from origin: CLLocationCoordinate2D) -> (Double, Double) {
            ((c.longitude - origin.longitude) * mPerDegLon, (c.latitude - origin.latitude) * mPerDegLat)
        }

        let (ax, ay) = (0.0, 0.0)
        let (bx, by) = toMeters(b, from: a)
        let (px, py) = toMeters(p, from: a)

        let dx = bx - ax
        let dy = by - ay
        let lenSq = dx * dx + dy * dy
        let t: Double
        if lenSq < 1e-9 {
            t = 0
        } else {
            t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / lenSq))
        }
        let projX = ax + t * dx
        let projY = ay + t * dy
        let dist = hypot(px - projX, py - projY)

        let projLat = a.latitude + t * (b.latitude - a.latitude)
        let projLon = a.longitude + t * (b.longitude - a.longitude)
        return (t, CLLocationCoordinate2D(latitude: projLat, longitude: projLon), dist)
    }

    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let latMid = (a.latitude + b.latitude) / 2.0
        let mPerDegLat = 110_540.0
        let mPerDegLon = 111_320.0 * cos(latMid * .pi / 180.0)
        let dx = (b.longitude - a.longitude) * mPerDegLon
        let dy = (b.latitude - a.latitude) * mPerDegLat
        return hypot(dx, dy)
    }
}