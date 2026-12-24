import XCTest
@testable import IronPetCore

/// Part AB: every task checks its end and every reason is written (S219 to S225), and the check is the turn the loop already makes
/// (S237 to S241).
@MainActor
final class DesktopEndCheckTests: XCTestCase {
    /// How many requests a separate check request would have taken for a one-action task: the action, the check, the done.
    private let separateCheckCalls = 3

    private func done(_ summary: String = "Opened YouTube.", outcome: String? = "done", check: String? = "The YouTube home page is in front.") -> DesktopToolCall {
        var args: [String: Any] = ["summary": summary]
        if let outcome { args["outcome"] = outcome }
        if let check { args["check"] = check }
        return DesktopToolCall(name: "done", args: args)
    }

    private let open = DesktopToolCall(name: "open_url", args: ["url": "https://youtube.com"])

    private func run(_ script: [[DesktopToolCall]], transcript: String = "open youtube") async -> (DesktopAgentResult, FakeProvider, FakeScreen) {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: transcript, timing: DesktopTiming())
        return (result, provider, screen)
    }

    // S219
    func testEvaluateRefusesADoneInTheMessageOfAnActionAndOtherwiseChecks() async {
        func verdict(_ outcome: String?, _ check: String, last: Int?, turn: Int, before: Bool = false, screen: Bool = true) -> DesktopEndCheck.Verdict {
            DesktopEndCheck.evaluate(done: .init(outcome: outcome, check: check), lastActionTurn: last, doneTurn: turn, actedBeforeInMessage: before, screenSeen: screen)
        }
        XCTAssertEqual(verdict("done", "Open.", last: 1, turn: 1, before: true), .refuse)
        XCTAssertEqual(verdict("failed", "Open.", last: 1, turn: 1, before: true), .refuse, "whatever the outcome")
        XCTAssertEqual(verdict("done", "", last: 1, turn: 2), .end(.notRun))
        XCTAssertEqual(verdict("done", "   ", last: 1, turn: 2), .end(.notRun))
        XCTAssertEqual(verdict("done", "The page is open.", last: 1, turn: 2), .end(.passed))
        XCTAssertEqual(verdict(nil, "The page is open.", last: 1, turn: 2), .end(.passed))
        XCTAssertEqual(verdict("partial", "The wrong profile shows.", last: 1, turn: 2), .end(.failed))
        XCTAssertEqual(verdict("done", "An answer.", last: nil, turn: 1), .end(.passed), "a pure question")
        XCTAssertEqual(verdict("done", "The page is open.", last: 1, turn: 2, screen: false), .end(.notRun))
        XCTAssertEqual(DesktopEndCheck.refusalText, "Not finished yet: the screen after your last action comes with the next message. Check it, then call done with check and outcome.")
    }

    func testTheDoneToolRequiresTheCheck() async {
        let tool = DesktopAgentTools.all.first { $0.name == "done" }
        XCTAssertEqual(tool?.required, ["summary", "check"])
        XCTAssertTrue(tool?.description.contains("check is required: what the current screen shows after your last action.") == true)
    }

    // S220
    func testATextOnlyTurnAfterActionsEndsAtOnceNotCheckedWithItsTextAsTheSummary() async {
        let (result, provider, _) = await run([[open], []])
        XCTAssertEqual(provider.histories.count, 2, "no third request is sent to verify")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.check, .notRun)
        let notice = DesktopRequestOutcome(result: result, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertTrue(notice?.text.hasPrefix("Finished, but I could not check the result on screen.") == true, notice?.text ?? "")
        XCTAssertNotEqual(notice?.text, "Done.")
    }

    func testATextOnlyAnswerWithNoActionsIsAPassedAnswer() async {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([[]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "what is open", timing: DesktopTiming())
        XCTAssertEqual(result.check, .passed)
        XCTAssertEqual(result.summary, "Nothing to do.")
        XCTAssertEqual(provider.histories.count, 1)
    }

    // S221
    func testTheFastCheckKindsOfTheCommands() async {
        func kind(_ name: String, _ args: [String: Any] = [:]) -> DesktopFastCheck.Kind { DesktopFastCheck.kind(for: DesktopToolCall(name: name, args: args)) }
        XCTAssertEqual(kind("scroll", ["direction": "down"]), .screenChanged)
        XCTAssertEqual(kind("key", ["combo": "cmd+t"]), .screenChanged)
        XCTAssertEqual(kind("key", ["combo": "cmd+c"]), .notVisible)
        XCTAssertEqual(kind("key", ["combo": "cmd+a"]), .notVisible)
        XCTAssertEqual(kind("system_key", ["name": "app_switcher"]), .screenChanged)
        XCTAssertEqual(kind("system_key", ["name": "spotlight"]), .screenChanged)
        XCTAssertEqual(kind("system_key", ["name": "mission_control"]), .screenChanged)
        XCTAssertEqual(kind("system_key", ["name": "volume_up"]), .volume)
        XCTAssertEqual(kind("system_key", ["name": "play_pause"]), .notVisible)
        XCTAssertEqual(kind("open_app", ["name": "Safari"]), .front("Safari"))
        XCTAssertEqual(kind("open_folder", ["name": "downloads"]), .front("Finder"))
        XCTAssertEqual(kind("open_url", ["url": "https://a.example", "app": "Google Chrome"]), .front("Google Chrome"))
        XCTAssertEqual(kind("type_text", ["text": "hello"]), .focusedValue("hello"))
    }

    // S222
    func testTheFastCheckVerdicts() async {
        let scroll = DesktopToolCall(name: "scroll", args: ["direction": "down"])
        var seen = DesktopFastCheck.Observation()
        seen.pictureChanged = true
        XCTAssertEqual(DesktopFastCheck.evaluate(.screenChanged, call: scroll, seen).result, .passed)
        seen.pictureChanged = false
        let failed = DesktopFastCheck.evaluate(.screenChanged, call: scroll, seen)
        XCTAssertEqual(failed.result, .failed)
        XCTAssertEqual(failed.problem, "the page did not move.")
        seen.pictureChanged = nil
        let unseen = DesktopFastCheck.evaluate(.screenChanged, call: scroll, seen)
        XCTAssertEqual(unseen.result, .failed, "S5: a scroll with no picture, no tree change and no confirmation is not reported as done")
        XCTAssertEqual(unseen.problem, "the page did not move.")
        seen.treeChanged = true
        XCTAssertEqual(DesktopFastCheck.evaluate(.screenChanged, call: scroll, seen).result, .passed, "a tree change shows the page moved")
        seen.treeChanged = false
        seen.pictureChanged = false
        seen.toolConfirmed = true
        XCTAssertEqual(DesktopFastCheck.evaluate(.screenChanged, call: scroll, seen).result, .passed, "the tool saw the content move")
        let key = DesktopToolCall(name: "key", args: ["combo": "pagedown"])
        seen = DesktopFastCheck.Observation()
        XCTAssertEqual(DesktopFastCheck.evaluate(.screenChanged, call: key, seen).result, .notRun, "other kinds keep today's behaviour")

        let folder = DesktopToolCall(name: "open_folder", args: ["name": "downloads"])
        var finder = DesktopFastCheck.Observation()
        finder.afterApp = "Finder"
        finder.afterWindow = "Downloads"
        XCTAssertEqual(DesktopFastCheck.evaluate(.front("Finder"), call: folder, folder: "Downloads", finder).result, .passed)
        finder.afterWindow = "Documents"
        XCTAssertEqual(DesktopFastCheck.evaluate(.front("Finder"), call: folder, folder: "Downloads", finder).problem, "Finder did not show Downloads.")

        let type = DesktopToolCall(name: "type_text", args: ["text": "hello"])
        var field = DesktopFastCheck.Observation()
        field.tree = "[1] textfield \"Note\" value \"hello there\""
        XCTAssertEqual(DesktopFastCheck.evaluate(.focusedValue("hello"), call: type, field).result, .passed)
        field.tree = "[1] textfield \"Note\" value \"\""
        XCTAssertEqual(DesktopFastCheck.evaluate(.focusedValue("hello"), call: type, field).problem, "the field does not show the typed text.")
        field.tree = nil
        XCTAssertEqual(DesktopFastCheck.evaluate(.focusedValue("hello"), call: type, field).result, .notRun)

        let copy = DesktopToolCall(name: "key", args: ["combo": "cmd+c"])
        XCTAssertEqual(DesktopFastCheck.evaluate(.notVisible, call: copy, .init()).result, .notRun)
        XCTAssertEqual(DesktopFastCheck.uncheckedLine("Copied."), "Copied, but I could not check it on screen.")
    }

    func testAFastPathRequestNeverShowsABareDone() async {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { XCTFail("the fast path calls no model"); return nil }
        let result = await agent.run(transcript: "copy", timing: DesktopTiming())
        let notice = DesktopRequestOutcome(result: result, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(notice?.text, "Copied, but I could not check it on screen.")
        XCTAssertNotEqual(notice?.text, "Done.")
    }

    // S223
    func testEveryResultKindGivesANoticeWithAWrittenReason() async {
        for kind in [DesktopAgentResult.Kind.done, .failed, .stopped, .declined] {
            let result = DesktopAgentResult(kind: kind, path: "p", summary: "Text.")
            let outcome = DesktopRequestOutcome(result: result, targetName: "Ghost")
            XCTAssertNotNil(outcome)
            let notice = outcome.map { DesktopEndNotice.make(for: $0) }
            XCTAssertFalse(notice?.text.isEmpty ?? true)
            if kind != .done { XCTAssertNotEqual(notice?.text, "Text.", "a non-passed end says why in words: \(kind)") }
        }
        XCTAssertNil(DesktopRequestOutcome(result: DesktopAgentResult(kind: .ignored, path: "p", summary: ""), targetName: "Ghost"))
        for early in [DesktopAgent.errorResult(path: "locked", DesktopAgent.lockedMessage), DesktopAgent.errorResult(path: "error", "There is no key.")] {
            let text = DesktopRequestOutcome(result: early, targetName: "Ghost").map { DesktopEndNotice.make(for: $0).text } ?? ""
            XCTAssertTrue(text.hasPrefix("Stopped because of an error: "), text)
        }
    }

    // S224
    func testTheHelperLogShowsTheTextOfTheCardAndTheEnding() async {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([[open], [done()]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "open youtube", timing: DesktopTiming())
        let entry = agent.activity.entries(at: Date()).first
        XCTAssertEqual(entry?.summary, "Opened YouTube.")
        XCTAssertEqual(entry?.endingWords, "done")

        let unchecked = DesktopAgent(screen: FakeScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        let second = FakeProvider([[open], [done(check: nil)]])
        unchecked.makeProvider = { second }
        _ = await unchecked.run(transcript: "open youtube", timing: DesktopTiming())
        let row = unchecked.activity.entries(at: Date()).first
        XCTAssertEqual(row?.endingWords, "not checked")
        XCTAssertEqual(row?.summary, "Finished, but I could not check the result on screen. Opened YouTube.")
        let rows = DesktopHelperLog.rows(from: unchecked.activity.entries(at: Date()), now: Date(), timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(rows.first?.ending, "Not checked")
    }

    // S225
    func testThePromptHasTheCheckLineAndNoSeparateCheckRequest() async {
        let prompt = DesktopAgentPrompt.system
        XCTAssertTrue(prompt.contains("After your last action you get the screen once more. In that turn, check it: call done with check (what you see now) and outcome done when the task is done"))
        XCTAssertTrue(prompt.contains("Never call done in the same message as an action."))
    }

    // S237
    func testAOneActionTaskMakesTwoRequestsAndNoThird() async {
        let (result, provider, screen) = await run([[open], [done()]])
        XCTAssertEqual(provider.histories.count, separateCheckCalls - 1)
        XCTAssertEqual(provider.histories.count, 2)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.check, .passed)
        XCTAssertEqual(provider.screens.count, 2, "request 2 carries the screen taken after the settle")
        XCTAssertEqual(screen.performed.map(\.name), ["open_url"], "no screenshot call")
        let seen = provider.histories[1].flatMap { message -> [String] in
            if case .results(let results, _) = message { return results.map(\.call.name) }
            return []
        }
        XCTAssertEqual(seen, ["open_url"], "request 2 carries open_url's result")
    }

    // S238
    func testASameMessageDoneIsRefusedOnceAndAnEmptyCheckEndsAtTheNextTurn() async {
        let (result, provider, _) = await run([[open, done()], [done()]])
        XCTAssertEqual(provider.histories.count, 2)
        XCTAssertEqual(result.check, .passed)

        let (unchecked, uncheckedProvider, _) = await run([[open], [done(check: "")]])
        XCTAssertEqual(uncheckedProvider.histories.count, 2)
        XCTAssertEqual(unchecked.check, .notRun)
        let text = DesktopRequestOutcome(result: unchecked, targetName: "Ghost").map { DesktopEndNotice.make(for: $0).text } ?? ""
        XCTAssertTrue(text.hasPrefix("Finished, but I could not check the result on screen. "), text)
    }

    // S239
    func testOnlyAnActionBeforeTheDoneInItsOwnMessageIsRefused() async {
        func result(_ name: String, _ args: [String: Any] = [:], error: Bool = false) -> DesktopMessage.Result {
            .init(call: DesktopToolCall(name: name, args: args), outcome: DesktopToolResult(text: "ok", isError: error))
        }
        XCTAssertTrue(DesktopAgent.actedBeforeDone(results: [result("open_url"), result("done")]))
        XCTAssertFalse(DesktopAgent.actedBeforeDone(results: [result("done"), result("open_url")]), "calls after a done are skipped")
        XCTAssertFalse(DesktopAgent.actedBeforeDone(results: [result("list_windows"), result("done")]))
        XCTAssertFalse(DesktopAgent.actedBeforeDone(results: [result("open_url", error: true), result("done")]))
        XCTAssertFalse(DesktopAgent.actedBeforeDone(results: [result("done")]))
    }

    // S240
    func testAFailedCheckEndsThroughTheOneEndPathAndANewActionKeepsTheLoopGoing() async {
        let click = DesktopToolCall(name: "click_at", args: ["x": 10, "y": 10])
        let (failed, provider, _) = await run([[click], [done("The Save button did nothing.", outcome: "failed", check: "The dialog is still open.")]])
        XCTAssertEqual(provider.histories.count, 2)
        XCTAssertEqual(failed.kind, .failed)
        XCTAssertEqual(failed.check, .failed)
        XCTAssertEqual(DesktopRequestOutcome(result: failed, targetName: "Ghost").map { DesktopEndNotice.make(for: $0).text }, "Failed: The Save button did nothing.")

        let press = DesktopToolCall(name: "scroll", args: ["direction": "down"])
        let (again, againProvider, _) = await run([[click], [press], [done()]])
        XCTAssertEqual(againProvider.histories.count, 3, "an action in the check turn is again followed by exactly one check turn")
        XCTAssertEqual(again.check, .passed)
    }

    // S241
    func testNoEndSendsARequestToVerifyAnything() async {
        let (text, textProvider, _) = await run([[open], []])
        XCTAssertEqual(textProvider.histories.count, 2)
        XCTAssertEqual(text.kind, .done)
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([])
        agent.makeProvider = { XCTFail("a fast-path command asks no model"); return provider }
        let fast = await agent.run(transcript: "scroll down", timing: DesktopTiming())
        XCTAssertEqual(provider.histories.count, 0)
        XCTAssertEqual(fast.path, "fast path, no model call")
    }
}
