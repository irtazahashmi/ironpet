import XCTest
@testable import IronPet
@testable import IronPetCore

/// Turning desktop mode off hides the flame and its label at once (S284 to S286). The controller runs with its real marker and avatar
/// panels. It has no stub seam for the microphone, so these tests start from a label already on screen and run the off.
@MainActor
final class DesktopModeOffVisibilityTests: XCTestCase {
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
        config.desktopControl.showStatusLabel = true
        let screen = QuietScreen()
        let controller = DesktopAgentController(screen: screen, keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { config })
        addTeardownBlock { @MainActor in controller.shutdown(); controller.avatar.close(); controller.marker.hide() }
        controller.petFrame = { CGRect(x: 300, y: 300, width: 120, height: 120) }
        return controller
    }

    private func labelShows(_ controller: DesktopAgentController) -> Bool { controller.marker.canvas.labelElement != nil }

    func testTheLabelIsGoneTheMomentTheModeTurnsOffByEveryReason() async {
        for reason in [DesktopModeOffReason.shortcut, .escTwice, .settings, .closeButton, .mainAgent, .meeting] {
            let controller = controller()
            controller.marker.setFlame(at: CGPoint(x: 400, y: 400))
            controller.marker.setStatus("Listening")
            XCTAssertTrue(labelShows(controller), "\(reason.tag): set up")
            controller.turnModeOff(reason, alreadyOff: true)
            XCTAssertFalse(labelShows(controller), "\(reason.tag): no label right after the off")
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertFalse(labelShows(controller), "\(reason.tag): nothing brings the label back")
                XCTAssertFalse(controller.avatar.isVisible, "\(reason.tag): nothing shows the flame again")
            }
            XCTAssertNotEqual(controller.marker.panel?.isVisible, true, "\(reason.tag): the overlay is ordered out")
        }
    }

    func testAnActionLabelOfARunningTaskGoesWithTheMode() async {
        let controller = controller()
        controller.marker.setFlame(at: CGPoint(x: 400, y: 400))
        controller.marker.setStatus("Clicking \u{201C}Send\u{201D}")
        controller.turnModeOff(.shortcut, alreadyOff: true)
        XCTAssertFalse(labelShows(controller))
    }
}
