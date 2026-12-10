import Foundation
import CoreLocation
import FerrostarCore
import FerrostarCoreFFI

enum TDTError: LocalizedError {
    case invalidResponse, invalidGeometry, anchor(Int), originMismatch, endpointMismatch, missingKey, noFix
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "天地图未返回有效结果，请检查网络、Key权限及配额。"
        case .invalidGeometry: return "天地图路线几何或里程不完整，拒绝开始导航。"
        case .anchor(let i): return "路线转折点 \(i + 1) 无法唯一对齐原始轨迹。"
        case .originMismatch: return "路线起点与实时定位不一致，请检查坐标基准。"
        case .endpointMismatch: return "路线终点与目的地不一致。"
        case .missingKey: return "请输入有权限的天地图测试 Key。"
        case .noFix: return "尚未获得新鲜、准确的手机定位。"
        }
    }
}
struct TDTPlace: Identifiable {
    let id: UUID = UUID()
    let name: String
    let address: String
    let point: GeographicCoordinate
}
struct TDTProvider: CustomRouteProvider {
    let key: String
    static func point(_ text: String) -> GeographicCoordinate? {
        let p = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard p.count == 2, let lon = Double(p[0]), let lat = Double(p[1]),
              lon.isFinite, lat.isFinite, abs(lon) <= 180, abs(lat) <= 90 else { return nil }
        return GeographicCoordinate(lat: lat, lng: lon)
    }
    static func meters(_ a: GeographicCoordinate, _ b: GeographicCoordinate) -> Double {
        CLLocation(latitude: a.lat, longitude: a.lng).distance(from: CLLocation(latitude: b.lat, longitude: b.lng))
    }
    private func request(_ path: String, type: String, payload: [String: Any]) async throws -> Data {
        guard !key.isEmpty else { throw TDTError.missingKey }
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        var c = URLComponents(string: "https://api.tianditu.gov.cn/" + path)!
        c.queryItems = [.init(name: "type", value: type), .init(name: "postStr", value: String(decoding: json, as: UTF8.self)), .init(name: "tk", value: key)]
        var req = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw TDTError.invalidResponse }
            return data
        } catch {
            try Task.checkCancellation()
            throw TDTError.invalidResponse // Do not expose request URLs containing the Key.
        }
    }
    func search(_ text: String, near p: GeographicCoordinate) async throws -> [TDTPlace] {
        let bound = "\(max(-180,p.lng-1)),\(max(-90,p.lat-1)),\(min(180,p.lng+1)),\(min(90,p.lat+1))"
        let data = try await request("v2/search", type: "query", payload: ["keyWord": text, "level": 12, "mapBound": bound, "queryType": 1, "start": 0, "count": 20])
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = object["status"] as? [String: Any],
              String(describing: status["infocode"] ?? "") == "1000" else { throw TDTError.invalidResponse }
        return (object["pois"] as? [[String: Any]] ?? []).compactMap {
            guard let name = $0["name"] as? String, let ll = $0["lonlat"] as? String,
                  let p = Self.point(ll) else { return nil }
            return TDTPlace(name: name, address: $0["address"] as? String ?? "", point: p)
        }
    }
    func getRoutes(userLocation: UserLocation, waypoints: [Waypoint]) async throws -> [Route] {
        guard waypoints.count == 1, let destination = waypoints.first else { throw TDTError.invalidResponse }
        let origin = userLocation.coordinates
        let end = destination.coordinate
        let data = try await request("drive", type: "search", payload: [
            "orig": "\(origin.lng),\(origin.lat)", "dest": "\(end.lng),\(end.lat)", "style": "0"
        ])
        let route = try Self.convert(data, destination: destination)
        guard let a = route.geometry.first, let b = route.geometry.last else { throw TDTError.invalidGeometry }
        guard Self.meters(a, origin) <= max(80, userLocation.horizontalAccuracy * 2) else { throw TDTError.originMismatch }
        guard Self.meters(b, end) <= 100 else { throw TDTError.endpointMismatch }
        return [route]
    }
    static func convert(_ data: Data, destination: Waypoint) throws -> Route {
        let xml = DriveXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = xml
        guard parser.parse(), xml.root == "result",
              let km = Double(xml.distance), km.isFinite, km > 0,
              let seconds = Double(xml.duration), seconds.isFinite, seconds > 0,
              !xml.items.isEmpty else { throw TDTError.invalidResponse }
        var geometry: [GeographicCoordinate] = []
        for value in xml.geometry.split(separator: ";") {
            guard let p = point(String(value)) else { throw TDTError.invalidGeometry }
            if geometry.last != p { geometry.append(p) }
        }
        guard geometry.count >= 2, let first = geometry.first, let last = geometry.last else { throw TDTError.invalidGeometry }
        var cumulative = [0.0]
        for i in 1..<geometry.count { cumulative.append(cumulative[i-1] + meters(geometry[i-1], geometry[i])) }
        let total = cumulative.last!
        guard total > 0, abs(total - km*1000) <= max(100, km*1000*0.15) else { throw TDTError.invalidGeometry }
        // The real provider sample's turnlatlon marks the beginning of the described road segment.
        // Use the next anchor as the boundary; the initial access stub belongs to the first step.
        // Never invent missing geometry or choose between repeated, ambiguous anchors.
        var anchors: [Int] = []
        for (i, item) in xml.items.enumerated() {
            guard let p = point(item.anchor), !item.guide.isEmpty else { throw TDTError.anchor(i) }
            let start = anchors.last.map { $0 + 1 } ?? 0
            let indices = geometry.indices.filter { $0 >= start && geometry[$0] == p }
            guard indices.count == 1, let index = indices.first else { throw TDTError.anchor(i) }
            anchors.append(index)
        }
        var steps: [RouteStep] = []
        for (i, item) in xml.items.enumerated() {
            let a = i == 0 ? 0 : anchors[i]
            let b = i + 1 < anchors.count ? anchors[i+1] : geometry.count-1
            guard b > a else { throw TDTError.anchor(i) }
            let length = cumulative[b]-cumulative[a]
            let distance = km*1000*length/total
            let final = i == xml.items.count-1
            let guide = item.guide
            let visual = VisualInstruction(primaryContent: VisualInstructionContent(text: guide, maneuverType: final ? .arrive : nil,
                maneuverModifier: nil, roundaboutExitDegrees: nil, laneInfo: nil, exitNumbers: []),
                secondaryContent: nil, subContent: nil, triggerDistanceBeforeManeuver: distance+1)
            let voice = SpokenInstruction(text: guide, ssml: nil, triggerDistanceBeforeManeuver: min(distance, 150), utteranceId: UUID())
            steps.append(RouteStep(geometry: Array(geometry[a...b]), distance: distance, duration: seconds*length/total,
                roadName: item.road.isEmpty ? nil : item.road, exits: [], instruction: guide,
                visualInstructions: [visual], spokenInstructions: [voice], annotations: nil, incidents: [],
                drivingSide: nil, roundaboutExitNumber: nil))
        }
        let sw = GeographicCoordinate(lat: geometry.map(\.lat).min()!, lng: geometry.map(\.lng).min()!)
        let ne = GeographicCoordinate(lat: geometry.map(\.lat).max()!, lng: geometry.map(\.lng).max()!)
        return Route(geometry: geometry, bbox: BoundingBox(sw: sw, ne: ne), distance: km*1000,
            waypoints: [Waypoint(coordinate: first, kind: .break), Waypoint(coordinate: last, kind: destination.kind, properties: destination.properties)], steps: steps)
    }
}
private final class DriveXML: NSObject, XMLParserDelegate {
    struct Item { var anchor = ""; var guide = ""; var road = "" }
    var root = "", distance = "", duration = "", geometry = ""
    var items: [Item] = []
    private var stack: [String] = []
    private var value = ""
    private var item: Item?
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes attributeDict: [String : String] = [:]) {
        if stack.isEmpty { root = elementName }
        stack.append(elementName); value = ""
        if stack == ["result","routes","item"] { item = Item() }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if stack == ["result","distance"] { distance = s }
        if stack == ["result","duration"] { duration = s }
        if stack == ["result","routelatlon"] { geometry = s }
        if stack == ["result","routes","item","turnlatlon"] { item?.anchor = s }
        if stack == ["result","routes","item","strguide"] { item?.guide = s }
        if stack == ["result","routes","item","streetName"] { item?.road = s }
        if stack == ["result","routes","item"], let item { items.append(item); self.item = nil }
        _ = stack.popLast(); value = ""
    }
}
