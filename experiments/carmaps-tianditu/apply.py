#!/usr/bin/env python3
"""Apply an isolated Tianditu adapter to the pinned CarMaps checkout."""
import json,sys
from pathlib import Path
root=Path(sys.argv[1])
here=Path(__file__).resolve().parent
def edit(path,old,new):
    p=root/path
    s=p.read_text()
    assert s.count(old)==1, f"unexpected upstream: {path}: {old[:100]}"
    p.write_text(s.replace(old,new))
def install(name,path):
    (root/path).write_text((here/name).read_text())
kit="Packages/CarMapsKit/Sources/CarMapsKit/Routing/"
edit(kit+"OSRMClient.swift",'baseURL.appendingPathComponent("route/v1/\\(profile)/\\(coords)")','baseURL.appendingPathComponent("route/v1/\\(profile)")')
edit(kit+"OSRMClient.swift","        components.queryItems = [",'        components.percentEncodedPath += "/" + coords\n        components.queryItems = [')
edit(kit+"Route.swift","public struct RouteStep: Hashable, Sendable {","public struct RouteStep: Hashable, Sendable {\n    public var nativeInstruction: String? = nil")
edit(kit+"InstructionFormatter.swift","    public func instruction(for step: RouteStep) -> String {","    public func instruction(for step: RouteStep) -> String {\n        if let native = step.nativeInstruction { return native }")
edit(kit+"InstructionFormatter.swift",r'        "\(prefix(distance: distance)), \(lowercasedFirst(instruction(for: step)))"',r'''        if let native = step.nativeInstruction {
            return "前方\(formatDistance(distance))，\(native)"
        }
        return "\(prefix(distance: distance)), \(lowercasedFirst(instruction(for: step)))"''')
install("TiandituRouteAdapter.swift",kit+"TiandituRouteAdapter.swift")
install("TiandituAdapterTests.swift","Packages/CarMapsKit/Tests/CarMapsKitTests/TiandituAdapterTests.swift")
install("TiandituClient.swift","App/Sources/Navigation/TiandituClient.swift")
install("PlaceSearchService.swift","App/Sources/Search/PlaceSearchService.swift")
install("CarMapsApp.swift","App/Sources/App/CarMapsApp.swift")
edit("App/Sources/App/AppEnvironment.swift","routing: OSRMClient(baseURL: AppConfiguration.routingServerURL),","routing: TiandituRoutingProvider(),")
edit("App/Sources/Support/Formatting.swift",'        case .depart: return "location.north.line.fill"','        case .depart: return "location.north.line.fill"\n        case .other where maneuver.direction == .none: return "point.topleft.down.curvedto.point.bottomright.up"')
nav="App/Sources/Navigation/NavigationController.swift"
edit(nav,'utterance.voice = AVSpeechSynthesisVoice(language: preferred.hasPrefix(language) ? preferred : language)','utterance.voice = AVSpeechSynthesisVoice(language: text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ? "zh-CN" : (preferred.hasPrefix(language) ? preferred : language))')
edit(nav,'guard let origin = location.location?.coordinate else {','guard let fix = location.location, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 50, abs(fix.timestamp.timeIntervalSinceNow) < 15 else {')
edit(nav,'routing.routes(from: GeoCoordinate(origin), to: destination.coordinate)\n            // Ignore','routing.routes(from: GeoCoordinate(fix.coordinate), to: destination.coordinate)\n            // Ignore')
edit(nav,'        begin(route: routes[index], to: destination)','''        guard let fix = location.location, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 50,
              abs(fix.timestamp.timeIntervalSinceNow) < 15,
              let origin = routes[index].geometry.first,
              GeoMath.distance(GeoCoordinate(fix.coordinate), origin) <= 100 else {
            state = .failed(destination: destination, message: "定位已过期或当前位置已变化，请重新规划。")
            return
        }
        begin(route: routes[index], to: destination)''')
edit(nav,'guard var engine, case let .navigating(destination, _) = state else { return }','guard var engine, case let .navigating(destination, _) = state, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 65, abs(fix.timestamp.timeIntervalSinceNow) < 15 else { return }')
# Only change service boundaries; preserve original CarMaps route tracking engine.
# Use a real Tianditu raster pack with the original CarMaps route/pin overlays.
p=root/"MapPacks/tianditu"
p.mkdir(exist_ok=True)
pack=json.loads((root/"MapPacks/neon-city/pack.json").read_text())
pack.update(id="tianditu",name="天地图",summary="天地图在线底图与地名",inspiration="Tianditu WMTS",author="MapX",styleOverride="style.json")
pack["theme"]["isDark"]=False
pack["theme"]["route"].update(line="#246BFD",casing="#FFFFFF",width=7)
def raster(kind):
    url=f"https://t0.tianditu.gov.cn/{kind}_w/wmts?SERVICE=WMTS&REQUEST=GetTile&VERSION=1.0.0&LAYER={kind}&STYLE=default&TILEMATRIXSET=w&FORMAT=tiles&TILEMATRIX={{z}}&TILEROW={{y}}&TILECOL={{x}}&tk=TDT_KEY_PLACEHOLDER"
    return {"type":"raster","tiles":[url],"tileSize":256,"minzoom":1,"maxzoom":18,"attribution":"天地图"}
style={"version":8,"name":"天地图","sources":{"base":raster("vec"),"labels":raster("cva")},"layers":[{"id":"base","type":"raster","source":"base"},{"id":"labels","type":"raster","source":"labels"}]}
(p/"pack.json").write_text(json.dumps(pack,ensure_ascii=False,indent=2)+"\n")
(p/"style.json").write_text(json.dumps(style,ensure_ascii=False,indent=2)+"\n")
store="App/Sources/Styles/MapPackStore.swift"
edit(store,'static let defaultPackID = "neon-city"','static let defaultPackID = "tianditu"')
edit(store,'private static let selectedKey = "selectedMapPack"','private static let selectedKey = "tiandituSelectedMapPack"')
edit(store,'packs = all','''// Only the tested provider is selectable in this experiment.
        packs = all.filter { $0.id == Self.defaultPackID && $0.origin == .bundled }''')
edit(store,'        if let override = loaded.styleOverrideURL { return override }','''        if loaded.id == Self.defaultPackID {
            guard let key = TiandituKey.read(), let override = loaded.styleOverrideURL,
                  let json = try? String(contentsOf: override, encoding: .utf8) else { return nil }
            let output = Self.stylesCacheDirectory.appendingPathComponent("tianditu-runtime.json")
            do {
                try Data(json.replacingOccurrences(of: "TDT_KEY_PLACEHOLDER", with: key).utf8)
                    .write(to: output, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return output
            } catch { return nil }
        }
        if let override = loaded.styleOverrideURL { return override }''')
edit("App/Sources/Map/MapScreen.swift",'                MapControlButton(systemImage: "paintpalette.fill", label: "Map styles") { sheet = .styles }\n','')
edit("App/Sources/Map/MapScreen.swift",'                MapControlButton(systemImage: "arrow.down.circle.fill", label: "Offline maps") { sheet = .offline }\n','')
edit("App/Sources/CarPlay/CarPlayCoordinator.swift",'                CPBarButton(image: UIImage(systemName: "paintpalette.fill")!) { [weak self] _ in self?.showStyles() },\n','')
edit("App/Sources/Map/MapController.swift",'CLLocationCoordinate2D(latitude: 19.4326, longitude: -99.1332)','CLLocationCoordinate2D(latitude: 29.995, longitude: 120.58)')
edit("Config/Base.xcconfig","CARMAPS_BUNDLE_ID_PREFIX = org.carmaps","CARMAPS_BUNDLE_ID_PREFIX = com.huangenxu.carmapstianditu")
edit("App/Resources/Info.plist","<string>CarMaps</string>","<string>CarMaps 天地图</string>")
print("Tianditu adapter installed; original CarMaps navigation engine preserved")
