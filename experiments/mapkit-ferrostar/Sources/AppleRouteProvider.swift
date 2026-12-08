import Foundation
import CoreLocation
import MapKit
import FerrostarCore
import FerrostarCoreFFI

/// Only adapts documented Apple route output to the upstream Ferrostar model.
/// No custom map matching, off-route detection or navigation state machine.
struct AppleRouteProvider: CustomRouteProvider {
    enum AdapterError: LocalizedError {
        case unsupportedWaypoints, invalidRoute, noRoute
        case appleRequestFailed(String)
        case conversionFailed(Int, String)
        case invalidStep(Int, String)
        var errorDescription: String? {
            switch self {
            case .unsupportedWaypoints: "本次兼容性测试仅支持单一目的地。"
            case .invalidRoute: "苹果路线缺少有效的分段或几何数据。"
            case .noRoute: "苹果地图返回了 0 条驾车路线。"
            case let .appleRequestFailed(detail): "苹果算路请求失败：\(detail)"
            case let .conversionFailed(count, detail): "苹果已返回 \(count) 条路线，但转换失败：\(detail)"
            case let .invalidStep(index, detail): "第 \(index + 1) 个路线分段：\(detail)"
            }
        }
    }

    func getRoutes(userLocation: FerrostarCoreFFI.UserLocation, waypoints: [Waypoint]) async throws -> [Route] {
        // MKDirections does not expose arbitrary multi-stop routes.
        guard waypoints.count == 1, let destination = waypoints.first else {
            throw AdapterError.unsupportedWaypoints
        }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: userLocation.coordinates.clLocationCoordinate2D))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination.coordinate.clLocationCoordinate2D))
        request.transportType = .automobile
        request.requestsAlternateRoutes = true
        let directions = MKDirections(request: request)
        let response: MKDirections.Response
        do {
            response = try await directions.calculate()
        } catch {
            try Task.checkCancellation()
            let ns = error as NSError
            throw AdapterError.appleRequestFailed("\(ns.domain) (\(ns.code))：\(ns.localizedDescription)")
        }
        try Task.checkCancellation()
        guard !response.routes.isEmpty else { throw AdapterError.noRoute }
        var routes: [Route] = []
        var failures: [String] = []
        for (index, route) in response.routes.enumerated() {
            let geometry = Self.coordinates(route.polyline)
            let segments = route.steps.map {
                Segment(geometry: Self.coordinates($0.polyline),
                        distance: $0.distance, instruction: $0.instructions)
            }
            do {
                routes.append(try Self.convert(geometry: geometry, distance: route.distance,
                    duration: route.expectedTravelTime, segments: segments, destination: destination))
            } catch {
                let positive = segments.filter { $0.distance > 0 }
                let short = positive.filter { $0.geometry.count < 2 }.count
                failures.append("路线\(index + 1)：\(error.localizedDescription) [总点数 \(geometry.count)，分段 \(segments.count)，短分段 \(short)]")
            }
        }
        guard !routes.isEmpty else {
            throw AdapterError.conversionFailed(response.routes.count, failures.prefix(2).joined(separator: "\n"))
        }
        return routes
    }

    struct Segment {
        let geometry: [GeographicCoordinate]
        let distance: Double
        let instruction: String
    }

    static func coordinates(_ polyline: MKPolyline) -> [GeographicCoordinate] {
        guard polyline.pointCount > 0 else { return [] }
        var points = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
        return points.map { GeographicCoordinate(cl: $0) }
    }

    /// Some providers may report a short/single-point step. Recover its path
    /// only from Apple's actual complete polyline and ordered, verified anchors.
    /// Never connect missing data with an invented straight line.
    private static func normalize(_ raw: [Segment], full: [GeographicCoordinate]) throws -> [Segment] {
        func meters(_ a: GeographicCoordinate, _ b: GeographicCoordinate) -> Double {
            CLLocation(latitude: a.lat, longitude: a.lng)
                .distance(from: CLLocation(latitude: b.lat, longitude: b.lng))
        }
        func deduplicate(_ points: [GeographicCoordinate]) -> [GeographicCoordinate] {
            points.reduce(into: []) { result, point in
                if result.last != point { result.append(point) }
            }
        }
        func length(_ points: [GeographicCoordinate]) -> Double {
            zip(points, points.dropFirst()).reduce(0) { $0 + meters($1.0, $1.1) }
        }
        let full = deduplicate(full)
        guard full.count >= 2 else { throw AdapterError.invalidRoute }
        let clean = raw.map { Segment(geometry: deduplicate($0.geometry), distance: $0.distance, instruction: $0.instruction) }
        guard clean.allSatisfy({ $0.geometry.allSatisfy { CLLocationCoordinate2DIsValid($0.clLocationCoordinate2D) } }) else {
            throw AdapterError.invalidRoute
        }
        // For normal Apple steps keep their own geometry. Reconstruct only deficient steps.
        if clean.allSatisfy({ $0.geometry.count >= 2 }) { return clean }

        // Match anchors in forward order. Require proximity to the source geometry
        // and consistency with the reported step distance to avoid selecting a later loop.
        var cursor = 0
        var output: [Segment] = []
        for (i, step) in clean.enumerated() {
            if step.geometry.count >= 2 {
                output.append(step)
                if let last = step.geometry.last {
                    let candidates = (cursor..<full.count).filter { meters(full[$0], last) <= 15 }
                    if let match = candidates.min(by: { meters(full[$0], last) < meters(full[$1], last) }) {
                        cursor = match
                    } else if i + 1 < clean.count && clean[i + 1].geometry.count < 2 {
                        throw AdapterError.invalidStep(i, "分段终点无法与苹果总路线对齐。")
                    }
                }
                continue
            }
            // An empty step has no trustworthy maneuver anchor; report it rather than guess.
            guard let anchor = step.geometry.first else {
                throw AdapterError.invalidStep(i, "缺少几何锚点。")
            }
            let nextAnchor = i + 1 < clean.count ? clean[i + 1].geometry.first : full.last
            guard let nextAnchor else { throw AdapterError.invalidStep(i, "缺少下一分段锚点。") }
            let starts = (cursor..<full.count).filter { meters(full[$0], anchor) <= 15 }
            // Prefer the closest anchor near the previous boundary. A large gap is not safe.
            guard let start = starts.min(by: { meters(full[$0], anchor) < meters(full[$1], anchor) }),
                  start < full.count - 1,
                  meters(full[cursor], full[start]) <= 25 else {
                throw AdapterError.invalidStep(i, "起点无法与苹果总路线对齐。")
            }
            var traveled = 0.0
            var best: (index: Int, score: Double)?
            let tolerance = max(20, step.distance * 0.2)
            for end in (start + 1)..<full.count {
                traveled += meters(full[end - 1], full[end])
                if traveled > step.distance + tolerance { break }
                let separation = meters(full[end], nextAnchor)
                if separation <= 15, abs(traveled - step.distance) <= tolerance {
                    let score = separation + abs(traveled - step.distance)
                    if best == nil || score < best!.score { best = (end, score) }
                }
            }
            guard let end = best?.index else {
                throw AdapterError.invalidStep(i, "无法从苹果总路线恢复完整分段。")
            }
            let recovered = Array(full[start...end])
            guard length(recovered) > 0 else { throw AdapterError.invalidStep(i, "分段长度为零。") }
            output.append(Segment(geometry: recovered, distance: step.distance, instruction: step.instruction))
            cursor = end
        }
        return output
    }

    static func convert(geometry: [GeographicCoordinate], distance: Double, duration: Double,
                        segments: [Segment], destination: Waypoint) throws -> Route {
        guard geometry.count >= 2, distance.isFinite, distance > 0,
              duration.isFinite, duration >= 0,
              geometry.allSatisfy({ CLLocationCoordinate2DIsValid($0.clLocationCoordinate2D) }),
              let first = geometry.first, let last = geometry.last else {
            throw AdapterError.invalidRoute
        }
        // Apple steps describe the maneuver at the START of their geometry.
        // Ferrostar visual/spoken prompts refer to the upcoming maneuver at the END.
        // Preserve Apple's written instruction; do not guess maneuver type or lane info.
        guard segments.allSatisfy({ $0.distance.isFinite && $0.distance >= 0 }) else {
            throw AdapterError.invalidRoute
        }
        let raw = segments.filter { $0.distance > 0 }
        guard !raw.isEmpty else { throw AdapterError.invalidRoute }
        let traversable = try Self.normalize(raw, full: geometry)
        let sum = traversable.reduce(0.0) { $0 + $1.distance }
        guard sum.isFinite, sum > 0 else { throw AdapterError.invalidRoute }
        let arrival = segments.last.flatMap { $0.distance == 0 ? $0.instruction : nil }
        let arrivalText = arrival?.isEmpty == false ? arrival! : "到达目的地"
        var steps: [RouteStep] = []
        for (index, segment) in traversable.enumerated() {
            let final = index == traversable.count - 1
            let next = final ? arrivalText : traversable[index + 1].instruction
            let nextText = next.trimmingCharacters(in: .whitespacesAndNewlines)
            let visual = nextText.isEmpty ? [] : [
                VisualInstruction(
                    primaryContent: VisualInstructionContent(text: nextText, maneuverType: final ? .arrive : nil,
                        maneuverModifier: nil, roundaboutExitDegrees: nil, laneInfo: nil, exitNumbers: []),
                    secondaryContent: nil, subContent: nil,
                    triggerDistanceBeforeManeuver: segment.distance + 1)
            ]
            // Ferrostar decides when to speak these prompts. Apple does not supply
            // a structured voice schedule, so use a single conservative adapter trigger.
            let spoken = nextText.isEmpty ? [] : [
                SpokenInstruction(text: nextText, ssml: nil,
                    triggerDistanceBeforeManeuver: min(150, segment.distance), utteranceId: UUID())
            ]
            steps.append(RouteStep(geometry: segment.geometry, distance: segment.distance,
                duration: duration * segment.distance / sum, roadName: nil, exits: [],
                instruction: segment.instruction, visualInstructions: visual,
                spokenInstructions: spoken, annotations: nil, incidents: [],
                drivingSide: nil, roundaboutExitNumber: nil))
        }
        // Arrival condition belongs to the last traversable step; do not invent a zero-length road.
        let sw = GeographicCoordinate(lat: geometry.map(\.lat).min()!, lng: geometry.map(\.lng).min()!)
        let ne = GeographicCoordinate(lat: geometry.map(\.lat).max()!, lng: geometry.map(\.lng).max()!)
        // The returned geometry endpoint may be a drivable access point rather than
        // the POI's exact coordinate; use the snapped endpoint as the route waypoint.
        let end = Waypoint(coordinate: last, kind: destination.kind, properties: destination.properties)
        return Route(geometry: geometry, bbox: BoundingBox(sw: sw, ne: ne), distance: distance,
            waypoints: [Waypoint(coordinate: first, kind: .break), end], steps: steps)
    }
}
