import CarMapsKit
import Foundation
import Security
import CoreLocation

enum TiandituKey {
    private static var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"MapX.CarMaps.Tianditu",
         kSecAttrAccount as String:"api-key"]
    }
    static func read() -> String? {
        if let v = Bundle.main.object(forInfoDictionaryKey:"MapXTiandituKey") as? String, valid(v) { return v }
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&result) == errSecSuccess, let data = result as? Data,
              let key = String(data:data,encoding:.utf8), valid(key) else { return nil }
        return key
    }
    static func valid(_ key: String) -> Bool {
        key.utf8.count == 32 && key.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    static func save(_ key: String) -> Bool {
        guard valid(key) else { return false }
        let value = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary,[kSecValueData as String:value] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var q = query
        q[kSecValueData as String] = value
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary,nil) == errSecSuccess
    }
}
enum TiandituHTTP {
    static func request(_ path: String,type: String,payload: [String:Any]) async throws -> Data {
        guard let key = TiandituKey.read() else { throw RoutingError.badResponse("天地图 Key 未配置") }
        let data = try JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys])
        var url = URLComponents(string:"https://api.tianditu.gov.cn/"+path)!
        url.queryItems = [.init(name:"type",value:type),.init(name:"postStr",value:String(decoding:data,as:UTF8.self)),.init(name:"tk",value:key)]
        let request = URLRequest(url:url.url!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:20)
        do {
            let (body,response) = try await URLSession.shared.data(for:request)
            guard let http = response as? HTTPURLResponse,(200..<300).contains(http.statusCode) else { throw RoutingError.badResponse("天地图请求失败") }
            return body
        } catch {
            try Task.checkCancellation()
            throw RoutingError.badResponse("天地图请求失败，请检查网络及配额")
        }
    }
}
struct TiandituRoutingProvider: RoutingProvider {
    func routes(from origin:GeoCoordinate,to destination:GeoCoordinate) async throws -> [Route] {
        let body = try await TiandituHTTP.request("drive",type:"search",payload:[
            "orig":"\(origin.longitude),\(origin.latitude)","dest":"\(destination.longitude),\(destination.latitude)","style":"0"])
        return [try TiandituRouteAdapter.parse(body,from:origin,to:destination)]
    }
}
