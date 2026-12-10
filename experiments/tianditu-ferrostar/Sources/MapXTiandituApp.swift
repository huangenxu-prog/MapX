import SwiftUI
import UIKit
import CoreLocation
import Combine
import FerrostarCore
import FerrostarCoreFFI
import FerrostarMapLibreUI
import FerrostarSwiftUI
import MapLibre
import MapLibreSwiftDSL
import MapLibreSwiftUI

@main struct MapXTiandituApp: App {
    var body: some Scene { WindowGroup { SetupView() } }
}

struct SetupView: View {
    @State private var key = ""
    @State private var style: URL?
    @State private var error = ""
    @State private var didTryBundledKey = false
    var body: some View {
        if let style {
            NavigationScreen(key: key, style: style)
        } else {
            Form {
                Section("天地图导航 · 实验版") {
                    SecureField("天地图 Key", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Key 仅用于本次会话，不写入仓库或用户设置。测试需具备地图、搜索、驾车规划权限。")
                    Button("打开地图") {
                        key = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !key.isEmpty else { return }
                        do { style = try Self.makeStyle(key: key) }
                        catch { self.error = "无法初始化地图样式。" }
                    }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                }
            }
            .task {
                guard !didTryBundledKey else { return }
                didTryBundledKey = true
                guard let bundled = Bundle.main.object(forInfoDictionaryKey: "MapXTiandituKey") as? String else { return }
                let value = bundled.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { return }
                do {
                    key = value
                    style = try Self.makeStyle(key: value)
                } catch {
                    self.error = "内置配置读取失败，请检查天地图 Key。"
                }
            }
        }
    }
    static func makeStyle(key: String) throws -> URL {
        let safe = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        func source(_ kind: String) -> [String: Any] {
            let url = "https://t0.tianditu.gov.cn/\(kind)_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER=\(kind)&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={z}&TILEROW={y}&TILECOL={x}&tk=\(safe)"
            return ["type":"raster","tiles":[url],"tileSize":256,"minzoom":1,"maxzoom":18,"attribution":"天地图"]
        }
        let json: [String:Any] = [
            "version":8,"name":"天地图","sources":["base":source("vec"),"labels":source("cva")],
            "layers":[["id":"base","type":"raster","source":"base"],["id":"labels","type":"raster","source":"labels"]]
        ]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mapx-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
}
@MainActor final class NavModel: ObservableObject {
    let provider: TDTProvider
    let location: CoreLocationProvider
    let core: FerrostarCore
    @Published var state: NavigationState?
    @Published var activeRoute: Route?
    @Published var preview: Route?
    @Published var results: [TDTPlace] = []
    @Published var destination: TDTPlace?
    @Published var fix: UserLocation?
    @Published var camera = MapViewCamera.center(CLLocationCoordinate2D(latitude: 29.995, longitude: 120.58), zoom: 12)
    @Published var error: String?
    @Published var busy = false
    @Published var muted = false
    private var cancellables = Set<AnyCancellable>()
    private var centered = false
    init(key: String) {
        provider = TDTProvider(key: key)
        location = CoreLocationProvider(activityType: .automotiveNavigation, allowBackgroundLocationUpdates: false)
        let config = SwiftNavigationControllerConfig(
            waypointAdvance: .waypointWithinRange(100),
            stepAdvanceCondition: stepAdvanceDistanceEntryAndExit(distanceToEndOfStep: 30, distanceAfterEndOfStep: 5, minimumHorizontalAccuracy: 32),
            arrivalStepAdvanceCondition: stepAdvanceDistanceToEndOfStep(distance: 10, minimumHorizontalAccuracy: 32),
            routeDeviationTracking: .staticThreshold(minimumHorizontalAccuracy: 15, maxAcceptableDeviation: 50),
            snappedLocationCourseFiltering: .snapToRoute)
        core = FerrostarCore(customRouteProvider: provider, locationProvider: location, navigationControllerConfig: config)
        core.minimumTimeBeforeRecalculation = 15
        core.$state.receive(on: DispatchQueue.main).sink { [weak self] in self?.state = $0 }.store(in: &cancellables)
        core.$route.receive(on: DispatchQueue.main).sink { [weak self] in self?.activeRoute = $0 }.store(in: &cancellables)
        location.$lastLocation.receive(on: DispatchQueue.main).sink { [weak self] fix in
            guard let self else { return }
            self.fix = fix
            if let fix, !self.centered, self.isFresh(fix) {
                self.centered = true
                self.camera = .center(fix.clLocation.coordinate, zoom: 15)
            }
        }.store(in: &cancellables)
    }
    var navigating: Bool { state?.isNavigating == true }
    func isFresh(_ f: UserLocation) -> Bool {
        f.horizontalAccuracy >= 0 && f.horizontalAccuracy <= 50 && abs(f.timestamp.timeIntervalSinceNow) < 15
    }
    func locate() {
        guard let f = fix, isFresh(f) else { error = TDTError.noFix.localizedDescription; return }
        camera = .center(f.clLocation.coordinate, zoom: 16)
    }
    func search(_ query: String) async {
        guard !busy, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let f = fix, isFresh(f) else { error = TDTError.noFix.localizedDescription; return }
        busy = true; defer { busy = false }; results = []
        do { results = try await provider.search(query, near: f.coordinates); if results.isEmpty { error = "未找到地点。" } }
        catch { self.error = "天地图搜索失败，请检查网络、Key权限或配额。" }
    }
    func plan(_ place: TDTPlace) async {
        guard !busy, let f = fix, isFresh(f) else { error = TDTError.noFix.localizedDescription; return }
        busy = true; defer { busy = false }
        preview = nil; destination = place
        do {
            let routes = try await core.getRoutes(initialLocation: f, waypoints: [Waypoint(coordinate: place.point, kind: .break)])
            guard let route = routes.first else { throw TDTError.invalidResponse }
            preview = route
            camera = .boundingBox(MLNCoordinateBounds(sw: route.bbox.sw.clLocationCoordinate2D, ne: route.bbox.ne.clLocationCoordinate2D),
                edgePadding: UIEdgeInsets(top: 100,left: 40,bottom: 140,right: 40))
        } catch { self.error = error.localizedDescription }
    }
    func start() {
        guard let route = preview, let f = fix, isFresh(f), let origin = route.geometry.first else { error = TDTError.noFix.localizedDescription; return }
        guard TDTProvider.meters(origin, f.coordinates) <= max(80,f.horizontalAccuracy*2) else { error = "当前位置已变化，请重新规划。"; return }
        do {
            try core.startNavigation(route: route, userLocation: f)
            preview = nil
            camera = .automotiveNavigation()
            UIApplication.shared.isIdleTimerDisabled = true
        } catch { self.error = "无法启动导航。" }
    }
    func stop() {
        core.stopNavigation(); preview = nil; destination = nil
        UIApplication.shared.isIdleTimerDisabled = false
        location.startUpdating()
        if let f = fix { camera = .center(f.clLocation.coordinate, zoom: 15) }
    }
    func toggleMute() { core.spokenInstructionObserver.toggleMute(); muted = core.spokenInstructionObserver.isMuted }
}
struct NavigationScreen: View {
    @StateObject private var model: NavModel
    let style: URL
    @State private var query = ""
    @State private var showResults = false
    init(key: String, style: URL) { self.style = style; _model = StateObject(wrappedValue: NavModel(key: key)) }
    var body: some View {
        DynamicallyOrientingNavigationView(styleURL: style, camera: $model.camera, navigationState: model.state,
            isMuted: model.muted, onTapMute: model.toggleMute, onTapExit: model.stop) {
            if let route = model.preview {
                RouteStyleLayer(polyline: MLNPolylineFeature(coordinates: route.geometry.map(\.clLocationCoordinate2D)),
                    identifier: "preview", style: ActiveRouteStyle())
            }
            if let place = model.destination {
                let source = ShapeSource(identifier: "destination") { MLNPointFeature(coordinate: place.point.clLocationCoordinate2D) }
                CircleStyleLayer(identifier: "destination-pin", source: source).radius(8).color(.systemRed).strokeWidth(2).strokeColor(.white)
            }
        }
        .unsafeMapViewControllerModifier { controller in controller.mapView.showsUserLocation = true }
        .safeAreaInset(edge: .top) {
            if !model.navigating && model.activeRoute == nil {
                HStack {
                    TextField("搜索目的地", text: $query).submitLabel(.search).onSubmit(search)
                    Button(action: search) { Image(systemName: "magnifyingglass") }.disabled(model.busy)
                }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)).padding(.horizontal)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if model.busy { ProgressView("天地图请求中…").padding(8).background(.regularMaterial) }
                if model.state?.isCalculatingNewRoute == true { Text("正在重新规划").padding(8).background(.regularMaterial) }
                if let route = model.preview {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(model.destination?.name ?? "目的地").font(.headline)
                            Text(String(format: "%.1f km · 约 %.0f 分钟",route.distance/1000,route.steps.reduce(0){$0+$1.duration}/60)).font(.caption)
                        }
                        Spacer()
                        Button("取消", action: model.stop)
                        Button("开始导航", action: model.start).buttonStyle(.borderedProminent)
                    }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                } else if model.activeRoute != nil && !model.navigating {
                    Button("结束导航", action: model.stop).buttonStyle(.borderedProminent)
                } else if !model.navigating {
                    HStack { Text(model.fix.map { "定位 ±\(Int($0.horizontalAccuracy)) m" } ?? "等待定位").font(.caption)
                        Spacer(); Button(action: model.locate) { Image(systemName:"location.fill") }
                    }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                Text("天地图 · Ferrostar · 实验版").font(.caption2).padding(4).background(.regularMaterial)
            }.padding(.horizontal)
        }
        .sheet(isPresented: $showResults) {
            NavigationStack {
                List(model.results) { p in
                    Button { showResults = false; Task { await model.plan(p) } } label: {
                        VStack(alignment: .leading) { Text(p.name); Text(p.address).font(.caption).foregroundStyle(.secondary) }
                    }
                }.navigationTitle("搜索结果")
            }
        }
        .alert("提示", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("确定") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .onAppear { model.location.startUpdating() }
        .onDisappear { model.core.stopNavigation(); UIApplication.shared.isIdleTimerDisabled = false; try? FileManager.default.removeItem(at: style) }
    }
    private func search() { Task { await model.search(query); showResults = !model.results.isEmpty } }
}
