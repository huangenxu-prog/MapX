import CarMapsKit
import CoreLocation
import Foundation

@MainActor
final class PlaceSearchService {
    func search(_ query: String, near center: CLLocationCoordinate2D?) async throws -> [Place] {
        let text = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        guard let c = center, CLLocationCoordinate2DIsValid(c) else { throw RoutingError.badResponse("请先获取当前位置") }
        let bounds = "\(max(-180,c.longitude-1)),\(max(-90,c.latitude-1)),\(min(180,c.longitude+1)),\(min(90,c.latitude+1))"
        let body = try await TiandituHTTP.request("v2/search",type:"query",payload:["keyWord":text,"level":12,"mapBound":bounds,"queryType":1,"start":0,"count":20])
        guard let obj = try JSONSerialization.jsonObject(with:body) as? [String:Any],
              let status = obj["status"] as? [String:Any], String(describing:status["infocode"] ?? "") == "1000"
        else { throw RoutingError.badResponse("天地图搜索失败") }
        return (obj["pois"] as? [[String:Any]] ?? []).compactMap { p in
            guard let name = p["name"] as? String, let ll = p["lonlat"] as? String,
                  let point = TiandituRouteAdapter.coordinate(ll) else { return nil }
            return Place(id:"tianditu:"+(p["hotPointID"] as? String ?? "\(ll):\(name)"),name:name,coordinate:point,
                         address:p["address"] as? String,phone:p["phone"] as? String,source:"tianditu")
        }
    }
    func details(for place: Place) async -> Place { place }
}
