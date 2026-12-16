import XCTest
@testable import IronPet
@testable import IronPetCore

/// S39 and S68: `desktop_do` is refused while the desktop agent waits for an answer from the chat, and on a locked Mac it says so at once.
@MainActor
final class DesktopLoopGuardTests: XCTestCase {
    private func api(enabled: Bool = true) -> DesktopAPI {
        var config = Config()
        config.desktopControl.enabled = enabled
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.enabled = { enabled }
        return DesktopAPI(service: DesktopService(deps), settings: SettingsAPI(store: ConfigStore(memory: config)))
    }

    func testDesktopDoIsRefusedWhileTheDesktopAgentWaitsForTheChat() async {
        let api = api()
        var started = 0
        api.runTask = { _ in started += 1; return DesktopAgentResult(kind: .done, path: "x", summary: "ok") }
        api.isAskingMain = { true }
        let result = await api.callTool("desktop_do", ["task": "open Calendar"])
        guard case .failure(let failure) = result else { return XCTFail("desktop_do must be refused") }
        XCTAssertTrue(failure.message.contains("waiting for an answer from this chat"), failure.message)
        XCTAssertEqual(started, 0, "no desktop task started from the chat turn that the agent waits on")

        api.isAskingMain = { false }
        let free = await api.callTool("desktop_do", ["task": "open Calendar"])
        if case .failure(let failure) = free { XCTFail("no wait, so it runs: \(failure.message)") }
        XCTAssertEqual(started, 1)
    }

    func testALockedMacGetsAPlainAnswerBeforeAnythingRuns() async {
        let api = api()
        var started = 0
        api.runTask = { _ in started += 1; return nil }
        api.isLocked = { true }
        let result = await api.callTool("desktop_do", ["task": "open Calendar"])
        guard case .failure(let failure) = result else { return XCTFail("must fail") }
        XCTAssertEqual(failure.message, "The Mac is locked, so I cannot see or use the screen.")
        XCTAssertEqual(started, 0)
    }
}
