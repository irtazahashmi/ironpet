import XCTest
@testable import IronPet
@testable import IronPetCore

/// A model that plays one list of calls per turn and keeps the messages it was sent.
final class ScriptedProvider: DesktopModelProvider, @unchecked Sendable {
    let name = "Scripted"
    var script: [[DesktopToolCall]]
    private(set) var firstMessage = ""

    init(_ script: [[DesktopToolCall]]) { self.script = script }

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        if case .user(let text)? = history.first { firstMessage = text + "\n" + screen.text }
        let index = history.filter { if case .assistant = $0 { return true } else { return false } }.count
        var calls = index < script.count ? script[index] : []
        for number in calls.indices {
            calls[number].id = "t\(index)-\(number)"
            _ = await run(calls[number])
        }
        return DesktopTurn(text: calls.isEmpty ? "Done." : "", calls: calls, stopReason: "end_turn", headers: 0, firstCall: nil, total: 0)
    }
}

/// Right after a launch: an ironpet window is in front and nothing is remembered (S99, S100).
@MainActor
final class DesktopNoFrontTests: XCTestCase {
    var ax: FakeAX!
    var service: DesktopService!
    var screen: ServiceDesktopScreen!
    var opener: FakeOpener!
    var privacy: CapturePrivacy!

    let calendar = CaptureApp(bundleId: "com.example.calendar", name: "Calendar", pid: 88)
    let vault = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 99)
    let dock = CaptureApp(bundleId: CaptureFloor.dock, name: "Dock", pid: 5)
    let locked = CaptureApp(bundleId: CaptureFloor.loginWindow, name: "loginwindow", pid: 6)
    let own = CaptureApp(bundleId: "com.ironpet.app", name: "IronPet", pid: ProcessInfo.processInfo.processIdentifier)

    private func ref(_ app: CaptureApp, id: UInt32, size: Double = 800) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: "w", windowID: id, frame: DesktopRect(x: 0, y: 0, width: size, height: size), displayID: 1, isFront: false)
    }

    override func setUp() async throws {
        let main = FakeEl(AXNode(role: "Window", title: "Week"), [FakeEl(AXNode(role: "Button", title: "Today"), actions: ["AXPress"])])
        main.frame = DesktopRect(x: 0, y: 0, width: 800, height: 600)
        ax = FakeAX(window: main)
        ax.app = calendar
        ax.frontmost = false
        ax.ownFront = true
        opener = FakeOpener()
        privacy = CapturePrivacy()
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.opener = opener
        deps.enabled = { true }
        deps.approve = { _ in false }
        service = DesktopService(deps)
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
    }

    func testTheTopmostNormalWindowThatIsNotIronpetsIsTheTarget() {
        let windows = [ref(own, id: 1), ref(dock, id: 2), ref(locked, id: 3), ref(vault, id: 4, size: 20), ref(calendar, id: 5)]
        let found = DesktopTargetApp.topmost(of: windows, ownPid: own.pid) { _ in true }
        XCTAssertEqual(found?.bundleId, calendar.bundleId, "ironpet, the Dock, the login window and a small overlay are skipped")
        XCTAssertNil(DesktopTargetApp.topmost(of: [ref(own, id: 1), ref(dock, id: 2)], ownPid: own.pid) { _ in true })
        XCTAssertEqual(DesktopTargetApp.topmost(of: [ref(vault, id: 4), ref(calendar, id: 5)], ownPid: own.pid) { $0.pid != 99 }?.pid, 88,
                       "an app the privacy rules refuse is skipped")
    }

    func testTheFirstRequestAfterALaunchWorksOnTheWindowBehindIronpet() async {
        ax.windowRefs = [ref(own, id: 1), ref(dock, id: 2), ref(calendar, id: 5)]
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure, tree.text)
        XCTAssertTrue(tree.text.contains("Calendar"), tree.text)
        XCTAssertTrue(tree.text.contains("Today"), tree.text)
    }

    func testTheRememberedAppQuitSoTheNextWindowIsUsed() async {
        ax.windowRefs = [ref(own, id: 1), ref(calendar, id: 5)]
        let first = await screen.readTree()
        XCTAssertNil(first.failure)
        // Nothing is remembered any more: the same fallback finds the window again.
        let second = await screen.readTree()
        XCTAssertNil(second.failure)
    }

    func testAnExcludedAppBehindIronpetIsNotChosen() async {
        ax.otherApps = [(vault, [])]
        ax.windowRefs = [ref(own, id: 1), ref(vault, id: 4)]
        let tree = await screen.readTree()
        XCTAssertNotNil(tree.failure)
        XCTAssertTrue(tree.noApp, "no usable window, so the request runs without one")
    }

    // MARK: Nothing in front at all (S100)

    private func agentWithModel(_ script: [[DesktopToolCall]]) -> (DesktopAgent, ScriptedProvider) {
        let provider = ScriptedProvider(script)
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { provider }
        return (agent, provider)
    }

    func testWithNoWindowAtAllOpenURLStillWorksAndTheModelIsToldNoAppIsInFront() async {
        ax.windowRefs = []
        let (agent, provider) = agentWithModel([[DesktopToolCall(name: "open_url", args: ["url": "apple.com"])], [DesktopToolCall(name: "done", args: ["summary": "Opened."])]])
        let result = await agent.run(transcript: "open the apple website and tell me", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done, result.summary)
        XCTAssertEqual(opener.opened.last?.0.absoluteString, "https://apple.com")
        XCTAssertTrue(provider.firstMessage.contains("No app is in front"), provider.firstMessage)
    }

    func testAnActionOnAWindowReturnsTheErrorWithNoTarget() async {
        ax.windowRefs = []
        let result = await screen.perform(DesktopToolCall(name: "key", args: ["combo": "cmd+t"]), approved: false) { _ in false }
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains(DesktopTargetApp.nothingToControl), result.text)
    }

    func testAccessibilityOffStillBlocksTheRequest() async {
        ax.trusted = false
        let (agent, _) = agentWithModel([[DesktopToolCall(name: "done", args: [:])]])
        let result = await agent.run(transcript: "open the apple website and tell me", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
    }
}
