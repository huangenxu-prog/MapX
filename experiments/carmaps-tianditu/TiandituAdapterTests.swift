import Foundation
import Testing
@testable import CarMapsKit

struct TiandituAdapterTests {
    let origin = GeoCoordinate(latitude:30,longitude:120)
    let end = GeoCoordinate(latitude:30.002,longitude:120)
    let xml = """
    <result><routes count="2"><item><strguide>向北走100米并右转,</strguide><turnlatlon>120,30</turnlatlon></item><item><strguide>走100米到达目的地。</strguide><turnlatlon>120,30.001</turnlatlon></item></routes><distance>0.222</distance><duration>40</duration><routelatlon>120,30;120,30.001;120,30.001;120,30.002;</routelatlon></result>
    """
    @Test func convertsAnchorsAndManeuvers() throws {
        let route = try TiandituRouteAdapter.parse(Data(xml.utf8),from:origin,to:end)
        #expect(route.geometry.count == 3)
        #expect(route.steps.count == 3)
        #expect(route.steps[1].nativeInstruction == "右转")
        #expect(route.steps[1].maneuver.direction == .right)
        #expect(route.steps[0].geometry.last == route.steps[1].geometry.first)
        #expect(abs(route.steps.reduce(0){$0+$1.distance}-222)<0.01)
        #expect(route.steps.last?.maneuver.kind == .arrive)
        var engine = NavigationEngine(route:route,formatter:.init(language:.english))
        let p = engine.update(location:origin)
        #expect(p.upcomingStep?.nativeInstruction == "右转")
    }
    @Test func rejectsBadAnchor() {
        let bad = xml.replacingOccurrences(of:"<turnlatlon>120,30.001</turnlatlon>",with:"<turnlatlon>120,30.009</turnlatlon>")
        #expect(throws: RoutingError.self) { try TiandituRouteAdapter.parse(Data(bad.utf8),from:origin,to:end) }
    }
    @Test func rejectsCoordinateMismatch() {
        #expect(throws: RoutingError.self) { try TiandituRouteAdapter.parse(Data(xml.utf8),from:.init(latitude:31,longitude:120),to:end) }
    }
}
