import XCTest
@testable import IronPetCore

@MainActor
final class DesktopHelperStopTests: XCTestCase {
    private func api(enabled: Bool) -> DesktopAPI {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.enabled = { enabled }
        var config = Config()
        config.desktopControl.enabled = enabled
        return DesktopAPI(service: DesktopService(deps), settings: SettingsAPI(store: ConfigStore(memory: config)))
    }

    private func outcome(_ result: Result<DesktopOutput, DesktopService.Failure>) -> (ok: Bool, text: String) {
        switch result {
        case .success(.value(let value)): return (true, String(describing: value))
        case .success: return (true, "")
        case .failure(let error): return (false, error.message)
        }
    }

    // S19
    func testItStopsTheHelperAndSaysSoWhenSomethingRan() async {
        let api = api(enabled: true)
        var reasons: [String] = []
        api.closeHelper = { reasons.append($0); return true }
        let result = outcome(await api.callTool("desktop_helper_stop", [:]))
        XCTAssertEqual(reasons, ["the main agent"])
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.text, "Stopped the desktop agent and hid the helper.")
    }

    func testItSaysThereWasNothingToStopWhenTheHelperWasIdle() async {
        let api = api(enabled: true)
        var calls = 0
        api.closeHelper = { _ in calls += 1; return false }
        let result = outcome(await api.callTool("desktop_helper_stop", [:]))
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.text, "Nothing to stop: the desktop agent was idle and the helper was hidden.")
    }

    func testItIsAnErrorWithoutTheApp() async {
        let result = outcome(await api(enabled: true).callTool("desktop_helper_stop", [:]))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.text, "The desktop agent is not available right now.")
    }

    func testItWorksWithDesktopControlOff() async {
        let api = api(enabled: false)
        var calls = 0
        api.closeHelper = { _ in calls += 1; return true }
        let result = outcome(await api.callTool("desktop_helper_stop", [:]))
        XCTAssertEqual(calls, 1, "stopping is always safe")
        XCTAssertTrue(result.ok)
    }

    // S20
    func testTheToolIsListedAndNeedsNoApproval() async {
        // Not `throws`: a throwing MainActor test cannot be discovered by XCTest on Linux.
        XCTAssertTrue(DesktopMCP.names.contains("desktop_helper_stop"))
        XCTAssertTrue(MCPEndpoint.tools.contains { $0["name"] as? String == "desktop_helper_stop" })
        XCTAssertTrue(ApprovalRules.isOwnTaskTool(server: "ironpet", tool: "desktop_helper_stop"))
        guard let tool = DesktopMCP.tools.first(where: { $0["name"] as? String == "desktop_helper_stop" }),
              let description = tool["description"] as? String else { return XCTFail("desktop_helper_stop is not listed") }
        XCTAssertTrue(description.contains("Stop ironpet's desktop agent and hide its helper"))
        XCTAssertTrue(description.contains("desktop mode turns off"))
        XCTAssertTrue(description.contains("It changes nothing in other apps"))
    }
}
