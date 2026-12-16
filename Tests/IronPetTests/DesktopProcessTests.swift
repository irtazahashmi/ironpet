import XCTest
@testable import IronPet
@testable import IronPetCore

/// Two processes of one bundle id, such as his Chrome and an agent-browser Chrome with its own profile (S104 to S106).
@MainActor
final class DesktopProcessTests: XCTestCase {
    var ax: FakeAX!
    var service: DesktopService!
    var opener: FakeOpener!

    let chrome = "com.google.Chrome"
    let mine = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 100)
    let other = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 200)

    private func ref(_ app: CaptureApp, _ title: String, id: UInt32) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: DesktopRect(x: 0, y: 0, width: 800, height: 600), displayID: 1, isFront: false)
    }

    override func setUp() async throws {
        let window = FakeEl(AXNode(role: "Window", title: "Inbox"), [FakeEl(AXNode(role: "Button", title: "Archive"), actions: ["AXPress"])])
        window.frame = DesktopRect(x: 0, y: 0, width: 800, height: 600)
        ax = FakeAX(window: window)
        ax.app = mine
        ax.otherApps = [(other, [DesktopWindowInfo(title: "Agent run", windowID: 20, focused: true, element: FakeEl(AXNode(role: "Window", title: "Agent run")))])]
        ax.windowRefs = [ref(mine, "Inbox - Work", id: 77), ref(other, "Agent run - Personal", id: 20)]
        opener = FakeOpener()
        opener.processList = [chrome: [100, 200]]
        opener.front = chrome
        opener.frontPid = 100
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.opener = opener
        deps.enabled = { true }
        deps.approve = { _ in true }
        service = DesktopService(deps)
    }

    private func call(_ name: String, _ args: [String: Any]) async -> Result<DesktopOutput, ScreenMCP.Failure> { await service.call(name, args) }

    private func message(_ result: Result<DesktopOutput, ScreenMCP.Failure>) -> String {
        if case .failure(let failure) = result { return failure.message }
        return ""
    }

    // MARK: S104

    func testTheCurrentTabIsLoadedInTheFrontProcessByPid() async {
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current"])
        XCTAssertEqual(message(result), "")
        XCTAssertEqual(opener.navigatedPids, [100], "his Chrome in front, not the other process")
    }

    func testTheOtherProcessInFrontGetsTheAddress() async {
        opener.frontPid = 200
        _ = await call("desktop_open_url", ["url": "https://example.com", "tab": "current"])
        XCTAssertEqual(opener.navigatedPids, [200])
    }

    func testWithTwoProcessesAndNoneInFrontTheResultIsAnErrorAndNothingIsSent() async {
        opener.front = nil
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current", "browser": "Google Chrome"])
        XCTAssertTrue(message(result).contains("2 processes"), message(result))
        XCTAssertTrue(opener.navigatedPids.isEmpty)
    }

    func testAFailedNavigationIsNeverReportedAsOk() async {
        opener.works = false
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current"])
        XCTAssertFalse(message(result).isEmpty, "an error, not ok")
    }

    func testANewTabWithTwoProcessesGoesToTheFrontProcessByPid() async {
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "new"])
        XCTAssertEqual(message(result), "")
        XCTAssertEqual(opener.tabPids, [100], "the front process, not the other one")
        XCTAssertTrue(opener.opened.isEmpty, "not through the bundle id, which could pick either process")
    }

    func testANewTabWithTwoProcessesAndNoneInFrontIsRefused() async {
        opener.front = nil
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "new", "browser": "Google Chrome"])
        XCTAssertTrue(message(result).contains("none is in front"), message(result))
        XCTAssertTrue(opener.opened.isEmpty && opener.tabPids.isEmpty)
    }

    func testOneProcessStillWorksAsBefore() async {
        opener.processList = [chrome: [100]]
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current"])
        XCTAssertEqual(message(result), "")
        XCTAssertEqual(opener.navigatedPids, [100])
    }

    // MARK: S105, tools that take an app by name

    func testAToolThatNamesTheAppUsesTheFrontProcess() async {
        ax.frontmost = true
        ax.otherApps = [(other, ax.otherApps[0].windows)]
        let result = await call("desktop_snapshot", ["app": "Google Chrome"])
        XCTAssertFalse(message(result).contains("several processes"), "the front process is chosen: \(message(result))")
        XCTAssertFalse(message(result).contains("no running app"))
    }

    func testAToolThatNamesTheAppFailsWhenSeveralProcessesRunAndNoneIsInFront() async {
        ax.frontmost = false
        for name in ["desktop_snapshot", "desktop_key"] {
            var args: [String: Any] = ["app": "Google Chrome"]
            if name == "desktop_key" { args["key"] = "cmd+l" }
            let result = await call(name, args)
            XCTAssertTrue(message(result).contains("several processes"), "\(name): \(message(result))")
        }
        XCTAssertTrue(ax.performed.isEmpty, "nothing was sent to any process")
    }

    // MARK: S106

    func testAWindowTitlePicksTheProcessAmongTwoChromeWindows() async {
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current", "window": "agent run"])
        XCTAssertEqual(message(result), "")
        XCTAssertEqual(opener.navigatedPids, [200], "the Personal window, from the other process")
    }

    func testAnAmbiguousTitleAsksAndSendsNothing() async {
        ax.windowRefs = [ref(mine, "Inbox - Work", id: 77), ref(other, "Inbox - Personal", id: 20)]
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current", "window": "inbox"])
        XCTAssertTrue(message(result).contains("Ask the user which one"), message(result))
        XCTAssertTrue(opener.navigatedPids.isEmpty)
    }

    func testATitleWithNoMatchIsAnError() async {
        let result = await call("desktop_open_url", ["url": "https://example.com", "tab": "current", "window": "calendar"])
        XCTAssertTrue(message(result).contains("no browser window"), message(result))
    }

    func testOpenAppWithTwoProcessesUsesTheFrontOneAndNeverLaunchesAnother() async {
        let launcher = FakeLauncher()
        launcher.installed = ["google chrome"]
        let screen = ServiceDesktopScreen(service: service, launcher: launcher)
        ax.frontmost = true
        let inFront = await screen.perform(DesktopToolCall(name: "open_app", args: ["name": "Google Chrome"]), approved: false) { _ in false }
        XCTAssertFalse(inFront.isError, inFront.text)
        XCTAssertTrue(launcher.opened.isEmpty)
        ax.frontmost = false
        let none = await screen.perform(DesktopToolCall(name: "open_app", args: ["name": "Google Chrome"]), approved: false) { _ in false }
        XCTAssertTrue(none.isError)
        XCTAssertTrue(launcher.opened.isEmpty, "nothing was opened")
    }
}
