import XCTest
@testable import IronPet
@testable import IronPetCore

/// One flame shows while the helper acts (S339, S343): the avatar panel by the pet is the flame, and the marker draws none.
@MainActor
final class DesktopOneFlameTests: XCTestCase {
    private final class QuietScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }

    private func controller() -> DesktopAgentController {
        var config = Config()
        config.desktopControl.enabled = true
        let controller = DesktopAgentController(screen: QuietScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { config })
        controller.petFrame = { CGRect(x: 300, y: 300, width: 120, height: 120) }
        return controller
    }

    /// The flame-sized layers the marker's canvas shows, found from the outside: the flame layer is 24 x 28 (or 24 x 24 for the other shapes).
    private func markerFlames(_ controller: DesktopAgentController) -> Int {
        (controller.marker.canvas.layer?.sublayers ?? []).filter { $0.opacity > 0 && $0.bounds.width == 24 && ($0.bounds.height == 28 || $0.bounds.height == 24) }.count
    }

    private func visibleFlames(_ controller: DesktopAgentController) -> Int {
        (controller.avatar.isVisible ? 1 : 0) + markerFlames(controller)
    }

    func testOneFlameShowsWhileTheHelperActs() {
        let controller = controller()
        controller.avatar.show(near: controller.petFrame(), popped: false)
        XCTAssertEqual(visibleFlames(controller), 1, "at rest by the pet")
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        XCTAssertEqual(visibleFlames(controller), 1, "during an action there is still one flame")
        XCTAssertEqual(markerFlames(controller), 0, "the marker draws no flame")
        controller.agent.showMarker(DesktopPoint(x: 900, y: 300))
        XCTAssertEqual(visibleFlames(controller), 1, "a second action moves the same flame")
    }

    private func flameCenter(_ controller: DesktopAgentController) -> CGPoint? { controller.avatar.flameCenter }

    func testTheFlameMovesToTheActionAndStaysThere() {
        let controller = controller()
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        let first = flameCenter(controller)
        XCTAssertNotNil(first, "the avatar panel moved to the action")
        XCTAssertEqual(controller.flame.visibleFlames, 1)
        XCTAssertTrue(controller.flame.isAway)
        controller.agent.showMarker(DesktopPoint(x: 300, y: 200))
        XCTAssertNotEqual(flameCenter(controller), first, "the next action moves the same flame")
        XCTAssertEqual(visibleFlames(controller), 1)
    }

    func testTheCardAndChipStandBesideTheFlameWhereItStayed() {
        let controller = controller()
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        guard let center = flameCenter(controller) else { return XCTFail("no flame point") }
        let spot = controller.avatar.spot(near: controller.petFrame())
        XCTAssertEqual(spot.centerX, center.x, accuracy: 0.5, "the spot cards use is the flame's")
        XCTAssertEqual(spot.centerY, center.y, accuracy: 0.5)
    }

    func testADragMovesAFlameThatRestsButNotOneThatStayed() {
        let resting = controller()
        resting.avatar.show(near: resting.petFrame(), popped: false)
        let before = resting.avatar.restSpot(near: resting.petFrame())
        resting.followPet(CGRect(x: 600, y: 400, width: 120, height: 120))
        XCTAssertNil(flameCenter(resting), "a resting flame follows the pet")
        XCTAssertNotEqual(resting.avatar.restSpot(near: CGRect(x: 600, y: 400, width: 120, height: 120)).centerX, before.centerX)

        let away = controller()
        away.avatar.show(near: away.petFrame(), popped: false)
        away.agent.showMarker(DesktopPoint(x: 700, y: 500))
        let stayed = flameCenter(away)
        away.followPet(CGRect(x: 600, y: 400, width: 120, height: 120))
        XCTAssertEqual(flameCenter(away), stayed, "the flame stays where it is while the pet moves")
        XCTAssertTrue(away.flame.isAway)
    }

    func testTheModeOffHidesTheFlameWhereverItIs() {
        let controller = controller()
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.turnModeOff(.shortcut, alreadyOff: true)
        XCTAssertEqual(controller.flame.state, .hidden)
        XCTAssertEqual(controller.flame.visibleFlames, 0)
        XCTAssertEqual(markerFlames(controller), 0)
    }
}
