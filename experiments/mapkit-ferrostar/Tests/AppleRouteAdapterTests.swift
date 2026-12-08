import XCTest
import FerrostarCore
import FerrostarCoreFFI
import CoreLocation
@testable import MapKitFerrostar

final class AppleRouteAdapterTests: XCTestCase {
    let a = GeographicCoordinate(lat: 30.0000, lng: 120.0000)
    let b = GeographicCoordinate(lat: 30.0010, lng: 120.0000)
    let c = GeographicCoordinate(lat: 30.0010, lng: 120.0010)

    private func fixture() throws -> Route {
        try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40, segments: [
            .init(geometry: [a], distance: 0, instruction: "出发"),
            .init(geometry: [a,b], distance: 111, instruction: "沿道路行驶"),
            .init(geometry: [b,c], distance: 97, instruction: "右转"),
            .init(geometry: [c], distance: 0, instruction: "到达目的地")
        ], destination: .init(coordinate: c, kind: .break))
    }

    func testAdapterPreservesGeometryAndUpcomingInstruction() throws {
        let route = try fixture()
        XCTAssertEqual(route.geometry, [a,b,c])
        XCTAssertEqual(route.steps.count, 2)
        XCTAssertEqual(route.steps[0].geometry, [a,b])
        XCTAssertEqual(route.steps[0].instruction, "沿道路行驶")
        XCTAssertEqual(route.steps[0].visualInstructions.first?.primaryContent.text, "右转")
        XCTAssertEqual(route.steps[0].spokenInstructions.first?.text, "右转")
        XCTAssertNil(route.steps[0].visualInstructions.first?.primaryContent.maneuverModifier)
        XCTAssertEqual(route.steps[1].visualInstructions.first?.primaryContent.maneuverType, .arrive)
        XCTAssertEqual(route.steps.reduce(0) { $0 + $1.duration }, 40, accuracy: 0.001)
        XCTAssertEqual(route.waypoints.first?.coordinate, a)
        XCTAssertEqual(route.waypoints.last?.coordinate, c)
    }

    func testRejectsMissingStepGeometry() {
        XCTAssertThrowsError(try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208,
            duration: 40, segments: [.init(geometry: [], distance: 208, instruction: "右转")],
            destination: .init(coordinate: c, kind: .break)))
    }

    func testRecoversSinglePointStepFromActualRoute() throws {
        let route = try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a], distance: 111, instruction: "沿道路行驶"),
                .init(geometry: [b,c], distance: 97, instruction: "右转"),
                .init(geometry: [c], distance: 0, instruction: "到达目的地")
            ], destination: .init(coordinate: c, kind: .break))
        XCTAssertEqual(route.steps[0].geometry, [a,b])
        XCTAssertEqual(route.steps[1].geometry, [b,c])
        XCTAssertEqual(route.steps[0].visualInstructions.first?.primaryContent.text, "右转")
        XCTAssertEqual(route.geometry, [a,b,c])
    }

    func testRecoversDuplicatePointsInFinalStep() throws {
        let route = try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a,b], distance: 111, instruction: "沿道路行驶"),
                .init(geometry: [b,b], distance: 97, instruction: "右转")
            ], destination: .init(coordinate: c, kind: .break))
        XCTAssertEqual(route.steps[1].geometry, [b,c])
        XCTAssertEqual(route.steps[1].visualInstructions.first?.primaryContent.maneuverType, .arrive)
    }

    func testDoesNotInventPathForInconsistentAnchors() {
        XCTAssertThrowsError(try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a], distance: 500, instruction: "沿道路行驶"),
                .init(geometry: [b,c], distance: 97, instruction: "右转")
            ], destination: .init(coordinate: c, kind: .break))) { error in
                XCTAssertTrue(error.localizedDescription.contains("无法从苹果总路线恢复完整分段"))
            }
    }

    func testRecoversAnchorInsideSimplifiedPolylineEdge() throws {
        let middle = GeographicCoordinate(lat: 30.0005, lng: 120.0000)
        let route = try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a,middle], distance: 55.4, instruction: "出发"),
                .init(geometry: [middle], distance: 55.4, instruction: "继续"),
                .init(geometry: [b,c], distance: 97, instruction: "右转")
            ], destination: .init(coordinate: c, kind: .break))
        XCTAssertEqual(route.geometry, [a,b,c])
        XCTAssertEqual(route.steps.count, 3)
        XCTAssertEqual(route.steps[1].geometry.first!.lat, middle.lat, accuracy: 0.000001)
        XCTAssertEqual(route.steps[1].geometry.last, b)
    }

    func testRecoversFinalShortStepWithArrivalAnchor() throws {
        let route = try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a,b], distance: 111, instruction: "出发"),
                .init(geometry: [c], distance: 97, instruction: "进入目的地道路")
            ], destination: .init(coordinate: c, kind: .break))
        XCTAssertEqual(route.steps[1].geometry, [b,c])
    }

    func testRejectsUnrelatedSinglePointAnchor() {
        let unrelated = GeographicCoordinate(lat: 30.003, lng: 120.003)
        XCTAssertThrowsError(try AppleRouteProvider.convert(geometry: [a,b,c], distance: 208, duration: 40,
            segments: [
                .init(geometry: [a,b], distance: 111, instruction: "出发"),
                .init(geometry: [unrelated], distance: 97, instruction: "未知")
            ], destination: .init(coordinate: c, kind: .break)))
    }

    func testRouteErrorsDifferentiateAppleAndAdapter() {
        let empty = AppleRouteProvider.AdapterError.noRoute.localizedDescription
        let conversion = AppleRouteProvider.AdapterError.conversionFailed(2, "测试").localizedDescription
        let request = AppleRouteProvider.AdapterError.appleRequestFailed("MKErrorDomain (5)").localizedDescription
        XCTAssertTrue(empty.contains("0 条"))
        XCTAssertTrue(conversion.contains("已返回 2 条"))
        XCTAssertTrue(request.contains("MKErrorDomain (5)"))
    }

    @MainActor
    func testAdaptedRouteStartsRealFerrostarCore() throws {
        let route = try fixture()
        let location = SimulatedLocationProvider(coordinate: a.clLocationCoordinate2D)
        let core = FerrostarCore(customRouteProvider: AppleRouteProvider(), locationProvider: location,
            navigationControllerConfig: SwiftNavigationControllerConfig(
                waypointAdvance: .waypointWithinRange(100),
                stepAdvanceCondition: stepAdvanceDistanceEntryAndExit(distanceToEndOfStep: 30,
                    distanceAfterEndOfStep: 5, minimumHorizontalAccuracy: 32),
                arrivalStepAdvanceCondition: stepAdvanceDistanceToEndOfStep(distance: 10,
                    minimumHorizontalAccuracy: 32),
                routeDeviationTracking: .staticThreshold(minimumHorizontalAccuracy: 15, maxAcceptableDeviation: 50),
                snappedLocationCourseFiltering: .snapToRoute),
            spokenInstructionObserver: .initAVSpeechSynthesizer(isMuted: true))
        try core.startNavigation(route: route)
        defer { core.stopNavigation() }
        XCTAssertTrue(core.state?.isNavigating == true)
        XCTAssertEqual(core.route?.geometry, route.geometry)
        XCTAssertNotNil(core.state?.currentProgress)
    }
}
