import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Converts the actual Tianditu driving XML. No fabricated straight-line geometry.
public enum TiandituRouteAdapter {
    public static func coordinate(_ value: String) -> GeoCoordinate? {
        let values = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard values.count == 2, let lon = Double(values[0]), let lat = Double(values[1]),
              lon.isFinite, lat.isFinite, abs(lon) <= 180, abs(lat) <= 90 else { return nil }
        return GeoCoordinate(latitude: lat, longitude: lon)
    }

    public static func parse(_ data: Data, from origin: GeoCoordinate, to destination: GeoCoordinate) throws -> Route {
        let xml = DriveXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = xml
        guard parser.parse(), xml.root == "result",
              let km = Double(xml.distance), km.isFinite, km > 0,
              let seconds = Double(xml.duration), seconds.isFinite, seconds > 0,
              !xml.items.isEmpty else { throw RoutingError.badResponse("天地图未返回有效路线") }
        var points: [GeoCoordinate] = []
        for v in xml.geometry.split(separator: ";") {
            guard let p = coordinate(String(v)) else { throw RoutingError.badResponse("路线坐标异常") }
            if points.last != p { points.append(p) }
        }
        guard points.count > 1, let first = points.first, let last = points.last,
              GeoMath.distance(first, origin) <= 100, GeoMath.distance(last, destination) <= 100
        else { throw RoutingError.badResponse("路线与定位坐标不一致") }
        var cumulative = [0.0]
        for i in 1..<points.count { cumulative.append(cumulative[i-1] + GeoMath.distance(points[i-1], points[i])) }
        let length = cumulative.last!
        guard length > 0, abs(length-km*1000) <= max(100,km*1000*0.15) else {
            throw RoutingError.badResponse("路线里程与几何不一致")
        }
        var anchors: [Int] = []
        for item in xml.items {
            guard let p = coordinate(item.anchor), !item.guide.isEmpty else { throw RoutingError.badResponse("缺少转向信息") }
            let start = anchors.last.map { $0+1 } ?? 0
            let matches = points.indices.filter { $0 >= start && points[$0] == p }
            guard matches.count == 1, let index = matches.first else { throw RoutingError.badResponse("转向点无法唯一定位") }
            anchors.append(index)
        }
        var steps: [RouteStep] = []
        for (i,item) in xml.items.enumerated() {
            let a = i == 0 ? 0 : anchors[i]
            let b = i+1 < anchors.count ? anchors[i+1] : points.count-1
            guard b > a else { throw RoutingError.badResponse("无效分段") }
            let fraction = (cumulative[b]-cumulative[a])/length
            // In the provider's real response, each guide describes travel from its
            // anchor TO the next turn. CarMaps' next maneuver lives AT the next
            // step's start. Use the explicit "并..." suffix, never the following
            // road's future turn. Unknown wording stays neutral, not a guessed turn.
            let text = i == 0 ? item.guide : maneuverText(xml.items[i-1].guide)
            let maneuver = i == 0 ? Maneuver(kind: .depart,direction: .none) : maneuverFor(text)
            var step = RouteStep(maneuver: maneuver, roadName: item.road,
                distance: km*1000*fraction, expectedTravelTime: seconds*fraction,
                location: points[a], geometry: Array(points[a...b]))
            step.nativeInstruction = text
            steps.append(step)
        }
        var arrival = RouteStep(maneuver: .init(kind: .arrive,direction: .none), roadName: "",
            distance: 0, expectedTravelTime: 0, location: last, geometry: [last])
        arrival.nativeInstruction = "到达目的地"
        steps.append(arrival)
        return Route(distance: km*1000, expectedTravelTime: seconds, geometry: points, steps: steps,
            summary: xml.items.first(where: {!$0.road.isEmpty})?.road ?? "天地图")
    }
    static func maneuverText(_ guide: String) -> String {
        if let range = guide.range(of: "并", options: .backwards) {
            let suffix = String(guide[range.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，。")))
            if !suffix.isEmpty { return suffix }
        }
        return "请按路线行驶"
    }
    static func maneuverFor(_ text: String) -> Maneuver {
        if text.contains("掉头") || text.contains("调头") { return .init(kind:.turn,direction:.uturn) }
        if text.contains("左转") && !text.contains("右转") { return .init(kind:.turn,direction:.left) }
        if text.contains("右转") && !text.contains("左转") { return .init(kind:.turn,direction:.right) }
        if text.contains("直行") && !text.contains("左转") && !text.contains("右转") { return .init(kind:.continue,direction:.straight) }
        return .init(kind:.other,direction:.none)
    }
}
private final class DriveXML: NSObject, XMLParserDelegate {
    struct Item { var anchor = ""; var guide = ""; var road = "" }
    var root = "", distance = "", duration = "", geometry = ""
    var items: [Item] = []
    private var stack: [String] = []
    private var value = ""
    private var item: Item?
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes attributeDict: [String:String] = [:]) {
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
