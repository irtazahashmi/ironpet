import XCTest
@testable import IronPet
@testable import IronPetCore

/// Part AR on the Mac side (S425, S428, S429, S430, S431): the real controller and avatar panel with a saved resting spot.
@MainActor
final class DesktopFlameHomeAppTests: XCTestCase {
    private final class QuietScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }

    private final class Box { var config = Config(); var saved: [DesktopFlameHome?] = [] }

    private func controller(_ box: Box) -> DesktopAgentController {
        box.config.desktopControl.enabled = true
        let controller = DesktopAgentController(screen: QuietScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { box.config },
                                                saveFlameHome: { home in box.saved.append(home); box.config.desktopControl.flameHome = home })
        controller.petFrame = { CGRect(x: 300, y: 300, width: 120, height: 120) }
        // The flame animates while it shows; a controller left up burns CPU for every later test in the run.
        addTeardownBlock { @MainActor in controller.shutdown(); controller.avatar.close(); controller.marker.hide() }
        return controller
    }

    func testWithASavedSpotTheFlameRestsThereAndDoesNotFollowThePet() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let box = Box()
        // A display that is not there falls back to the main display at the same fractions (S431).
        box.config.desktopControl.flameHome = DesktopFlameHome(displayID: "GONE", x: 0.7, y: 0.6)
        let controller = controller(box)
        controller.syncHome()
        let home = try XCTUnwrap(controller.flame.home)
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.refresh()
        XCTAssertEqual(controller.flame.state, .rest(home))
        let spot = controller.avatar.spot(near: controller.petFrame())
        XCTAssertEqual(spot.centerX, home.x, accuracy: 0.5)
        XCTAssertEqual(spot.centerY, home.y, accuracy: 0.5)
        controller.followPet(CGRect(x: 100, y: 100, width: 120, height: 120))
        XCTAssertEqual(controller.flame.state, .rest(home), "dragging the pet does not move the flame")
    }

    func testAFlameDroppedAtRestSavesTheSpotAndRestsThere() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let box = Box()
        let controller = controller(box)
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.refresh()
        XCTAssertTrue(controller.avatar.dragAllowed(), "at rest with no task")
        let main = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        controller.avatar.onDrop(CGPoint(x: main.midX, y: main.midY))
        XCTAssertEqual(box.saved.count, 1)
        let saved = try XCTUnwrap(box.saved.first ?? nil)
        XCTAssertEqual(saved.x, 0.5, accuracy: 0.01)
        XCTAssertEqual(controller.flame.state, .rest(try XCTUnwrap(controller.flame.home)))
        XCTAssertEqual(controller.avatar.spot(near: controller.petFrame()).centerX, main.midX, accuracy: 1)
    }

    func testADropWhileTheEndBubbleShowsKeepsTheFlameAtTheNewSpot() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let box = Box()
        let controller = controller(box)
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.refresh()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        controller.finished(DesktopAgentResult(kind: .done, path: "model", summary: "Opened the note.", actions: ["open_app"]))
        XCTAssertTrue(controller.flame.canDrag(taskRunning: false), "the flame stayed where it ended")
        let main = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        controller.avatar.onDrop(CGPoint(x: main.maxX - 100, y: main.minY + 200))
        guard case .rest = controller.flame.state else { return XCTFail("the flame rests at the new spot, got \(controller.flame.state)") }
        XCTAssertNotNil(controller.flame.home)
    }

    func testTheFlameCannotBeDraggedWhileATaskRuns() {
        let box = Box()
        let controller = controller(box)
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.refresh()
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        XCTAssertFalse(controller.avatar.dragAllowed(), "flying to a target")
    }

    func testResettingTheSpotSendsTheFlameBesideThePet() throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let box = Box()
        box.config.desktopControl.flameHome = DesktopFlameHome(displayID: "GONE", x: 0.7, y: 0.6)
        let controller = controller(box)
        controller.syncHome()
        controller.avatar.show(near: controller.petFrame(), popped: false)
        controller.refresh()
        box.config.desktopControl.flameHome = nil
        controller.syncHome()
        XCTAssertNil(controller.flame.home)
        XCTAssertNil(controller.avatar.homeCenter)
        let beside = controller.avatar.restSpot(near: controller.petFrame())
        switch controller.flame.state {
        case .flying(_, let to): XCTAssertEqual(to.x, beside.centerX, accuracy: 0.5)
        case .rest(let at): XCTAssertEqual(at.x, beside.centerX, accuracy: 0.5)
        default: XCTFail("the flame goes back beside the pet, got \(controller.flame.state)")
        }
    }
}
