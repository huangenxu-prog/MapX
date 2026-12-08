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
        case originMismatch(Int)
        var errorDescription: String? {
            switch self {
            case .unsupportedWaypoints: "本次兼容性测试仅支持单一目的地。"
            case .invalidRoute: "苹果路线缺少有效的分段或几何数据。"
            case .noRoute: "苹果地图返回了 0 条驾车路线。"
            case let .appleRequestFailed(detail): "苹果算路请求失败：\(detail)"
            case let .conversionFailed(count, detail): "苹果已返回 \(count) 条路线，但转换失败：\(detail)"
            case let .originMismatch(meters): "苹果路线起点与当前位置相差约 \(meters) 米。"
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
                let converted = try Self.convert(geometry: geometry, distance: route.distance,
                    duration: route.expectedTravelTime, segments: segments, destination: destination)
                guard let origin = converted.geometry.first else { throw AdapterError.invalidRoute }
                let gap = CLLocation(latitude: origin.lat, longitude: origin.lng)
                    .distance(from: CLLocation(latitude: userLocation.coordinates.lat, longitude: userLocation.coordinates.lng))
                guard gap <= max(100, userLocation.horizontalAccuracy * 2) else {
                    throw AdapterError.originMismatch(Int(gap.rounded()))
                }
                routes.append(converted)
            } catch {
                let positive = segments.filter { $0.distance > 0 }
                let short = positive.filter { $0.geometry.count < 2 }.count
                failures.append("路线\(index + 1)：\(error.localizedDescription) [总点数 \(geometry.count)，分段 \(segments.count)，短分段 \(short)]")
            }
        }
        guard !routes.isEmpty else {
            throw AdapterError.conversionFailed(response.routes.count, failures.prefix(3).joined(separator: "\n"))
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

        // Apple may simplify the complete polyline differently from individual steps.
        // Match to points ON its segments, not merely to existing vertices. An
        // isolated degenerate step is bounded by adjacent real step endpoints.
        struct Position {
            let edge: Int
            let point: GeographicCoordinate
            let along: Double
            let offset: Double
        }
        let points = full.map { MKMapPoint($0.clLocationCoordinate2D) }
        var cumulative = [0.0]
        for i in 1..<full.count {
            cumulative.append(cumulative[i - 1] + meters(full[i - 1], full[i]))
        }
        func positions(_ anchor: GeographicCoordinate) -> [Position] {
            let target = MKMapPoint(anchor.clLocationCoordinate2D)
            var result: [Position] = []
            for i in 0..<(points.count - 1) {
                let a = points[i], b = points[i + 1]
                let dx = b.x - a.x, dy = b.y - a.y
                let denominator = dx * dx + dy * dy
                guard denominator > 0 else { continue }
                let t = max(0, min(1, ((target.x - a.x) * dx + (target.y - a.y) * dy) / denominator))
                let projected: GeographicCoordinate
                if t == 0 { projected = full[i] }
                else if t == 1 { projected = full[i + 1] }
                else {
                    projected = GeographicCoordinate(cl: MKMapPoint(x: a.x + t * dx, y: a.y + t * dy).coordinate)
                }
                let offset = meters(projected, anchor)
                if offset <= 15 {
                    result.append(Position(edge: i, point: projected,
                        along: cumulative[i] + t * (cumulative[i + 1] - cumulative[i]), offset: offset))
                }
            }
            return result
        }
        var output: [Segment] = []
        var minimumAlong = 0.0
        for (i, step) in clean.enumerated() {
            if step.geometry.count >= 2 {
                output.append(step)
                // Update the lower bound only when the end is unambiguous.
                if let last = step.geometry.last {
                    let matches = positions(last).filter { $0.along >= minimumAlong - 2 }
                    if let match = matches.min(by: { $0.offset < $1.offset }),
                       matches.allSatisfy({ abs($0.along - match.along) <= 25 }) {
                        minimumAlong = max(minimumAlong, match.along)
                    }
                }
                continue
            }
            guard let anchor = step.geometry.first else {
                throw AdapterError.invalidStep(i, "缺少几何锚点。")
            }
            guard i == 0 || output.last?.geometry.last != nil,
                  i + 1 == clean.count || clean[i + 1].geometry.count >= 2,
                  let previous = i == 0 ? full.first : output.last?.geometry.last,
                  let following = i + 1 == clean.count ? full.last : clean[i + 1].geometry.first else {
                throw AdapterError.invalidStep(i, "缺少可信的相邻分段边界。")
            }
            let starts = positions(previous).filter { $0.along >= minimumAlong - 2 }
            let ends = positions(following)
            let anchors = positions(anchor)
            guard !starts.isEmpty else {
                throw AdapterError.invalidStep(i, "起点无法与苹果总路线对齐。")
            }
            let tolerance = max(20, step.distance * 0.2)
            var candidates: [(start: Position, end: Position, score: Double)] = []
            for s in starts {
                for e in ends where e.along > s.along {
                    let distanceError = abs(e.along - s.along - step.distance)
                    guard distanceError <= tolerance,
                          let evidence = anchors.filter({ $0.along >= s.along - 15 && $0.along <= e.along + 15 })
                            .min(by: { $0.offset < $1.offset }) else { continue }
                    candidates.append((s, e, s.offset + e.offset + evidence.offset + distanceError))
                }
            }
            guard let best = candidates.min(by: { $0.score < $1.score }),
                  !candidates.contains(where: {
                      $0.score <= best.score + 3 &&
                      (abs($0.start.along - best.start.along) > 25 || abs($0.end.along - best.end.along) > 25)
                  }) else {
                throw AdapterError.invalidStep(i, "无法从苹果总路线恢复完整分段。")
            }
            var recovered = [best.start.point]
            if best.start.edge < best.end.edge {
                recovered.append(contentsOf: full[(best.start.edge + 1)...best.end.edge])
            }
            recovered.append(best.end.point)
            recovered = deduplicate(recovered)
            guard recovered.count >= 2, length(recovered) > 0 else {
                throw AdapterError.invalidStep(i, "分段长度为零。")
            }
            output.append(Segment(geometry: recovered, distance: step.distance, instruction: step.instruction))
            minimumAlong = best.end.along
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
