import XCTest
@testable import IronPetCore

@MainActor
private final class FakeAppSystem: DesktopAppSystem {
    var list: [DesktopAppCandidate] = []
    var states: [Int32: DesktopRunningState] = [:]
    var calls: [String] = []
    var launchPid: Int32? = 900
    /// Whether the process is in front after the steps ran.
    var comesToFront = true

    func candidates() -> [DesktopAppCandidate] { list }
    func state(of pid: Int32) -> DesktopRunningState { states[pid] ?? DesktopRunningState(windows: 1, minimised: 0) }
    func unhide(_ pid: Int32) { calls.append("unhide \(pid)") }
    func restoreMinimised(_ pid: Int32) { calls.append("restore \(pid)") }
    func activate(_ pid: Int32) { calls.append("activate \(pid)") }
    func reopen(_ pid: Int32) { calls.append("reopen \(pid)") }
    func launch(_ path: String) async -> Int32? { calls.append("launch \(path)"); return launchPid }
    func waitForFront(_ pid: Int32) async -> Bool { comesToFront }
    func settle() async {}
}

/// "Open X" finds the right copy of an app (S134 to S139), with the four candidates that made "open Discord" ambiguous.
@MainActor
final class DesktopAppChoiceTests: XCTestCase {
    private let running = "/Users/me/Library/Application Support/discord/app-0.0.426/Discord.app"
    private let installed = "/Applications/Discord.app"
    private var system: FakeAppSystem!
    private var opener: DesktopAppOpener!

    private func discord(runningCopy: Bool = true) -> [DesktopAppCandidate] {
        [DesktopAppCandidate(name: "Discord", bundleId: "com.hnc.Discord", path: installed),
         DesktopAppCandidate(name: "Discord", bundleId: "com.hnc.Discord", path: running, processes: runningCopy ? [DesktopProcessInfo(pid: 500, frontmost: false)] : []),
         DesktopAppCandidate(name: "Discord Helper", bundleId: "com.hnc.Discord.helper", path: installed + "/Contents/Frameworks/Discord Helper.app", menuBar: true,
                             processes: runningCopy ? [DesktopProcessInfo(pid: 501, regular: false)] : []),
         DesktopAppCandidate(name: "Discord Helper (Renderer)", bundleId: "com.hnc.Discord.helper.renderer",
                             path: installed + "/Contents/Frameworks/Discord Helper (Renderer).app", menuBar: true,
                             processes: runningCopy ? [DesktopProcessInfo(pid: 502, regular: false)] : [])]
    }

    override func setUp() async throws {
        system = FakeAppSystem()
        opener = DesktopAppOpener(system: system)
    }

    // MARK: S134, S135, S136

    func testOpenDiscordResolvesToTheRunningCopyNotToAnAmbiguousFour() async {
        guard case .match(let app) = DesktopAppChoice.resolve("discord", among: discord()) else { return XCTFail("must not be ambiguous") }
        XCTAssertEqual(app.path, running, "the running copy wins over the installed one")
        XCTAssertEqual(app.processes.map(\.pid), [500])
    }

    func testTheRunningCopyWinsWhicheverIsListedFirst() async {
        let reversed = Array(discord().reversed())
        guard case .match(let app) = DesktopAppChoice.resolve("Discord", among: reversed) else { return XCTFail("must not be ambiguous") }
        XCTAssertEqual(app.path, running)
    }

    func testAnInstalledCopyIsKeptWhenNothingRuns() async {
        guard case .match(let app) = DesktopAppChoice.resolve("discord", among: discord(runningCopy: false)) else { return XCTFail("must not be ambiguous") }
        XCTAssertEqual(app.path, installed, "the first installed copy")
        XCTAssertFalse(app.running)
    }

    func testAppsInsideAnotherAppsBundleAreHelpersAndAreSkipped() async {
        let names = DesktopAppChoice.reduce(discord(), query: "discord").map(\.name)
        XCTAssertEqual(names, ["Discord"])
        XCTAssertFalse(opener.nameContinues("discord"), "a helper's longer name does not hold back \"open discord\"")
    }

    func testAMenuBarAppInsideAnotherBundleCountsWhenNamedExactly() async {
        guard case .match(let app) = DesktopAppChoice.resolve("Discord Helper", among: discord()) else { return XCTFail("the helper was named exactly") }
        XCTAssertEqual(app.bundleId, "com.hnc.Discord.helper")
        // A regular app inside a bundle never counts, even by its exact name.
        let regular = DesktopAppCandidate(name: "Inner", bundleId: "x.inner", path: "/Applications/Outer.app/Contents/Inner.app", menuBar: false)
        XCTAssertEqual(DesktopAppChoice.reduce([regular], query: "Inner"), [])
    }

    func testAnExactNameBeatsAPartialOne() async {
        let list = [DesktopAppCandidate(name: "Mail", bundleId: "a.mail", path: "/Applications/Mail.app"),
                    DesktopAppCandidate(name: "Mailspring", bundleId: "b.spring", path: "/Applications/Mailspring.app")]
        guard case .match(let app) = DesktopAppChoice.resolve("mail", among: list) else { return XCTFail("exact must win") }
        XCTAssertEqual(app.name, "Mail")
    }

    func testTwoDifferentAppsWithTheSameNameAsk() async {
        let list = [DesktopAppCandidate(name: "Notes", bundleId: "a.notes", path: "/Applications/Notes.app"),
                    DesktopAppCandidate(name: "Notes", bundleId: "b.notes", path: "/Applications/Other/Notes.app"),
                    DesktopAppCandidate(name: "Notes Pro", bundleId: "c.notes", path: "/Applications/Notes Pro.app")]
        guard case .ambiguous(let found) = DesktopAppChoice.resolve("notes", among: list) else { return XCTFail("different bundle ids must ask") }
        XCTAssertEqual(found.map(\.bundleId), ["a.notes", "b.notes"], "only the exact names compete, not the partial one")
    }

    // MARK: S137: a running app is brought forward, never started twice

    func testARunningAppIsActivatedAndNeverLaunchedAgain() async {
        system.list = discord()
        let outcome = await opener.open("open discord".replacingOccurrences(of: "open ", with: ""))
        XCTAssertEqual(outcome, .opened("Discord"))
        XCTAssertEqual(system.calls, ["activate 500"], "no second copy from /Applications")
    }

    func testAHiddenAppIsShownFirst() async {
        system.list = discord()
        system.states[500] = DesktopRunningState(hidden: true, windows: 1, minimised: 0)
        _ = await opener.open("Discord")
        XCTAssertEqual(system.calls, ["unhide 500", "activate 500"])
    }

    func testAMinimisedWindowIsRestored() async {
        system.list = discord()
        system.states[500] = DesktopRunningState(windows: 1, minimised: 1)
        _ = await opener.open("Discord")
        XCTAssertEqual(system.calls, ["restore 500", "activate 500"])
    }

    func testAnAppWithOneMinimisedAndOneVisibleWindowRestoresNothing() async {
        system.list = discord()
        system.states[500] = DesktopRunningState(windows: 2, minimised: 1)
        _ = await opener.open("Discord")
        XCTAssertEqual(system.calls, ["activate 500"])
    }

    func testAnAppWithNoWindowIsReopenedLikeADockClick() async {
        system.list = discord()
        system.states[500] = DesktopRunningState(windows: 0)
        let outcome = await opener.open("Discord")
        XCTAssertEqual(outcome, .opened("Discord"))
        XCTAssertEqual(system.calls, ["activate 500", "reopen 500"])
    }

    func testAMenuBarAppWithNoWindowIsNotReopened() async {
        XCTAssertEqual(DesktopAppChoice.steps(for: DesktopRunningState(regular: false, windows: 0)), [.activate])
    }

    func testAppsThatCannotBeCountedGetOnlyTheActivation() async {
        XCTAssertEqual(DesktopAppChoice.steps(for: DesktopRunningState(windows: nil)), [.activate])
    }

    func testAnAppThatIsNotRunningIsLaunchedOnce() async {
        system.list = discord(runningCopy: false)
        let outcome = await opener.open("Discord")
        XCTAssertEqual(outcome, .opened("Discord"))
        XCTAssertEqual(system.calls, ["launch \(installed)"])
    }

    // MARK: S138: two processes of one app

    private func browsers(_ one: DesktopProcessInfo, _ two: DesktopProcessInfo) -> [DesktopAppCandidate] {
        [DesktopAppCandidate(name: "Browser", bundleId: "x.browser", path: "/Applications/Browser.app", processes: [one, two])]
    }

    func testTwoProcessesWithOneInFrontOpenTheFrontOne() async {
        system.list = browsers(DesktopProcessInfo(pid: 10), DesktopProcessInfo(pid: 20, frontmost: true))
        let outcome = await opener.open("browser")
        XCTAssertEqual(outcome, .opened("Browser"))
        XCTAssertEqual(system.calls, ["activate 20"])
    }

    func testWithNoneInFrontTheOneUsedLastWins() async {
        let now = Date()
        system.list = browsers(DesktopProcessInfo(pid: 10, lastActivated: now.addingTimeInterval(-60)), DesktopProcessInfo(pid: 20, lastActivated: now))
        _ = await opener.open("browser")
        XCTAssertEqual(system.calls, ["activate 20"])
    }

    func testAnAutomationsHiddenOrHeadlessProcessNeverWins() async {
        let mine = DesktopProcessInfo(pid: 10)
        XCTAssertEqual(DesktopAppChoice.process(among: [mine, DesktopProcessInfo(pid: 20, regular: false, frontmost: true)]), 10, "headless, even in front")
        XCTAssertEqual(DesktopAppChoice.process(among: [DesktopProcessInfo(pid: 20, hidden: true, lastActivated: Date()), mine]), 10, "hidden, even when used last")
        XCTAssertEqual(DesktopAppChoice.process(among: [DesktopProcessInfo(pid: 20, hidden: true), DesktopProcessInfo(pid: 30, hidden: true, frontmost: true)]), 30,
                       "when every real process is hidden, the usual order decides")
    }

    func testTwoProcessesThatCannotBeToldApartAreNotGuessed() async {
        system.list = browsers(DesktopProcessInfo(pid: 10), DesktopProcessInfo(pid: 20))
        guard case .couldNotOpen(let reason) = await opener.open("browser") else { return XCTFail("must say it could not choose") }
        XCTAssertTrue(reason.contains("several processes"), reason)
        XCTAssertTrue(system.calls.isEmpty)
    }

    // MARK: S139

    func testAnAppThatDoesNotComeToTheFrontIsSaidPlainly() async {
        system.list = discord()
        system.comesToFront = false
        guard case .couldNotOpen(let reason) = await opener.open("Discord") else { return XCTFail("must not report opened") }
        XCTAssertTrue(reason.contains("did not come to the front"), reason)
    }

    func testAnAppThatDoesNotStartIsSaidPlainly() async {
        system.list = discord(runningCopy: false)
        system.launchPid = nil
        guard case .couldNotOpen(let reason) = await opener.open("Discord") else { return XCTFail("must not report opened") }
        XCTAssertTrue(reason.contains("did not start"), reason)
    }

    func testAnUnknownNameIsNotFoundWithTheClosestApps() async {
        system.list = discord()
        guard case .notFound(let closest) = await opener.open("Discrod") else { return XCTFail("a misspelling that is close still matches or lists") }
        XCTAssertTrue(closest.isEmpty || closest == ["Discord"])
    }

    func testExistsOnlyForAWholeNameAndIgnoresHelpers() async {
        system.list = discord()
        XCTAssertTrue(opener.exists("discord"))
        XCTAssertFalse(opener.exists("disc"))
    }
}
