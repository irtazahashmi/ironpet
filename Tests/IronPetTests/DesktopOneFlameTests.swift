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
        // The flame animates while it shows; a controller left up burns CPU for every later test in the run.
        addTeardownBlock { @MainActor in controller.shutdown(); controller.avatar.close(); controller.marker.hide() }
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

/// Part AQ (S414, S415): the flame goes back to the pet when its end bubble ends.
@MainActor
final class DesktopEndBubbleFlameTests: XCTestCase {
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
        controller.avatar.show(near: controller.petFrame(), popped: false)
        return controller
    }

    /// An answer he asked for: the one kind of success that shows a bubble (part BB).
    private func done() -> DesktopAgentResult {
        var result = DesktopAgentResult(kind: .done, path: "model", summary: "Read the note.", actions: ["open_app"])
        result.answer = "The note says to buy milk."
        result.check = .passed
        return result
    }

    func testTheCardsXFliesTheFlameBackBesideThePet() {
        let controller = controller()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(done())
        XCTAssertNotNil(controller.model.card, "a done card shows by the flame")
        XCTAssertTrue(controller.flame.isAway, "the flame waits at its last target while the card shows")
        controller.cardClosed()
        XCTAssertEqual(controller.flame.visibleFlames, 1)
        XCTAssertTrue(controller.flame.returning, "closing the card flies the same flame back to the pet")
        guard case .flying(_, let to) = controller.flame.state else { return XCTFail("the flame flies back, \(controller.flame.state)") }
        XCTAssertEqual(to, controller.flame.restPoint, "it flies to the spot beside the pet")
        XCTAssertEqual(controller.flame.visibleFlames, 1, "one flame throughout the flight")
    }

    func testTheHoldPassingFliesTheFlameBackAndALaterCloseDoesNothing() {
        let controller = controller()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(done())
        controller.clearCard(.timedOut)
        XCTAssertTrue(controller.flame.returning, "the bubble timed out and the same flame flies back")
        XCTAssertEqual(controller.flame.visibleFlames, 1)
        let state = controller.flame.state
        controller.cardClosed()
        XCTAssertEqual(controller.flame.state, state, "the bubble ended once; a second end changes nothing")
    }

    func testATaskWithNoBubbleFliesTheFlameBackAtOnce() {
        let controller = controller()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(DesktopAgentResult(kind: .ignored, path: "model", summary: "", actions: []))
        XCTAssertTrue(controller.flame.returning, "nothing to show, so no bubble to wait for")
        XCTAssertEqual(controller.flame.visibleFlames, 1)
    }

    func testANewRequestWhileTheBubbleShowsKeepsTheFlameWhereItIs() {
        let controller = controller()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(done())
        let waited = controller.flame.state
        controller.clearCard(.replaced)
        XCTAssertEqual(controller.flame.state, waited, "a new request starts from where the flame waited")
        XCTAssertFalse(controller.flame.returning)
        controller.clearCard(.timedOut)
        XCTAssertFalse(controller.flame.returning, "no return flight starts later for that bubble")
    }

    func testTheModeOffClearsTheBubbleAndHidesTheFlame() {
        let controller = controller()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(done())
        controller.turnModeOff(.shortcut, alreadyOff: true)
        XCTAssertEqual(controller.flame.state, .hidden)
        XCTAssertEqual(controller.flame.visibleFlames, 0)
    }
}
