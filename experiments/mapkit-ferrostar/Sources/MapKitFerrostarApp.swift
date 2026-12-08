import SwiftUI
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

// This host only binds Apple UI/location/search to the upstream navigation SDK.
// It intentionally does not implement navigation algorithms.
@MainActor
final class CompatibilityModel: ObservableObject {
    let location: CoreLocationProvider
    let core: FerrostarCore
    @Published var fix: FerrostarCoreFFI.UserLocation?
    @Published var state: NavigationState?
    @Published var activeRoute: Route?
    @Published var preview: Route?
    @Published var results: [MKMapItem] = []
    @Published var destination: MKMapItem?
    @Published var error: String?
    @Published var busy = false
    @Published var muted = false
    private var subscriptions = Set<AnyCancellable>()

    init() {
        let location = CoreLocationProvider(activityType: .automotiveNavigation, allowBackgroundLocationUpdates: true)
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
            if let fix {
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
        guard let fix, fix.horizontalAccuracy >= 0 else {
            error = "尚未获得有效定位，请允许位置权限。"
            return
        }
        busy = true
        defer { busy = false }
        error = nil
        preview = nil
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

    func start() {
        guard let preview, let fix else { return }
        do {
            try core.startNavigation(route: preview, userLocation: fix)
            self.preview = nil
        } catch { self.error = "Ferrostar 启动失败：\(error.localizedDescription)" }
    }

    func stop() {
        core.stopNavigation()
        state = nil
        activeRoute = nil
        preview = nil
        destination = nil
        location.startUpdating()
    }
}

struct CompatibilityView: View {
    @StateObject private var model = CompatibilityModel()
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var query = ""
    @State private var showResults = false
    @State private var instructionsExpanded = false
    @State private var instructionsSize = CGSize.zero

    var body: some View {
        Map(position: $camera) {
            UserAnnotation()
            if let route = model.displayRoute, route.geometry.count >= 2 {
                MapPolyline(coordinates: route.geometry.map(\.clLocationCoordinate2D))
                    .stroke(.blue, lineWidth: 7)
            }
            if let destination = model.destination {
                Marker(destination.name ?? "目的地", coordinate: destination.placemark.coordinate)
            }
            if model.navigating, let user = model.state?.preferredUserLocation {
                Annotation("导航位置", coordinate: user.coordinates.clLocationCoordinate2D) {
                    Image(systemName: "location.north.circle.fill").font(.title).foregroundStyle(.blue)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, showsTraffic: true))
        .mapControls { MapCompass(); MapUserLocationButton(); MapScaleView() }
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
                Text("MapKit × Ferrostar 0.61.0 · 兼容性测试")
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
                        }
                        Spacer()
                        Button("取消") { model.stop() }
                        Button("开始导航") { model.start() }.buttonStyle(.borderedProminent)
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
        .onChange(of: model.preview) { _, route in
            guard let route else { return }
            let points = route.geometry.map(\.clLocationCoordinate2D)
            let line = MKPolyline(coordinates: points, count: points.count)
            camera = .rect(line.boundingMapRect.insetBy(dx: -line.boundingMapRect.size.width * 0.18 - 400,
                                                        dy: -line.boundingMapRect.size.height * 0.18 - 400))
        }
        .onChange(of: model.state?.isNavigating) { _, navigating in
            if navigating == true { camera = .userLocation(followsHeading: true, fallback: .automatic) }
        }
    }

    private func search() {
        Task {
            await model.search(query)
            if !model.results.isEmpty { showResults = true }
        }
    }
}
