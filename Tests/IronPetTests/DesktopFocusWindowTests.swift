import XCTest
@testable import IronPet
@testable import IronPetCore

/// A system-wide key sequence the tests can read, which can also change the front app the way the system would.
final class FakePoster: DesktopKeyPoster {
    var sent: [[DesktopKeyEvent]] = []
    var works = true
    var onPost: (() -> Void)?
    func post(_ events: [DesktopKeyEvent]) -> Bool {
        guard works else { return false }
        sent.append(events)
        onPost?()
        return true
    }
    var typedText: [String] = []
    func type(_ text: String) -> Bool { typedText.append(text); return works }
}

/// A scripted output volume: each read returns the next value, and the last one repeats.
final class FakeVolumeReader: DesktopVolumeReader {
    var reads: [DesktopOutputVolume?]
    private(set) var readCount = 0
    init(_ reads: [DesktopOutputVolume?]) { self.reads = reads }
    func outputVolume() -> DesktopOutputVolume? {
        defer { readCount += 1 }
        return reads[min(readCount, reads.count - 1)]
    }
}

/// Bringing one window to the front (S125, S126), Cmd+Tab and Cmd+backtick (S127) and the open_app choice of a process (S138), on a
/// synthetic Mac that has one browser process with two windows and a second process of the same bundle id.
@MainActor
final class DesktopFocusWindowTests: XCTestCase {
    var ax: FakeAX!
    var service: DesktopService!
    var screen: ServiceDesktopScreen!
    var launcher: FakeLauncher!
    var privacy: CapturePrivacy!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []

    let chromeA = CaptureApp(bundleId: "com.example.browser", name: "Browser", pid: 100)
    let chromeB = CaptureApp(bundleId: "com.example.browser", name: "Browser", pid: 200)
    let vault = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 99)
    let work = "YouTube - Browser - Aleksandar (xa.epicgames.com)"
    let grafana = "Epic Grafana [k8s] - Browser - Aleksandar"
    var front: FakeEl!
    var back: FakeEl!
    var agentWindow: FakeEl!

    private func ref(_ app: CaptureApp, _ title: String, id: UInt32, front: Bool) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: DesktopRect(x: 0, y: 0, width: 800, height: 600), displayID: 1, isFront: front)
    }

    /// The system's response to raising a window of process `pid`: it becomes the app's focused and top window.
    private func raise(_ window: FakeEl, id: UInt32, pid: Int32) {
        for index in ax.otherApps.indices where ax.otherApps[index].app.pid == pid {
            for w in ax.otherApps[index].windows.indices { ax.otherApps[index].windows[w].focused = ax.otherApps[index].windows[w].windowID == id }
        }
        ax.windowRefs = ax.windowRefs.map { var r = $0; r.isFront = r.windowID == id; return r }
    }

    override func setUp() async throws {
        front = FakeEl(AXNode(role: "Window", title: work), [FakeEl(AXNode(role: "Button", title: "Play"), actions: ["AXPress"])])
        back = FakeEl(AXNode(role: "Window", title: grafana), [FakeEl(AXNode(role: "Button", title: "Refresh"), actions: ["AXPress"])])
        agentWindow = FakeEl(AXNode(role: "Window", title: "Agent run"))
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft")))
        ax.otherApps = [(chromeA, [DesktopWindowInfo(title: work, windowID: 11, focused: true, element: front),
                                   DesktopWindowInfo(title: grafana, windowID: 12, focused: false, element: back)]),
                        (chromeB, [DesktopWindowInfo(title: "Agent run", windowID: 20, focused: true, element: agentWindow)]),
                        (vault, [DesktopWindowInfo(title: "Vault", windowID: 30, focused: true, element: FakeEl(AXNode(role: "Window", title: "Vault")))])]
        ax.windowRefs = [ref(chromeA, work, id: 11, front: true), ref(chromeA, grafana, id: 12, front: false), ref(chromeB, "Agent run", id: 20, front: false),
                         ref(vault, "Vault", id: 30, front: false)]
        ax.frontPid = 100
        ax.onFocus = { [unowned self] element in
            if element === back { raise(back, id: 12, pid: 100) }
            if element === front { raise(front, id: 11, pid: 100) }
            if element === agentWindow { raise(agentWindow, id: 20, pid: 200) }
        }
        launcher = FakeLauncher()
        records = []
        questions = []
        privacy = CapturePrivacy()
        service = makeService()
        screen = ServiceDesktopScreen(service: service, launcher: launcher)
    }

    private func makeService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in XCTFail("the screen's approver replaces this one"); return false }
        deps.record = { [unowned self] in records.append($0) }
        deps.settle = { _ in }
        return DesktopService(deps)
    }

    private func run(_ name: String, _ args: [String: Any] = [:]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            return false
        }
    }

    private func handle(_ title: String) async throws -> String {
        let list = await run("list_windows")
        let line = try XCTUnwrap(list.text.split(separator: "\n").first { $0.contains(title) }, list.text)
        return String(line.prefix { $0 != " " }.dropFirst().dropLast())
    }

    // MARK: S125

    func testTheOtherWindowOfOneProcessIsRaisedAndCheckedBeforeOk() async throws {
        let w = try await handle("Grafana")
        let result = await run("focus_window", ["window": w])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.focused.filter { $0 == grafana }.count, 2, "the exact window is raised before and after the app is activated")
        XCTAssertEqual(ax.activatedPids, [100])
        XCTAssertTrue(result.text.contains("Grafana"), result.text)
        XCTAssertTrue(records.contains { $0.action == "focus_window" && $0.outcome == .done })
    }

    func testAWindowOfTheOtherProcessActivatesThatProcessByPid() async throws {
        let w = try await handle("Agent run")
        let result = await run("focus_window", ["window": w])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.activatedPids, [200], "the process of the window, not the other one with the same bundle id")
        XCTAssertEqual(ax.frontPid, 200)
    }

    func testAMinimisedWindowIsRestoredFirst() async throws {
        back.settable = ["AXMinimized"]
        back.bools["AXMinimized"] = true
        let w = try await handle("Grafana")
        let result = await run("focus_window", ["window": w])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.boolSets.map { "\($0.0)=\($0.1)" }, ["AXMinimized=false"])
        XCTAssertTrue(result.text.contains("restored"), result.text)
    }

    func testAWindowThatDoesNotComeToTheFrontIsAnErrorNotOk() async throws {
        ax.onFocus = nil // the window ignores the raise, as one on another Space does
        let w = try await handle("Grafana")
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("did not come to the front") && result.text.contains("another Space"), result.text)
        XCTAssertTrue(records.contains { $0.action == "focus_window" && $0.outcome == .failed && $0.note.contains("did not come to the front") })
    }

    func testTheAppInFrontButAnotherWindowKeyIsStillNotOk() async throws {
        // The app is in front, but its key window is not the one asked for.
        ax.onFocus = { [unowned self] element in if element === back { ax.frontPid = 100 } }
        let w = try await handle("Grafana")
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError, result.text)
    }

    func testAnExcludedAppIsRefusedAndNothingIsRaised() async throws {
        let w = try await handle("Grafana")
        privacy.setExcluded(["com.example.browser"])
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(ax.focused.isEmpty && ax.activatedPids.isEmpty)
        XCTAssertTrue(records.contains { $0.action == "focus_window" && $0.outcome == .refused })
    }

    func testAPrivateBrowserWindowIsRefused() async throws {
        let incognito = CaptureApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 300)
        let element = FakeEl(AXNode(role: "Window", title: "New Incognito Tab - Chrome"))
        ax.otherApps.append((incognito, [DesktopWindowInfo(title: "New Incognito Tab - Chrome", windowID: 40, focused: true, element: element)]))
        // A stale handle: the window was listed before it became private.
        ax.windowRefs.append(ref(incognito, "Tab", id: 40, front: false))
        let w = try await handle("Tab")
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("private browser window"), result.text)
        XCTAssertTrue(ax.focused.isEmpty)
    }

    func testAWindowOnADeniedAddressIsRefused() async throws {
        let page = AXNode(role: "WebArea", url: "https://my.1password.com/vaults")
        let withPage = FakeEl(AXNode(role: "Window", title: grafana), [FakeEl(page)])
        ax.otherApps[0].windows[1] = DesktopWindowInfo(title: grafana, windowID: 12, focused: false, element: withPage)
        let w = try await handle("Grafana")
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(ax.focused.isEmpty)
    }

    func testAPasswordManagerWindowIsNeverListedSoItCannotBeFocused() async {
        let list = await run("list_windows")
        XCTAssertFalse(list.text.contains("Vault"))
        let result = await run("focus_window", ["window": "w9"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(ax.focused.isEmpty)
    }

    func testAGoneWindowSaysSo() async throws {
        let w = try await handle("Grafana")
        ax.otherApps[0].windows.remove(at: 1)
        let result = await run("focus_window", ["window": w])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("gone") && result.text.contains("Space"), result.text)
    }

    // MARK: S126

    func testOtherOfPicksTheWindowNotInFrontWithNoQuestion() async {
        let result = await run("focus_window", ["other_of": "Browser"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.focused.filter { $0 == grafana }.count, 2)
        XCTAssertTrue(questions.isEmpty)
    }

    func testOtherOfWithThreeWindowsAsksWhichOne() async {
        ax.windowRefs.append(ref(chromeA, "Docs - Browser", id: 13, front: false))
        let result = await run("focus_window", ["other_of": "Browser"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("3 windows") && result.text.contains("Ask the user"), result.text)
        XCTAssertTrue(ax.focused.isEmpty)
    }

    func testTheWindowListShowsTheWholeTitleWithTheProfile() async {
        let list = await run("list_windows")
        XCTAssertTrue(list.text.contains("\"\(work)\""), list.text)
        XCTAssertTrue(list.text.contains("\"\(grafana)\""), list.text)
    }

    // MARK: S127

    private func keyStroke(_ combo: String) -> [String: Any] { ["combo": combo] }

    func testCmdTabIsSentSystemWideAsFourMarkedEventsNotToTheApp() async throws {
        let poster = FakePoster()
        ax.keyPoster = poster
        let result = await run("key", keyStroke("cmd+tab"))
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(poster.sent.count, 1)
        XCTAssertEqual(poster.sent[0].map(\.keyCode), [55, 48, 48, 55])
        XCTAssertEqual(poster.sent[0].map(\.down), [true, true, false, false])
        XCTAssertTrue(poster.sent[0].allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker })
        XCTAssertTrue(ax.posted.isEmpty, "not posted to one process")
        XCTAssertTrue(result.text.contains("whole system"), result.text)
    }

    func testCmdBacktickIsSystemWideToo() async {
        let poster = FakePoster()
        ax.keyPoster = poster
        _ = await run("key", keyStroke("cmd+`"))
        XCTAssertEqual(poster.sent.first?.map(\.keyCode), [55, 50, 50, 55])
    }

    func testEveryComboGoesToTheSystemAsOneSequenceAfterTheAppIsInFront() async {
        let poster = FakePoster()
        ax.keyPoster = poster
        for combo in ["cmd+t", "ctrl+tab", "cmd+shift+tab", "tab", "cmd+l"] { _ = await run("key", keyStroke(combo)) }
        XCTAssertEqual(poster.sent.count, 5)
        XCTAssertTrue(ax.posted.isEmpty, "no key went to one process")
    }

    func testWithoutAPosterTheSwitchIsAnErrorNeverASilentPress() async {
        ax.keyPoster = nil
        let result = await run("key", keyStroke("cmd+tab"))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("focus_window"), result.text)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testAFailedPostIsAnErrorToo() async {
        let poster = FakePoster()
        poster.works = false
        ax.keyPoster = poster
        let result = await run("key", keyStroke("cmd+tab"))
        XCTAssertTrue(result.isError)
    }

    func testTheNextActionReadsTheFrontAppFirstAndWorksOnTheNewOne() async {
        let poster = FakePoster()
        ax.keyPoster = poster
        let next = FakeEl(AXNode(role: "Window", title: "Todo"), [FakeEl(AXNode(role: "Button", title: "Add"), actions: ["AXPress"])])
        let notes = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 7)
        ax.otherApps.append((notes, [DesktopWindowInfo(title: "Todo", windowID: 50, focused: true, element: next)]))
        poster.onPost = { [unowned self] in ax.app = notes } // the switcher committed
        _ = await run("key", keyStroke("cmd+tab"))
        let before = ax.frontReads
        let tree = await screen.readTree()
        XCTAssertGreaterThan(ax.frontReads, before, "the front app is read first")
        XCTAssertTrue(tree.text.contains("Todo"), tree.text)
    }

    func testAnExcludedNewFrontAppIsRefusedForTheNextAction() async {
        let poster = FakePoster()
        ax.keyPoster = poster
        let notes = CaptureApp(bundleId: "com.example.secret", name: "Secret", pid: 8)
        ax.otherApps.append((notes, [DesktopWindowInfo(title: "Private notes", windowID: 51, focused: true, element: FakeEl(AXNode(role: "Window", title: "Private notes")))]))
        privacy.setExcluded(["com.example.secret"])
        poster.onPost = { [unowned self] in ax.app = notes }
        _ = await run("key", keyStroke("cmd+tab"))
        let tree = await screen.readTree()
        XCTAssertNotNil(tree.failure)
        XCTAssertTrue(tree.text.contains("Secret"), tree.text)
        let press = await run("key", keyStroke("cmd+l"))
        XCTAssertTrue(press.isError, "an action does not run while the excluded app is in front")
        XCTAssertTrue(ax.posted.isEmpty)
        XCTAssertTrue(records.contains { $0.action == "front app after switch" && $0.outcome == .refused })
        // Once another app is in front, actions work again.
        ax.app = chromeA
        let later = await run("key", keyStroke("cmd+l"))
        XCTAssertFalse(later.isError, later.text)
    }

    // MARK: S138

    func testOpenAppWithTwoProcessesAndNoneInFrontBringsForwardTheOneUsedLast() async {
        ax.frontmost = false
        ax.frontPid = nil
        let now = Date()
        ax.infos = [DesktopProcessInfo(pid: 100, lastActivated: now.addingTimeInterval(-30)), DesktopProcessInfo(pid: 200, regular: false, lastActivated: now)]
        let result = await run("open_app", ["name": "Browser"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(launcher.broughtForward, [100], "the automation's headless process never wins, though it was used last")
        XCTAssertTrue(launcher.opened.isEmpty, "no second launch")
    }

    func testOpenAppAskedOfTwoIndistinguishableProcessesStillRefuses() async {
        ax.frontmost = false
        ax.frontPid = nil
        let result = await run("open_app", ["name": "Browser"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(launcher.broughtForward.isEmpty)
    }
}
