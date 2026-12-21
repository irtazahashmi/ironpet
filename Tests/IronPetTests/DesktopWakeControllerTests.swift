import XCTest
@testable import IronPet
@testable import IronPetCore

/// "Hey <companion>" against the real controller: with desktop control off the mode refuses, so the wake reports it.
@MainActor
final class DesktopWakeControllerTests: XCTestCase {
    private final class QuietScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }

    func testAWakeWithDesktopControlOffLeavesTheModeOffAndReportsIt() {
        let config = Config()
        let controller = DesktopAgentController(screen: QuietScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { config })
        addTeardownBlock { @MainActor in controller.shutdown(); controller.avatar.close(); controller.marker.hide() }
        var modeChanges: [Bool] = []
        controller.onModeChange = { modeChanges.append($0) }
        XCTAssertFalse(controller.wake(firstRequest: "open my calendar"))
        XCTAssertFalse(controller.isModeOn)
        XCTAssertTrue(modeChanges.isEmpty)
    }
}
