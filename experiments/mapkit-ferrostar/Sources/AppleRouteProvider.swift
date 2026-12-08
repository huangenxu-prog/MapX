import CoreLocation
import MapKit
import FerrostarCore
import FerrostarCoreFFI

/// Only adapts documented Apple route output to the upstream Ferrostar model.
/// No custom map matching, off-route detection or navigation state machine.
struct AppleRouteProvider: CustomRouteProvider {
    enum AdapterError: LocalizedError {
        case unsupportedWaypoints, invalidRoute, noRoute
        var errorDescription: String? {
            switch self {
            case .unsupportedWaypoints: "本次兼容性测试仅支持单一目的地。"
            case .invalidRoute: "苹果路线缺少有效的分段或几何数据。"
            case .noRoute: "苹果地图未返回驾车路线。"
            }
        }
    }

    func getRoutes(userLocation: UserLocation, waypoints: [Waypoint]) async throws -> [Route] {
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
        let response = try await directions.calculate()
        try Task.checkCancellation()
        let routes = response.routes.compactMap { route in
            try? Self.convert(
                geometry: Self.coordinates(route.polyline),
                distance: route.distance,
                duration: route.expectedTravelTime,
                segments: route.steps.map {
                    Segment(geometry: Self.coordinates($0.polyline),
                            distance: $0.distance, instruction: $0.instructions)
                },
                destination: destination
            )
        }
        guard !routes.isEmpty else { throw AdapterError.noRoute }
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
        let traversable = segments.filter { $0.distance > 0 && $0.distance.isFinite }
        guard !traversable.isEmpty,
              traversable.allSatisfy({ segment in
                  segment.geometry.count >= 2 && segment.geometry.allSatisfy {
                      CLLocationCoordinate2DIsValid($0.clLocationCoordinate2D)
                  }
              }) else { throw AdapterError.invalidRoute }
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
