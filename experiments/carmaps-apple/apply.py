#!/usr/bin/env python3
"""Apply the isolated Apple MapKit experiment to pinned CarMaps upstream."""
from pathlib import Path
import sys
root = Path(sys.argv[1])
def edit(path, old, new):
    p = root / path
    s = p.read_text()
    assert s.count(old) == 1, f"Unexpected upstream content: {path}: {old[:100]}"
    p.write_text(s.replace(old, new))
def put(path, content):
    (root / path).write_text(content)

# Preserve the already-verified OSRM compatibility fix for the unchanged core tests.
osrm = "Packages/CarMapsKit/Sources/CarMapsKit/Routing/OSRMClient.swift"
edit(osrm, 'baseURL.appendingPathComponent("route/v1/\\(profile)/\\(coords)")',
     'baseURL.appendingPathComponent("route/v1/\\(profile)")')
edit(osrm, "        components.queryItems = [",
     '        components.percentEncodedPath += "/" + coords\n        components.queryItems = [')

put("App/Sources/Map/MapController.swift", r'''import CarMapsKit
import MapKit
import UIKit

@MainActor
final class MapController: NSObject, @preconcurrency MKMapViewDelegate {
    let mapView = MKMapView(frame: .zero)
    var onSelectPlace: ((Place) -> Void)?
    var onLongPress: ((GeoCoordinate) -> Void)?
    private var route: Route?
    private var routeOverlay: MKPolyline?
    private var pins: [String: PlaceAnnotation] = [:]
    private var isNavigating = false
    private var hasCenteredOnUser = false

    init(interactive: Bool = true) {
        super.init()
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.delegate = self
        mapView.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .realistic)
        mapView.showsTraffic = true
        mapView.showsUserLocation = true
        if interactive {
            mapView.selectableMapFeatures = [.pointsOfInterest]
            mapView.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:))))
        }
    }

    func show(route newRoute: Route?) {
        guard newRoute != route else { return }
        route = newRoute
        if let routeOverlay { mapView.removeOverlay(routeOverlay) }
        routeOverlay = nil
        guard let route = newRoute, route.geometry.count > 1 else { return }
        let coordinates = route.geometry.map(\.clCoordinate)
        let overlay = MKPolyline(coordinates: coordinates, count: coordinates.count)
        routeOverlay = overlay
        mapView.addOverlay(overlay, level: .aboveRoads)
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
        guard let line = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
        let renderer = MKPolylineRenderer(polyline: line)
        renderer.strokeColor = .systemBlue
        renderer.lineWidth = 6
        renderer.lineJoin = .round
        renderer.lineCap = .round
        return renderer
    }

    func frame(_ coordinates: [GeoCoordinate], padding: UIEdgeInsets = UIEdgeInsets(top: 80, left: 40, bottom: 260, right: 40)) {
        guard let first = coordinates.first else { return }
        mapView.setUserTrackingMode(.none, animated: false)
        if coordinates.count == 1 {
            mapView.setRegion(MKCoordinateRegion(center: first.clCoordinate, latitudinalMeters: 1000, longitudinalMeters: 1000), animated: true)
            return
        }
        let points = coordinates.map(\.clCoordinate)
        let line = MKPolyline(coordinates: points, count: points.count)
        mapView.setVisibleMapRect(line.boundingMapRect, edgePadding: padding, animated: true)
    }

    func setNavigating(_ navigating: Bool) {
        guard navigating != isNavigating else { return }
        isNavigating = navigating
        recenter()
    }

    func recenter() {
        mapView.setUserTrackingMode(isNavigating ? .followWithHeading : .follow, animated: true)
    }

    func zoom(by delta: Double) {
        mapView.setUserTrackingMode(.none, animated: false)
        let camera = mapView.camera
        camera.centerCoordinateDistance = min(20_000_000, max(100, camera.centerCoordinateDistance * pow(2, -delta)))
        mapView.setCamera(camera, animated: true)
    }

    func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
        guard !hasCenteredOnUser, let location = userLocation.location, location.horizontalAccuracy >= 0 else { return }
        hasCenteredOnUser = true
        if route == nil {
            mapView.setRegion(MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 1600, longitudinalMeters: 1600), animated: false)
        }
    }

    func setPlaces(_ places: [(place: Place, kind: PlaceAnnotation.Kind)]) {
        var desired: [String: (Place, PlaceAnnotation.Kind)] = [:]
        for (place, kind) in places { desired["\(kind.rawValue):\(place.id)"] = (place, kind) }
        let stale = pins.filter { key, pin in desired[key].map { $0.0 != pin.place } ?? true }
        mapView.removeAnnotations(Array(stale.values))
        for key in stale.keys { pins[key] = nil }
        for (key, value) in desired where pins[key] == nil {
            let pin = PlaceAnnotation(place: value.0, kind: value.1)
            pins[key] = pin
            mapView.addAnnotation(pin)
        }
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
        guard let pin = annotation as? PlaceAnnotation else { return nil }
        let id = "carmaps-pin-\(pin.kind.rawValue)"
        let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
            ?? MKMarkerAnnotationView(annotation: pin, reuseIdentifier: id)
        view.annotation = pin
        view.canShowCallout = false
        view.markerTintColor = pin.kind == .favorite ? .systemOrange : .systemBlue
        view.glyphImage = UIImage(systemName: pin.kind == .favorite ? "star.fill" : "mappin")
        return view
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard let annotation = view.annotation else { return }
        if let pin = annotation as? PlaceAnnotation {
            mapView.deselectAnnotation(pin, animated: false)
            onSelectPlace?(pin.place)
        } else if let feature = annotation as? MKMapFeatureAnnotation {
            Task { @MainActor [weak self] in
                guard let item = try? await MKMapItemRequest(mapFeatureAnnotation: feature).getMapItem() else { return }
                self?.onSelectPlace?(PlaceSearchService.place(from: item))
            }
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        onLongPress?(GeoCoordinate(mapView.convert(recognizer.location(in: mapView), toCoordinateFrom: mapView)))
    }
}

final class PlaceAnnotation: NSObject, MKAnnotation {
    enum Kind: String { case favorite, pin, result }
    let place: Place
    let kind: Kind
    var coordinate: CLLocationCoordinate2D { place.coordinate.clCoordinate }
    var title: String? { place.name }
    var subtitle: String? { place.address }
    init(place: Place, kind: Kind) {
        self.place = place
        self.kind = kind
        super.init()
    }
}
''')
put("App/Sources/Map/MapViewRepresentable.swift", r'''import MapKit
import SwiftUI

struct MapViewRepresentable: UIViewRepresentable {
    let controller: MapController
    func makeUIView(context: Context) -> MKMapView { controller.mapView }
    func updateUIView(_ uiView: MKMapView, context: Context) {}
}
''')

# The Apple service exposes written instructions rather than OSRM maneuver codes.
# Preserve those instructions verbatim; do not invent turn directions or road names.
route = "Packages/CarMapsKit/Sources/CarMapsKit/Routing/Route.swift"
edit(route, "public struct RouteStep: Hashable, Sendable {",
     "public struct RouteStep: Hashable, Sendable {\n    public var nativeInstruction: String? = nil")
fmt = "Packages/CarMapsKit/Sources/CarMapsKit/Routing/InstructionFormatter.swift"
edit(fmt, "    public func instruction(for step: RouteStep) -> String {",
     "    public func instruction(for step: RouteStep) -> String {\n        if let native = step.nativeInstruction { return native }")
edit(fmt, r'        "\(prefix(distance: distance)), \(lowercasedFirst(instruction(for: step)))"',
     r'''        if let native = step.nativeInstruction {
            if Locale.preferredLanguages.first?.hasPrefix("zh") == true {
                return "\(formatDistance(distance))后，\(native)"
            }
            return "\(prefix(distance: distance)), \(native)"
        }
        return "\(prefix(distance: distance)), \(lowercasedFirst(instruction(for: step)))"''')
put("App/Sources/Navigation/AppleRoutingProvider.swift", r'''import CarMapsKit
import MapKit

struct AppleRoutingProvider: RoutingProvider {
    @MainActor
    func routes(from origin: GeoCoordinate, to destination: GeoCoordinate) async throws -> [Route] {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: origin.clCoordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination.clCoordinate))
        request.transportType = .automobile
        request.requestsAlternateRoutes = true
        let response = try await MKDirections(request: request).calculate()
        let converted = response.routes.compactMap(Self.convert)
        guard !converted.isEmpty else { throw RoutingError.noRoute }
        return converted
    }

    @MainActor
    private static func convert(_ route: MKRoute) -> Route? {
        let geometry = coordinates(route.polyline)
        guard geometry.count > 1, let first = geometry.first, let last = geometry.last,
              route.distance > 0, !route.steps.isEmpty else { return nil }
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        var steps: [RouteStep] = []
        for (index, step) in route.steps.enumerated() {
            let points = coordinates(step.polyline)
            let instruction = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            let isArrival = index == route.steps.count - 1 && step.distance == 0
            let kind: Maneuver.Kind = isArrival ? .arrive : .other
            var converted = RouteStep(maneuver: .init(kind: kind, direction: .none), roadName: "",
                                      distance: step.distance,
                                      expectedTravelTime: route.expectedTravelTime * step.distance / route.distance,
                                      location: points.first ?? (isArrival ? last : (steps.last?.geometry.last ?? first)),
                                      geometry: points)
            converted.nativeInstruction = instruction.isEmpty
                ? (isArrival ? (chinese ? "已到达目的地" : "You have arrived") : (chinese ? "沿路线行驶" : "Follow the route"))
                : instruction
            steps.append(converted)
        }
        if steps.last?.maneuver.kind != .arrive {
            var arrival = RouteStep(maneuver: .init(kind: .arrive, direction: .none), roadName: "",
                                    distance: 0, expectedTravelTime: 0, location: last, geometry: [last])
            arrival.nativeInstruction = chinese ? "已到达目的地" : "You have arrived"
            steps.append(arrival)
        }
        return Route(distance: route.distance, expectedTravelTime: route.expectedTravelTime,
                     geometry: geometry, steps: steps, summary: route.name)
    }

    private static func coordinates(_ line: MKPolyline) -> [GeoCoordinate] {
        guard line.pointCount > 0 else { return [] }
        var values = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: line.pointCount)
        line.getCoordinates(&values, range: NSRange(location: 0, length: line.pointCount))
        return values.map(GeoCoordinate.init)
    }
}
''')
edit("App/Sources/App/AppEnvironment.swift", "routing: OSRMClient(baseURL: AppConfiguration.routingServerURL),", "routing: AppleRoutingProvider(),")
edit("App/Sources/App/AppEnvironment.swift", "    let offline: OfflineManager\n", "")
edit("App/Sources/App/AppEnvironment.swift", "        offline = OfflineManager()\n", "")
edit("App/Sources/App/CarMapsApp.swift", "                .environment(env.offline)\n", "")
edit("App/Sources/Support/Formatting.swift", '        case .depart: return "location.north.line.fill"',
     '        case .depart: return "location.north.line.fill"\n        case .other where maneuver.direction == .none: return "point.topleft.down.curvedto.point.bottomright.up"')
edit("App/Sources/Navigation/NavigationController.swift",
     'utterance.voice = AVSpeechSynthesisVoice(language: preferred.hasPrefix(language) ? preferred : language)',
     'utterance.voice = AVSpeechSynthesisVoice(language: preferred.hasPrefix("zh") || preferred.hasPrefix(language) ? preferred : language)')

p = "App/Sources/Map/MapScreen.swift"
edit(p, "    @Environment(MapPackStore.self) private var packs\n", "")
edit(p, "case search, styles, saved, offline", "case search, saved")
edit(p, '            case .styles: "styles"\n', "")
edit(p, '            case .offline: "offline"\n', "")
edit(p, "            .onChange(of: packs.selected) { applyStyle() }\n", "")
edit(p, '                MapControlButton(systemImage: "paintpalette.fill", label: "Map styles") { sheet = .styles }\n', "")
edit(p, '                MapControlButton(systemImage: "arrow.down.circle.fill", label: "Offline maps") { sheet = .offline }\n', "")
edit(p, "        case .styles:\n            StylePickerView()\n", "")
edit(p, "        case .offline:\n            OfflineRegionsView(visibleRegion: { map.visibleRegion },\n                               styleURL: { packs.selected.flatMap(packs.styleURL(for:)) })\n", "")
edit(p, "        applyStyle()\n", "")
edit(p, """    private func applyStyle() {
        guard let pack = packs.selected, let url = packs.styleURL(for: pack) else { return }
        map.apply(pack, styleURL: url)
    }

""", "")
p = "App/Sources/CarPlay/CarPlayCoordinator.swift"
edit(p, "        trackChanges { [weak self] in self?.syncStyle() }\n", "")
edit(p, """    private func syncStyle() {
        guard isConnected, let pack = env.packs.selected, let url = env.packs.styleURL(for: pack) else { return }
        map.apply(pack, styleURL: url)
    }

""", "")
edit(p, """            mapTemplate.trailingNavigationBarButtons = [
                CPBarButton(image: UIImage(systemName: "paintpalette.fill")!) { [weak self] _ in self?.showStyles() },
            ]
""", "            mapTemplate.trailingNavigationBarButtons = []\n")
# Leave dormant upstream map-pack and offline files for easy comparison; no reachable UI or active offline manager.
edit("App/Resources/Info.plist", "<string>CarMaps</string>", "<string>CarMaps Apple</string>")
edit("Config/Base.xcconfig", "CARMAPS_BUNDLE_ID_PREFIX = org.carmaps", "CARMAPS_BUNDLE_ID_PREFIX = com.huangenxu.carmapsapple")
test = "Packages/CarMapsKit/Tests/CarMapsKitTests/RoutingTests.swift"
edit(test, "    @Test func formatsInstructions() {", r'''    @Test func preservesNativeInstruction() {
        var step = RouteStep(maneuver: .init(kind: .other, direction: .none), roadName: "",
                             distance: 100, expectedTravelTime: 10, location: .init(latitude: 0, longitude: 0), geometry: [])
        step.nativeInstruction = "向左转进入人民路"
        let formatter = InstructionFormatter(language: .english)
        #expect(formatter.instruction(for: step) == "向左转进入人民路")
        #expect(formatter.spokenInstruction(for: step, inMeters: 300).contains("向左转进入人民路"))
    }

    @Test func formatsInstructions() {''')
print("Apple MapKit experiment patch applied")
