import XCTest
import FerrostarCoreFFI
@testable import MapXTianditu
final class AdapterTests: XCTestCase {
    let destination = Waypoint(coordinate: GeographicCoordinate(lat: 30.002, lng: 120), kind: .break)
    let xml = """
    <result><routes count="2"><item><strguide>直行后左转</strguide><turnlatlon>120,30</turnlatlon></item><item><strguide>到达目的地</strguide><turnlatlon>120,30.001</turnlatlon></item></routes><distance>0.222</distance><duration>40</duration><routelatlon>120,30;120,30.001;120,30.001;120,30.002;</routelatlon></result>
    """
    func testRoute() throws {
        let r = try TDTProvider.convert(Data(xml.utf8), destination: destination)
        XCTAssertEqual(r.geometry.count, 3)
        XCTAssertEqual(r.steps.count, 2)
        XCTAssertEqual(r.distance, 222, accuracy: 0.001)
        XCTAssertEqual(r.steps.reduce(0){$0+$1.duration}, 40, accuracy: 0.001)
        XCTAssertEqual(r.steps[0].geometry.last, r.steps[1].geometry.first)
    }
    func testRejectMissingAnchor() {
        let bad = xml.replacingOccurrences(of: "<turnlatlon>120,30.001</turnlatlon>", with: "<turnlatlon>120,30.009</turnlatlon>")
        XCTAssertThrowsError(try TDTProvider.convert(Data(bad.utf8), destination: destination))
    }
    func testRejectBadResponse() { XCTAssertThrowsError(try TDTProvider.convert(Data("<error/>".utf8), destination: destination)) }
}
