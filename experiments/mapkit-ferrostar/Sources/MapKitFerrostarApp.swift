import SwiftUI
import UIKit
import MapKit
import CoreLocation
import Combine
import FerrostarCore
import FerrostarCoreFFI
import FerrostarSwiftUI

@main
struct MapKitFerrostarApp: App {
    var body: some Scene {
        WindowGroup { CompatibilityView() }
    }
}

// Use the location of the actual native map, not an independent GPS feed
// that may use a different coordinate reference in mainland China.
// No hard-coded China offset or invented coordinate conversion.
final class MapKitLocationProvider: NSObject, LocationProviding, CLLocationManagerDelegate {
    weak var delegate: LocationManagingDelegate?
    private let permission = CLLocationManager()
    private let oneShot = CLLocationManager()
    private weak var map: MKMapView?
    private var updating = false
    private var rawFix: CLLocation?
    private var mapFix: CLLocation?
    private var mapCoordinate: CLLocationCoordinate2D?
    private var mapError: String?
    @Published private(set) var lastLocation: FerrostarCoreFFI.UserLocation?
    var lastHeading: Heading? { nil }
    var authorizationStatus: CLAuthorizationStatus { permission.authorizationStatus }

    override init() {
        super.init()
        permission.delegate = self
        permission.activityType = .automotiveNavigation
        permission.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        permission.distanceFilter = kCLDistanceFilterNone
        permission.pausesLocationUpdatesAutomatically = false
        oneShot.delegate = self
        oneShot.desiredAccuracy = kCLLocationAccuracyBest
    }

    func attach(_ map: MKMapView) {
        self.map = map
        synchronizeAuthorization()
    }

    func startUpdating() {
        updating = true
        synchronizeAuthorization()
        refreshMapFix()
    }

    func stopUpdating() {
        updating = false
        permission.stopUpdatingLocation()
        oneShot.stopUpdatingLocation()
    }

    // A cached callback is not a fresh fix. Restart the native providers once
    // per explicit acquisition attempt, and ask Core Location for a one-shot fix
    // using a separate manager so continuous updates cannot cancel the request.
    func reacquire() {
        guard updating, authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else { return }
        permission.stopUpdatingLocation()
        permission.startUpdatingLocation()
        oneShot.stopUpdatingLocation()
        oneShot.requestLocation()
        if let map {
            let tracking = map.userTrackingMode
            map.showsUserLocation = false
            map.showsUserLocation = true
            if tracking != .none { map.setUserTrackingMode(tracking, animated: false) }
        }
    }

    private func synchronizeAuthorization() {
        switch authorizationStatus {
        case .notDetermined:
            if updating { permission.requestWhenInUseAuthorization() }
        case .authorizedAlways, .authorizedWhenInUse:
            map?.showsUserLocation = true
            if updating { permission.startUpdatingLocation() }
        case .denied, .restricted:
            permission.stopUpdatingLocation()
            oneShot.stopUpdatingLocation()
            map?.showsUserLocation = false
            lastLocation = nil
            rawFix = nil
            mapFix = nil
            mapCoordinate = nil
        @unknown default:
            break
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === permission else { return }
        synchronizeAuthorization()
        refreshMapFix()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Independent GPS is diagnostic only. Never silently mix coordinate bases.
        if let latest = locations.max(by: { $0.timestamp < $1.timestamp }),
           rawFix == nil || latest.timestamp >= rawFix!.timestamp { rawFix = latest }
        refreshMapFix()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        mapError = "Core Location: " + error.localizedDescription
    }

    func recordMapError(_ error: Error) {
        mapError = "MapKit: " + error.localizedDescription
    }

    func refreshMapFix() {
        if let user = map?.userLocation { accept(user) }
    }

    func accept(_ user: MKUserLocation) {
        guard updating, let fix = user.location else { return }
        if let previous = mapFix, fix.timestamp < previous.timestamp { return }
        mapFix = fix
        mapCoordinate = user.coordinate
        guard CLLocationCoordinate2DIsValid(user.coordinate),
              fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100,
              abs(fix.timestamp.timeIntervalSinceNow) <= 60 else { return }
        let raw = fix.userLocation
        let mapped = FerrostarCoreFFI.UserLocation(
            coordinates: GeographicCoordinate(cl: user.coordinate),
            horizontalAccuracy: raw.horizontalAccuracy,
            courseOverGround: raw.courseOverGround, timestamp: raw.timestamp, speed: raw.speed)
        if lastLocation == mapped { return }
        mapError = nil
        lastLocation = mapped
        if abs(mapped.timestamp.timeIntervalSinceNow) <= 15, mapped.horizontalAccuracy <= 50 {
            delegate?.locationManager(self, didUpdateLocations: [mapped])
        }
    }

    func usableFix(maxAge: TimeInterval, maxAccuracy: Double) -> FerrostarCoreFFI.UserLocation? {
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
              let fix = lastLocation, fix.horizontalAccuracy >= 0,
              fix.horizontalAccuracy <= maxAccuracy,
              abs(fix.timestamp.timeIntervalSinceNow) <= maxAge else { return nil }
        return fix
    }

    // A recent cached MAP fix is acceptable only for a clearly labeled route
    // preview. It must never be published as live navigation input.
    func cachedPreviewFix() -> FerrostarCoreFFI.UserLocation? {
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
              let fix = mapFix, let coordinate = mapCoordinate,
              CLLocationCoordinate2DIsValid(coordinate),
              fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100,
              abs(fix.timestamp.timeIntervalSinceNow) <= 1800 else { return nil }
        let value = fix.userLocation
        return FerrostarCoreFFI.UserLocation(coordinates: GeographicCoordinate(cl: coordinate),
            horizontalAccuracy: value.horizontalAccuracy, courseOverGround: nil,
            timestamp: value.timestamp, speed: nil)
    }

    var diagnostic: String {
        let auth: String
        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            auth = permission.accuracyAuthorization == .fullAccuracy ? "已授权精准定位" : "仅模糊定位"
        case .denied: auth = "定位权限被拒绝"
        case .restricted: auth = "定位权限受限"
        case .notDetermined: auth = "尚未授权"
        @unknown default: auth = "未知权限"
        }
        func describe(_ fix: CLLocation?) -> String {
            guard let fix else { return "无定位数据" }
            return String(format: "精度 %.0f 米，%.0f 秒前", fix.horizontalAccuracy,
                          abs(fix.timestamp.timeIntervalSinceNow))
        }
        var lines = [auth, "地图：" + describe(mapFix), "GPS：" + describe(rawFix)]
        if let mapCoordinate, CLLocationCoordinate2DIsValid(mapCoordinate),
           let mapFix, let rawFix, abs(mapFix.timestamp.timeIntervalSince(rawFix.timestamp)) <= 10,
           mapFix.horizontalAccuracy >= 0, rawFix.horizontalAccuracy >= 0 {
            let delta = CLLocation(latitude: mapCoordinate.latitude, longitude: mapCoordinate.longitude)
                .distance(from: rawFix)
            lines.append(String(format: "地图与GPS坐标差：%.0f 米", delta))
        }
        if let mapError { lines.append(mapError) }
        return lines.joined(separator: "\n")
    }
}

// This host only binds Apple UI/location/search to the upstream navigation SDK.
// It intentionally does not implement navigation algorithms.
@MainActor
final class CompatibilityModel: ObservableObject {
    let location: MapKitLocationProvider
    let core: FerrostarCore
    @Published var fix: FerrostarCoreFFI.UserLocation?
    @Published var state: NavigationState?
    @Published var activeRoute: Route?
    @Published var preview: Route?
    @Published var previewCacheAge: Int?
    @Published var results: [MKMapItem] = []
    @Published var destination: MKMapItem?
    @Published var error: String?
    @Published var busy = false
    @Published var muted = false
    private var subscriptions = Set<AnyCancellable>()

    init() {
        let location = MapKitLocationProvider()
        self.location = location
        core = FerrostarCore(
            customRouteProvider: AppleRouteProvider(),
            locationProvider: location,
            navigationControllerConfig: SwiftNavigationControllerConfig(
                waypointAdvance: .waypointWithinRange(100),
                stepAdvanceCondition: stepAdvanceDistanceEntryAndExit(distanceToEndOfStep: 30,
                    distanceAfterEndOfStep: 5, minimumHorizontalAccuracy: 32),
                arrivalStepAdvanceCondition: stepAdvanceDistanceToEndOfStep(distance: 10, minimumHorizontalAccuracy: 32),
                routeDeviationTracking: .staticThreshold(minimumHorizontalAccuracy: 15, maxAcceptableDeviation: 50),
                snappedLocationCourseFiltering: .snapToRoute
            )
        )
        // No custom delegate: retain Ferrostar's default off-route and rerouting policy.
        location.$lastLocation.receive(on: DispatchQueue.main).sink { [weak self] value in
            self?.fix = value
        }.store(in: &subscriptions)
        core.$state.receive(on: DispatchQueue.main).sink { [weak self] value in
            self?.state = value
        }.store(in: &subscriptions)
        core.$route.receive(on: DispatchQueue.main).sink { [weak self] value in
            self?.activeRoute = value
        }.store(in: &subscriptions)
        core.spokenInstructionObserver.$isMuted.receive(on: DispatchQueue.main).sink { [weak self] value in
            self?.muted = value
        }.store(in: &subscriptions)
    }

    var navigating: Bool { state?.isNavigating == true }
    var displayRoute: Route? { activeRoute ?? preview }
    var completed: Bool {
        guard let state else { return false }
        if case .complete = state.tripState { return true }
        return false
    }

    var usableFix: FerrostarCoreFFI.UserLocation? {
        location.usableFix(maxAge: 60, maxAccuracy: 100)
    }

    private func waitForMapFix(maxAge: TimeInterval, maxAccuracy: Double) async -> FerrostarCoreFFI.UserLocation? {
        location.startUpdating()
        for attempt in 0..<60 {
            location.refreshMapFix()
            if let fix = location.usableFix(maxAge: maxAge, maxAccuracy: maxAccuracy) { return fix }
            if location.authorizationStatus == .denied || location.authorizationStatus == .restricted { break }
            if attempt == 0 || (attempt == 8 && location.authorizationStatus != .notDetermined) {
                if attempt == 0 { location.reacquire() }
                // If permission was granted during the wait, restart once now.
                else if location.cachedPreviewFix() == nil { location.reacquire() }
            }
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return nil }
        }
        return nil
    }

    func search(_ query: String) async {
        guard !busy, !navigating, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        busy = true
        defer { busy = false }
        error = nil
        results = []
        do {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.resultTypes = [.address, .pointOfInterest]
            if let fix = usableFix {
                request.region = MKCoordinateRegion(center: fix.coordinates.clLocationCoordinate2D,
                    latitudinalMeters: 50000, longitudinalMeters: 50000)
            }
            results = try await MKLocalSearch(request: request).start().mapItems
            if results.isEmpty { error = "没有搜索结果。" }
        } catch {
            self.error = "苹果地点搜索失败：\(error.localizedDescription)"
        }
    }

    func plan(to item: MKMapItem) async {
        guard !busy, !navigating else { return }
        busy = true
        defer { busy = false }
        error = nil
        preview = nil
        previewCacheAge = nil
        let fresh = await waitForMapFix(maxAge: 60, maxAccuracy: 100)
        guard let fix = fresh ?? location.cachedPreviewFix() else {
            error = "无法获取有效地图定位。\n" + location.diagnostic
            return
        }
        if fresh == nil {
            previewCacheAge = max(1, Int(ceil(abs(fix.timestamp.timeIntervalSinceNow) / 60)))
        }
        destination = item
        results = []
        do {
            let routes = try await core.getRoutes(initialLocation: fix, waypoints: [
                Waypoint(coordinate: GeographicCoordinate(cl: item.placemark.coordinate), kind: .break)
            ])
            preview = routes.first
            if preview == nil { error = "没有有效路线。" }
        } catch {
            self.error = "路线适配失败：\(error.localizedDescription)"
        }
    }

    func start() async {
        guard !busy, let preview else { return }
        busy = true
        defer { busy = false }
        guard let fix = await waitForMapFix(maxAge: 15, maxAccuracy: 50),
              let origin = preview.geometry.first else {
            error = "暂不满足导航定位精度要求。\n" + location.diagnostic
            return
        }
        let gap = CLLocation(latitude: fix.coordinates.lat, longitude: fix.coordinates.lng)
            .distance(from: CLLocation(latitude: origin.lat, longitude: origin.lng))
        guard gap <= max(100, fix.horizontalAccuracy * 2) else {
            error = "当前位置与路线起点相差约 \(Int(gap.rounded())) 米，请重新规划路线。"
            return
        }
        do {
            try core.startNavigation(route: preview, userLocation: fix)
            self.preview = nil
            self.previewCacheAge = nil
        } catch { self.error = "Ferrostar 启动失败：\(error.localizedDescription)" }
    }

    func stop() {
        core.stopNavigation()
        state = nil
        activeRoute = nil
        preview = nil
        previewCacheAge = nil
        destination = nil
        location.startUpdating()
    }
}

struct CompatibilityView: View {
    @StateObject private var model = CompatibilityModel()
    @State private var query = ""
    @State private var showResults = false
    @State private var instructionsExpanded = false
    @State private var instructionsSize = CGSize.zero

    var body: some View {
        NativeMapView(provider: model.location, geometry: model.displayRoute?.geometry ?? [],
            destination: model.destination, navigating: model.navigating,
            previewing: model.preview != nil,
            navigationLocation: model.state?.preferredUserLocation)
        .safeAreaInset(edge: .top) {
            VStack(spacing: 8) {
                if let state = model.state, state.isNavigating {
                    if let instruction = state.currentVisualInstruction {
                        InstructionsView(visualInstruction: instruction,
                            distanceToNextManeuver: state.currentProgress?.distanceToNextManeuver,
                            remainingSteps: state.remainingSteps,
                            isExpanded: $instructionsExpanded,
                            sizeWhenNotExpanded: $instructionsSize)
                    }
                    if state.isCalculatingNewRoute {
                        Text("Ferrostar 正在重新规划路线").padding(8).background(.regularMaterial)
                    }
                } else {
                    HStack {
                        TextField("搜索地点", text: $query)
                            .submitLabel(.search)
                            .onSubmit { search() }
                        Button(action: search) { Image(systemName: "magnifyingglass") }
                            .disabled(model.busy)
                    }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                Text("MapKit × Ferrostar 0.61.0 · 定位刷新测试")
                    .font(.caption2).padding(5).background(.regularMaterial, in: Capsule())
            }.padding(.horizontal)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if model.completed {
                    Button("已到达 · 结束") { model.stop() }.buttonStyle(.borderedProminent)
                } else if let progress = model.state?.currentProgress, model.navigating {
                    NavigationUIMuteButton(isMuted: model.muted) { model.core.spokenInstructionObserver.toggleMute() }
                    TripProgressView(progress: progress, onTapExit: { model.stop() })
                } else if let route = model.preview {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(model.destination?.name ?? "路线").font(.headline)
                            Text(String(format: "%.1f km · %.0f 分钟", route.distance / 1000,
                                        route.steps.reduce(0) { $0 + $1.duration } / 60))
                                .font(.subheadline)
                            if let minutes = model.previewCacheAge {
                                Text("上次定位 · \(minutes) 分钟前，仅供路线预览")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        Button("取消") { model.stop() }
                        Button("开始导航") { Task { await model.start() } }.buttonStyle(.borderedProminent).disabled(model.busy)
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                } else if model.busy {
                    ProgressView("正在请求苹果地图…").padding().background(.regularMaterial)
                }
            }.padding(.horizontal)
        }
        .sheet(isPresented: $showResults) {
            NavigationStack {
                List(Array(model.results.enumerated()), id: \.offset) { entry in
                    Button {
                        showResults = false
                        Task { await model.plan(to: entry.element) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(entry.element.name ?? "地点").font(.headline)
                            Text(entry.element.placemark.title ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("苹果地图搜索")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showResults = false } } }
            }
        }
        .alert("提示", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("确定") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .onAppear { model.location.startUpdating() }

    }

    private func search() {
        Task {
            await model.search(query)
            if !model.results.isEmpty { showResults = true }
        }
    }
}


// Native MapKit map and its own location callback share one coordinate basis.
// Keep the existing SwiftUI search, instructions and progress panels unchanged.
struct NativeMapView: UIViewRepresentable {
    let provider: MapKitLocationProvider
    let geometry: [GeographicCoordinate]
    let destination: MKMapItem?
    let navigating: Bool
    let previewing: Bool
    let navigationLocation: FerrostarCoreFFI.UserLocation?

    func makeCoordinator() -> Coordinator { Coordinator(provider: provider) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .realistic)
        map.showsTraffic = true
        map.showsCompass = false
        map.showsScale = false
        map.delegate = context.coordinator
        provider.attach(map)

        let tracking = MKUserTrackingButton(mapView: map)
        let compass = MKCompassButton(mapView: map)
        compass.compassVisibility = .visible
        let scale = MKScaleView(mapView: map)
        scale.scaleVisibility = .adaptive
        let controls = UIStackView(arrangedSubviews: [tracking, compass])
        controls.axis = .vertical
        controls.spacing = 12
        controls.alignment = .trailing
        controls.translatesAutoresizingMaskIntoConstraints = false
        scale.translatesAutoresizingMaskIntoConstraints = false
        map.addSubview(controls)
        map.addSubview(scale)
        NSLayoutConstraint.activate([
            controls.trailingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            controls.topAnchor.constraint(equalTo: map.safeAreaLayoutGuide.topAnchor, constant: 12),
            scale.leadingAnchor.constraint(equalTo: map.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            scale.bottomAnchor.constraint(equalTo: map.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
        map.setUserTrackingMode(.follow, animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        let routeChanged = c.geometry != geometry
        if routeChanged {
            if let overlay = c.overlay { map.removeOverlay(overlay) }
            c.overlay = nil
            c.geometry = geometry
            if geometry.count >= 2 {
                let points = geometry.map(\.clLocationCoordinate2D)
                let line = MKPolyline(coordinates: points, count: points.count)
                c.overlay = line
                map.addOverlay(line, level: .aboveRoads)
            }
        }
        let destCoordinate = destination.map { GeographicCoordinate(cl: $0.placemark.coordinate) }
        if c.destinationCoordinate != destCoordinate || c.destinationName != destination?.name {
            if let pin = c.destination { map.removeAnnotation(pin) }
            c.destination = nil
            c.destinationCoordinate = destCoordinate
            c.destinationName = destination?.name
            if let item = destination {
                let pin = MKPointAnnotation()
                pin.title = item.name ?? "目的地"
                pin.coordinate = item.placemark.coordinate
                c.destination = pin
                map.addAnnotation(pin)
            }
        }

        // Do not display a misleading snapped position far from the map's own fix.
        let native = provider.lastLocation
        let safeNavigationLocation = navigationLocation.flatMap { candidate -> FerrostarCoreFFI.UserLocation? in
            guard navigating, let native,
                  abs(native.timestamp.timeIntervalSinceNow) <= 15 else { return nil }
            let gap = CLLocation(latitude: native.coordinates.lat, longitude: native.coordinates.lng)
                .distance(from: CLLocation(latitude: candidate.coordinates.lat, longitude: candidate.coordinates.lng))
            return gap <= max(50, native.horizontalAccuracy) ? candidate : nil
        }
        if let location = safeNavigationLocation {
            let pin = c.navigation ?? NavigationPin()
            pin.coordinate = location.coordinates.clLocationCoordinate2D
            if c.navigation == nil {
                pin.title = "导航位置"
                c.navigation = pin
                map.addAnnotation(pin)
            }
        } else if let pin = c.navigation {
            map.removeAnnotation(pin)
            c.navigation = nil
        }

        if navigating && !c.wasNavigating {
            map.setUserTrackingMode(.followWithHeading, animated: true)
        } else if previewing && (routeChanged || !c.wasPreviewing), let overlay = c.overlay {
            map.setUserTrackingMode(.none, animated: false)
            map.setVisibleMapRect(overlay.boundingMapRect,
                edgePadding: UIEdgeInsets(top: 60, left: 35, bottom: 60, right: 35), animated: true)
        } else if !navigating && c.wasNavigating {
            map.setUserTrackingMode(.follow, animated: true)
        }
        c.wasNavigating = navigating
        c.wasPreviewing = previewing
    }

    final class NavigationPin: MKPointAnnotation {}

    final class Coordinator: NSObject, MKMapViewDelegate {
        let provider: MapKitLocationProvider
        var geometry: [GeographicCoordinate] = []
        var overlay: MKPolyline?
        var destination: MKPointAnnotation?
        var destinationCoordinate: GeographicCoordinate?
        var destinationName: String?
        var navigation: NavigationPin?
        var wasNavigating = false
        var wasPreviewing = false

        init(provider: MapKitLocationProvider) { self.provider = provider }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            provider.accept(userLocation)
        }

        func mapView(_ mapView: MKMapView, didFailToLocateUserWithError error: Error) {
            provider.recordMapError(error)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = 7
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }
            if annotation is NavigationPin {
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: "navigation") ??
                    MKAnnotationView(annotation: annotation, reuseIdentifier: "navigation")
                view.annotation = annotation
                let icon = UIImage(systemName: "location.north.circle.fill",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 30))
                view.image = icon?.withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
                return view
            }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "destination") as? MKMarkerAnnotationView ??
                MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "destination")
            view.annotation = annotation
            view.canShowCallout = true
            return view
        }
    }
}
