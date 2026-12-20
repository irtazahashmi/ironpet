import XCTest
@testable import IronPetCore

/// Part AY: a task with a stated end is kept to it (S559 to S572). The guard on its own first, then the loop around it.
final class DesktopEndGuardTests: XCTestCase {
    private let facts = DesktopEndGuard.Facts(appName: "Chrome")

    private func refused(_ verdict: DesktopEndGuard.Verdict) -> String? {
        if case .refuse(let text, _) = verdict { return text }
        return nil
    }

    func testAPartialDoneWithAnEndAndNoBlockerIsRefusedWithTheWordsOfDecision3() {
        var guardrail = DesktopEndGuard()
        let verdict = guardrail.check(outcome: "partial", end: "game over", blocker: nil, facts: facts)
        XCTAssertEqual(refused(verdict), "The user asked to keep going until game over; the screen does not show it yet. Keep going.")
        guard case .refuse(_, let log) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertEqual(log, "Refused done (partial): the end 'game over' is not shown yet (1 of 3)")
    }

    func testASuccessDoneIsNeverRefusedAndNoEndOrNoneChangesNothing() {
        var guardrail = DesktopEndGuard()
        XCTAssertEqual(guardrail.check(outcome: "done", end: "game over", blocker: nil, facts: facts), .allow(log: nil))
        XCTAssertEqual(guardrail.check(outcome: nil, end: "game over", blocker: nil, facts: facts), .allow(log: nil))
        XCTAssertEqual(guardrail.check(outcome: "partial", end: nil, blocker: nil, facts: facts), .allow(log: nil))
        XCTAssertEqual(guardrail.check(outcome: "failed", end: "none", blocker: nil, facts: facts), .allow(log: nil))
        XCTAssertEqual(guardrail.check(outcome: "partial", end: "  ", blocker: nil, facts: facts), .allow(log: nil))
        XCTAssertEqual(guardrail.refusals, 0)
    }

    func testAppClosedPassesOnlyWhenTheAppHasNoWindow() {
        var guardrail = DesktopEndGuard()
        let blocker = DesktopEndGuard.Blocker(kind: "app_closed", reason: "Chrome closed")
        var open = facts
        open.appHasWindow = true
        XCTAssertEqual(refused(guardrail.check(outcome: "failed", end: "game over", blocker: blocker, facts: open)),
                       "Chrome is still open; keep going or name the blocker you see.")
        var closed = facts
        closed.appHasWindow = false
        XCTAssertEqual(guardrail.check(outcome: "failed", end: "game over", blocker: blocker, facts: closed),
                       .allow(log: "Done with a blocker: app_closed (Chrome closed)"))
    }

    func testAnErrorDialogPassesOnlyWithASheetOrDialogInTheFrontWindow() {
        var guardrail = DesktopEndGuard()
        let blocker = DesktopEndGuard.Blocker(kind: "error_dialog", reason: "Disk full")
        XCTAssertNotNil(refused(guardrail.check(outcome: "failed", end: "17:15", blocker: blocker, facts: facts)))
        var shown = facts
        shown.dialogInFront = true
        XCTAssertEqual(guardrail.check(outcome: "failed", end: "17:15", blocker: blocker, facts: shown), .allow(log: "Done with a blocker: error_dialog (Disk full)"))
    }

    // S720: a permission prompt is a sheet or a dialog in the front window.
    func testNeedsUserPassesWithAnApprovalAPasswordFieldAQuestionOrADialogInFront() {
        let blocker = DesktopEndGuard.Blocker(kind: "needs_user", reason: "needs the password")
        for change: (inout DesktopEndGuard.Facts) -> Void in [
            { $0.approvalWaiting = true }, { $0.passwordFieldVisible = true }, { $0.modelAsksQuestion = true }, { $0.dialogInFront = true },
        ] {
            var guardrail = DesktopEndGuard()
            XCTAssertNotNil(refused(guardrail.check(outcome: "partial", end: "game over", blocker: blocker, facts: facts)), "nothing waits")
            var waiting = facts
            change(&waiting)
            XCTAssertEqual(guardrail.check(outcome: "partial", end: "game over", blocker: blocker, facts: waiting),
                           .allow(log: "Done with a blocker: needs_user (needs the password)"))
        }
    }

    func testImpossiblePassesOnTheThirdDoneInARowAndAScreenChangeStartsTheCountAgain() {
        var guardrail = DesktopEndGuard()
        let blocker = DesktopEndGuard.Blocker(kind: "impossible", reason: "no such level")
        XCTAssertNotNil(refused(guardrail.check(outcome: "failed", end: "level 9", blocker: blocker, facts: facts)))
        XCTAssertNotNil(refused(guardrail.check(outcome: "failed", end: "level 9", blocker: blocker, facts: facts)))
        guardrail.screenChanged()
        XCTAssertEqual(guardrail.refusals, 0)
        XCTAssertNotNil(refused(guardrail.check(outcome: "failed", end: "level 9", blocker: blocker, facts: facts)))
        XCTAssertNotNil(refused(guardrail.check(outcome: "failed", end: "level 9", blocker: blocker, facts: facts)))
        XCTAssertEqual(guardrail.check(outcome: "failed", end: "level 9", blocker: blocker, facts: facts), .allow(log: "Done with a blocker: impossible (no such level)"))
    }

    func testAKindTheCodeCannotVerifyFollowsTheImpossibleRule() {
        var guardrail = DesktopEndGuard()
        let blocker = DesktopEndGuard.Blocker(kind: "weird", reason: "x")
        XCTAssertNotNil(refused(guardrail.check(outcome: "partial", end: "game over", blocker: blocker, facts: facts)))
        XCTAssertNotNil(refused(guardrail.check(outcome: "partial", end: "game over", blocker: blocker, facts: facts)))
        XCTAssertEqual(guardrail.check(outcome: "partial", end: "game over", blocker: blocker, facts: facts), .allow(log: "Done with a blocker: weird (x)"))
    }

    func testTheBlockerIsReadFromTheToolArguments() {
        XCTAssertEqual(DesktopEndGuard.Blocker.parse(["kind": "app_closed", "reason": "Chrome closed"]), DesktopEndGuard.Blocker(kind: "app_closed", reason: "Chrome closed"))
        XCTAssertNil(DesktopEndGuard.Blocker.parse(nil))
        XCTAssertNil(DesktopEndGuard.Blocker.parse("none"))
        XCTAssertNil(DesktopEndGuard.Blocker.parse(["reason": "no kind"]))
    }

    func testTheFactsAreReadFromTheTreeText() {
        let closed = DesktopEndGuard.Facts.read(treeText: "Frontmost app: Chrome\nChrome is in front and has no window. Use list_windows, menu_bar, open_app or open_url.", app: "Chrome")
        XCTAssertFalse(closed.appHasWindow)
        let sheet = DesktopEndGuard.Facts.read(treeText: "Frontmost app: Chrome\n[1] button \"Save\"\n[7] sheet \"Error\"\n[8] button \"OK\"", app: "Chrome")
        XCTAssertTrue(sheet.appHasWindow)
        XCTAssertTrue(sheet.dialogInFront)
        let password = DesktopEndGuard.Facts.read(treeText: "Frontmost app: Chrome\n[3] passwordfield", app: "Chrome")
        XCTAssertTrue(password.passwordFieldVisible)
        XCTAssertFalse(password.dialogInFront)
        let plain = DesktopEndGuard.Facts.read(treeText: "Frontmost app: Chrome\n[1] button \"Dialog box settings\"", app: "Chrome")
        XCTAssertFalse(plain.dialogInFront, "the word in a label is not a dialog role")
    }

    func testATaskKeepsItsEndThroughAnAddAndLosesItOnAReplace() {
        var task = DesktopTask(text: "play", startedAt: Date())
        XCTAssertNil(task.activeEnd)
        XCTAssertFalse(task.endStated)
        task.setEnd("game over")
        XCTAssertEqual(task.activeEnd, "game over")
        task.apply(.add("and keep the score"))
        XCTAssertEqual(task.activeEnd, "game over", "an add keeps the end")
        task.apply(.replace("open Mail"))
        XCTAssertNil(task.activeEnd)
        XCTAssertFalse(task.endStated, "a replace starts a new task with no end until one is stated")
        task.setEnd("none")
        XCTAssertNil(task.activeEnd)
        XCTAssertTrue(task.endStated)
    }

    func testTheChipShowsUntilTheEndWithOrWithoutTheTime() {
        var task = DesktopTask(text: "play Tetris", startedAt: Date(timeIntervalSince1970: 0))
        let now = Date(timeIntervalSince1970: 120)
        XCTAssertNil(DesktopTaskChip.make(task: task, now: now, showTime: false).running)
        XCTAssertEqual(DesktopTaskChip.make(task: task, now: now, showTime: true).running, "2 min")
        task.setEnd("game over")
        XCTAssertEqual(DesktopTaskChip.make(task: task, now: now, showTime: false).running, "until game over")
        XCTAssertEqual(DesktopTaskChip.make(task: task, now: now, showTime: true).running, "2 min, until game over")
    }

    // S570
    func testThePromptAndTheSkillHaveTheLinesOfDecision6WordForWord() {
        let prompt = DesktopAgentPrompt.system
        XCTAssertTrue(prompt.contains("- For a game, play move by move: look at the picture, choose the next move from what it shows, then act; never send moves at random. For a game that moves by itself, keep each batch of keys short and look again."))
        XCTAssertTrue(prompt.contains("State the task's end with update_task mode end. While that end is not reached, done with partial or failed is refused unless you name a real blocker."))
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("A task with a stated end (\"until game over\", a time, a score) keeps going until the screen shows that end"), skill)
    }

    // S571
    func testBothProvidersSendTheEndFieldAndTheBlocker() throws {
        let tools = DesktopAgentTools.all
        let update = try XCTUnwrap(tools.first { $0.name == "update_task" })
        let props = try XCTUnwrap(update.schema["properties"] as? [String: Any])
        XCTAssertEqual((props["mode"] as? [String: Any])?["enum"] as? [String], ["add", "replace", "end"])
        XCTAssertNotNil(props["ends_when"])
        let finish = try XCTUnwrap(tools.first { $0.name == "done" })
        let doneProps = try XCTUnwrap(finish.schema["properties"] as? [String: Any])
        let blocker = try XCTUnwrap(doneProps["blocker"] as? [String: Any])
        let blockerProps = try XCTUnwrap(blocker["properties"] as? [String: Any])
        XCTAssertEqual((blockerProps["kind"] as? [String: Any])?["enum"] as? [String], ["error_dialog", "app_closed", "needs_user", "impossible"])
        XCTAssertNotNil(blockerProps["reason"])
        let anthropic = try AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: tools)
        XCTAssertTrue(String(decoding: anthropic, as: UTF8.self).contains("ends_when"))
        XCTAssertTrue(String(decoding: anthropic, as: UTF8.self).contains("app_closed"))
        let openAI = try OpenAIDesktopProvider(model: "gpt-test", key: { "k" }, transport: FakeTransport())
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: tools)
        XCTAssertTrue(String(decoding: openAI, as: UTF8.self).contains("ends_when"))
        XCTAssertTrue(String(decoding: openAI, as: UTF8.self).contains("app_closed"))
    }
}

/// The loop around the guard: the scripted conversation of S559 and its neighbours.
@MainActor
final class DesktopEndGuardAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?
    var logged: [String] = []
    var tasks: [DesktopTask?] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
        agent.onTask = { [unowned self] in tasks.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func end(_ text: String) -> DesktopToolCall { call("update_task", ["mode": "end", "ends_when": text]) }
    private func partial(_ extra: [String: Any] = [:]) -> DesktopToolCall {
        call("done", ["summary": "Score 104, not over.", "outcome": "partial", "check": "The board is still playing."].merging(extra) { $1 })
    }
    private func finished() -> DesktopToolCall { call("done", ["summary": "Game over.", "outcome": "done", "check": "The board shows GAME OVER."]) }
    private func results(_ history: [DesktopMessage]) -> [DesktopMessage.Result] {
        history.flatMap { message -> [DesktopMessage.Result] in
            if case .results(let list, _) = message { return list }
            return []
        }
    }
    /// A key press that changes the screen, so the guard's count starts again.
    private func changingKeys() {
        var count = 0
        screen.result = { [unowned self] call in
            if call.name == "key" { count += 1; screen.tree = "Frontmost app: Chrome\n[1] button \"Hold\"\nMove \(count)" }
            return DesktopToolResult(text: "ok", how: "fake")
        }
    }

    // S559
    func testAPartialDoneWithAnEndIsRefusedAndTheTaskGoesOn() async {
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial()], [call("key", ["combo": "space"])], [finished()]])
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.filter { $0.name == "key" }.count, 2, "turn 3 plays on")
        XCTAssertEqual(provider?.histories.count, 4)
        let refusal = results(provider?.histories[2] ?? []).first { $0.call.name == "done" }
        XCTAssertEqual(refusal?.outcome.isError, true)
        XCTAssertEqual(refusal?.outcome.text.hasPrefix("The user asked to keep going until game over; the screen does not show it yet. Keep going."), true, refusal?.outcome.text ?? "")
        XCTAssertTrue(logged.contains("Refused done (partial): the end 'game over' is not shown yet (1 of 3)"), "\(logged)")
    }

    // S560
    func testASuccessDoneEndsAtOnce() async {
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [finished()]])
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider?.histories.count, 2)
    }

    // S561
    func testAppClosedPassesWhenTheAppHasNoWindowAndIsRefusedWhenItIsStillOpen() async {
        let blocker: [String: Any] = ["kind": "app_closed", "reason": "Chrome closed"]
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial(["outcome": "failed", "blocker": blocker])], [finished()]])
        let still = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(still.kind, .done)
        let refusal = results(provider?.histories[2] ?? []).first { $0.call.name == "done" }
        XCTAssertEqual(refusal?.outcome.text.hasPrefix("Chrome is still open; keep going or name the blocker you see."), true, refusal?.outcome.text ?? "")

        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
        screen.result = { [unowned self] call in
            if call.name == "key" { screen.treeOverride = DesktopTree(text: "Chrome is in front and has no window. Use list_windows, menu_bar, open_app or open_url.", count: 0) }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial(["outcome": "failed", "blocker": blocker])], [call("key", ["combo": "x"])]])
        let closed = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(closed.kind, .failed)
        XCTAssertEqual(provider?.histories.count, 2, "it ended at once")
        XCTAssertTrue(logged.contains("Done with a blocker: app_closed (Chrome closed)"), "\(logged)")
    }

    // S562
    func testAnErrorDialogPassesWithASheetInTheTree() async {
        let blocker: [String: Any] = ["kind": "error_dialog", "reason": "The game crashed"]
        screen.result = { [unowned self] call in
            if call.name == "key" { screen.tree = "Frontmost app: Chrome\n[1] button \"Hold\"\n[7] sheet \"Crash\"\n[8] button \"OK\"" }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial(["outcome": "failed", "blocker": blocker])], [call("key", ["combo": "x"])]])
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(provider?.histories.count, 2)
    }

    func testAnErrorDialogIsRefusedWithoutOne() async {
        let blocker: [String: Any] = ["kind": "error_dialog", "reason": "The game crashed"]
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial(["outcome": "failed", "blocker": blocker])], [finished()]])
        _ = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        let refusal = results(provider?.histories[2] ?? []).first { $0.call.name == "done" }
        XCTAssertEqual(refusal?.outcome.isError, true)
        XCTAssertEqual(refusal?.outcome.text.hasPrefix("No dialog or sheet shows in the front window; keep going or name the blocker you see."), true, refusal?.outcome.text ?? "")
    }

    // S563
    func testImpossiblePassesOnTheThirdDoneAndAChangedScreenResetsTheCount() async {
        let blocker: [String: Any] = ["kind": "impossible", "reason": "no such level"]
        let impossible = partial(["outcome": "failed", "blocker": blocker])
        provider = FakeProvider([[end("level 9"), call("key", ["combo": "a"])], [impossible], [impossible], [impossible]])
        let result = await agent.run(transcript: "play until level 9", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(provider?.histories.count, 4, "refused twice, passed on the third")
        XCTAssertTrue(logged.contains("Done with a blocker: impossible (no such level)"), "\(logged)")

        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
        changingKeys()
        let move = call("key", ["combo": "b"])
        provider = FakeProvider([[end("level 9"), call("key", ["combo": "a"])], [impossible], [impossible], [move], [impossible], [impossible], [impossible]])
        let again = await agent.run(transcript: "play until level 9", timing: DesktopTiming())
        XCTAssertEqual(again.kind, .failed)
        XCTAssertEqual(provider?.histories.count, 7, "a key that changed the screen between the second and the third means three more")
    }

    // S564
    func testNeedsUserPassesWithAPasswordFieldInFront() async {
        let blocker: [String: Any] = ["kind": "needs_user", "reason": "asks for the password"]
        provider = FakeProvider([[end("signed in"), call("key", ["combo": "a"])], [partial(["blocker": blocker])], [call("key", ["combo": "x"])]])
        // The default tree has a password field.
        let result = await agent.run(transcript: "sign in until the page loads", timing: DesktopTiming())
        XCTAssertNotEqual(result.kind, .stopped)
        XCTAssertEqual(provider?.histories.count, 2)
    }

    // S565
    func testTheUsersStopEndsTheTaskWithoutTheGuard() async {
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [call("key", ["combo": "space"])], [partial()]])
        screen.during = { [unowned self] _ in if screen.performed.count == 2 { agent.stop(reason: "voice") } }
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertFalse(logged.contains { $0.hasPrefix("Refused done") }, "\(logged)")
    }

    // S566
    func testWithoutAnEndAPartialDoneEndsTheTaskAndTheNoteAsksOnlyOnce() async {
        provider = FakeProvider([[call("key", ["combo": "a"])], [call("key", ["combo": "b"])], [partial()]])
        let result = await agent.run(transcript: "work through the list", timing: DesktopTiming())
        XCTAssertNotEqual(result.kind, .stopped)
        XCTAssertEqual(provider?.histories.count, 3, "a partial done ends the task as it did before")
        let notes = (provider?.histories ?? []).flatMap { history -> [String] in
            history.compactMap { message in if case .results(_, let note) = message, note.contains("Say when this task ends") { return note }; return nil }
        }
        XCTAssertTrue(notes.contains { $0.contains("Say when this task ends: update_task with mode end and ends_when (or none).") })
        let last = provider?.histories.last ?? []
        let count = last.filter { if case .results(_, let note) = $0 { return note.contains("Say when this task ends") }; return false }.count
        XCTAssertEqual(count, 1, "asked once")
    }

    func testNoneAsTheEndEndsLikeNoEnd() async {
        provider = FakeProvider([[end("none"), call("key", ["combo": "a"])], [partial()]])
        _ = await agent.run(transcript: "work on the list", timing: DesktopTiming())
        XCTAssertEqual(provider?.histories.count, 2)
        XCTAssertFalse(logged.contains { $0.hasPrefix("Refused done") })
    }

    // S567
    func testAReplaceClearsTheEndAndAnAddKeepsIt() async {
        provider = FakeProvider([[end("game over"), call("key", ["combo": "a"])],
                                 [call("update_task", ["mode": "add", "task": "and say the score"]), call("key", ["combo": "b"])], [partial()],
                                 [call("update_task", ["mode": "replace", "task": "open Mail"]), call("key", ["combo": "c"])], [partial()]])
        _ = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(provider?.histories.count, 5, "the end survived the add and the partial was refused; the replace let the next partial end the task")
        XCTAssertEqual(logged.filter { $0.hasPrefix("Refused done") }.count, 1)
        XCTAssertEqual(screen.regionClears, 1, "the replace cleared the working region, the add did not")
    }

    // S568
    func testTheMoneyLimitEndsAnEndHeldTaskAsItsOwnPartSays() async {
        agent.taskLimit = { DesktopTaskLimit(enabled: true, dollars: 1) }
        let scripted = ScriptedProvider { index, _ in
            index == 0 ? .init(calls: [DesktopToolCall(name: "update_task", args: ["mode": "end", "ends_when": "game over"]), DesktopToolCall(name: "key", args: ["combo": "a"])], cost: 1.5)
                : .init(calls: [DesktopToolCall(name: "key", args: ["combo": "b"])], cost: 1.5)
        }
        agent.makeProvider = { scripted }
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertEqual(agent.currentTask?.ending, .stopped(by: .moneyLimit(1)))
        XCTAssertFalse(logged.contains { $0.hasPrefix("Refused done") })
    }

    // S569
    func testTheChipAndTheLogShowTheEndWhileItIsSet() async {
        provider = FakeProvider([[end("game over"), call("key", ["combo": "left"])], [partial()], [finished()]])
        _ = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertTrue(tasks.contains { $0?.activeEnd == "game over" })
        XCTAssertTrue(logged.contains("Task ends when: game over"), "\(logged)")
        XCTAssertTrue(logged.contains { $0.hasPrefix("Refused done (partial)") })
    }
}

/// CHANGE54, bench test 4: a "not found" while a list is short of its end. The guard reads the scroll bar, never the words.
final class DesktopListEndGuardTests: XCTestCase {
    private let items = DesktopEndGuard.ScrollArea(id: 12, name: "Items", position: 0.23)

    func testANotFoundWithAListShortOfItsEndIsRefusedWithTheListAndItsPercent() {
        var guardrail = DesktopEndGuard()
        let verdict = guardrail.checkNotFound(outcome: "not_found", areas: [items], searched: false)
        guard case .refuse(let text, _) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertEqual(text, "The list Items is not scrolled to its end (its scroll bar is at 23 percent). Press End or scroll it to the end, or use its search field, before you say the item is not there.")
    }

    func testAListAtItsEndASearchedFieldOrAnotherOutcomeLetsItThrough() {
        var guardrail = DesktopEndGuard()
        let atEnd = DesktopEndGuard.ScrollArea(id: 12, name: "Items", position: 0.995)
        XCTAssertEqual(guardrail.checkNotFound(outcome: "not_found", areas: [atEnd], searched: false), .allow(log: nil))
        XCTAssertEqual(guardrail.checkNotFound(outcome: "not_found", areas: [items], searched: true), .allow(log: nil))
        XCTAssertEqual(guardrail.checkNotFound(outcome: "done", areas: [items], searched: false), .allow(log: nil))
        XCTAssertEqual(guardrail.checkNotFound(outcome: "not_found", areas: [], searched: false), .allow(log: nil))
    }

    func testTheThirdNotFoundInARowWithNoScreenChangePassesAndAChangeStartsTheCountAgain() {
        var guardrail = DesktopEndGuard()
        for _ in 0..<2 {
            guard case .refuse = guardrail.checkNotFound(outcome: "not_found", areas: [items], searched: false) else { return XCTFail("refused twice") }
        }
        guard case .allow(let log) = guardrail.checkNotFound(outcome: "not_found", areas: [items], searched: false) else { return XCTFail("the third passes") }
        XCTAssertNotNil(log)
        guardrail.listScreenChanged()
        guard case .refuse = guardrail.checkNotFound(outcome: "not_found", areas: [items], searched: false) else { return XCTFail("a changed screen counts again") }
    }
}

@MainActor
final class DesktopListEndGuardAgentTests: XCTestCase {
    func testTheAgentRefusesANotFoundWhileTheListIsShortAndLetsItGoOnceThereIsASearch() async {
        let screen = FakeScreen()
        screen.scrollAreas = [DesktopEndGuard.ScrollArea(id: 12, name: "Items", position: 0.23)]
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { screen.appExists($0) }))
        let notFound = DesktopToolCall(name: "done", args: ["summary": "Item 87 is not there.", "outcome": "not_found", "check": "I looked."])
        let provider = FakeProvider([[notFound], [DesktopToolCall(name: "key", args: ["combo": "end"])], [notFound]])
        agent.makeProvider = { provider }
        var logged: [String] = []
        agent.writeLog = { logged.append($0) }
        screen.result = { call in
            if call.name == "key" { screen.scrollAreas = [DesktopEndGuard.ScrollArea(id: 12, name: "Items", position: 1.0)] }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        let result = await agent.run(transcript: "find item 87 in the list", timing: DesktopTiming())
        XCTAssertEqual(provider.histories.count, 3, "the first not_found was refused, End was pressed, the second went through")
        XCTAssertEqual(result.kind, .failed, "a not_found ends the task as not done")
        XCTAssertTrue(logged.contains { $0.hasPrefix("Refused done (not found): Items is at 23 percent") }, "\(logged)")
    }
}

/// CHANGE55, bench test 9: a `done` right after a value was typed into a field that is still on screen is refused once.
@MainActor
final class DesktopOpenEditGuardTests: XCTestCase {
    static let refusal = "Your last change is still open in the field or editor you used, and many apps save it only when you leave the field or close the editor. Finish it the way this app keeps changes, then check the value where the app shows it saved, such as the item in its list or calendar view. If the user only asked you to type into the field, call done again."

    private func run(_ script: [[DesktopToolCall]], open: Bool = true) async -> (FakeProvider, FakeScreen, DesktopAgentResult) {
        let screen = FakeScreen()
        screen.tree = "Frontmost app: Calendar\n[1] textfield \"Start\"\n[2] button \"Done\""
        screen.openEditOpen = open
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { screen.appExists($0) }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.confirm = { _ in true }
        let result = await agent.run(transcript: "move the event to 15:00", timing: DesktopTiming())
        return (provider, screen, result)
    }
    private func setValue(_ extra: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: "set_value", args: ["id": 1, "text": "15:00"].merging(extra) { $1 }) }
    private func typeText(_ extra: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: "type_text", args: ["text": "hello"].merging(extra) { $1 }) }
    private var key: DesktopToolCall { DesktopToolCall(name: "key", args: ["combo": "return"]) }
    private var finished: DesktopToolCall { DesktopToolCall(name: "done", args: ["summary": "Moved.", "outcome": "done", "check": "The field shows 15:00."]) }
    private func refusalText(_ provider: FakeProvider, history: Int) -> String? {
        provider.histories[history].flatMap { message -> [DesktopMessage.Result] in if case .results(let list, _) = message { return list }; return [] }
            .first { $0.call.name == "done" }?.outcome.text
    }

    func testADoneRightAfterSetValueIntoAFieldStillOnScreenIsRefusedWithTheExactText() async {
        let (provider, screen, _) = await run([[setValue()], [finished], [finished]])
        XCTAssertEqual(refusalText(provider, history: 2)?.hasPrefix(Self.refusal), true, "the text word for word, then the loop's own note")
        XCTAssertEqual(refusalText(provider, history: 3)?.hasPrefix(Self.refusal), true, "the field still reads open, so the second done is refused too")
        XCTAssertEqual(screen.openEditAsked.first, .some(1), "it asked about the field that was set")
    }

    /// S762: at most three refusals in a task, then the done goes through.
    func testTheRefusalRepeatsWhileTheFieldReadsOpenAtMostThreeTimes() async {
        let key2 = DesktopToolCall(name: "key", args: ["combo": "tab"])
        let (provider, _, result) = await run([[setValue()], [finished], [key], [finished], [key2], [finished], [key], [finished]])
        XCTAssertEqual(result.kind, .done, "\(result.summary) \(provider.histories.count)")
        XCTAssertEqual(provider.histories.count, 8, "three refusals, the fourth done passes")
    }

    /// S762: the cause comes first and the app's note last, and the field closing ends the refusals.
    func testTheRefusalStartsWithTheCauseAndEndsWithTheAppNote() async {
        let screen = FakeScreen()
        screen.tree = "Frontmost app: Calendar\n[1] textfield \"Start\""
        screen.openEditOpen = true
        screen.openEditCause = "The field Starts time (id 1) in Calendar is still being edited, so the change is not saved yet."
        screen.openEditNote = "In an event's popover, Escape closes it."
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { screen.appExists($0) }))
        let provider = FakeProvider([[setValue()], [finished], [finished]])
        agent.makeProvider = { provider }
        agent.confirm = { _ in true }
        _ = await agent.run(transcript: "move the event to 15:00", timing: DesktopTiming())
        XCTAssertEqual(refusalText(provider, history: 2)?.hasPrefix(screen.openEditCause + " " + Self.refusal), true)
        XCTAssertEqual(refusalText(provider, history: 2)?.contains(screen.openEditNote), true, "the app note ends the text")
    }

    func testTypedTextWithoutSubmitCountsAndAsksAboutTheFocusedField() async {
        let (provider, screen, _) = await run([[typeText()], [finished], [finished]])
        XCTAssertEqual(refusalText(provider, history: 2)?.hasPrefix(Self.refusal), true)
        XCTAssertEqual(screen.openEditAsked.first, .some(nil), "no id: the focused field")
    }

    func testASubmittedValueALaterKeyOrAClosedFieldIsNotRefused() async {
        let (submitted, _, _) = await run([[setValue(["submit": true])], [finished]])
        XCTAssertEqual(submitted.histories.count, 2)
        let (typedSubmitted, _, _) = await run([[typeText(["submit": true])], [finished]])
        XCTAssertEqual(typedSubmitted.histories.count, 2)
        // CHANGE59: a key after the edit (Return once) may leave the field open, so the check still asks; a press leaves the edit behind.
        let (keyed, keyedScreen, _) = await run([[setValue()], [key], [finished]], open: false)
        XCTAssertEqual(keyed.histories.count, 3)
        XCTAssertEqual(keyedScreen.openEditAsked.count, 1, "asked after the key")
        let press = DesktopToolCall(name: "press", args: ["id": 2])
        let (pressed, pressedScreen, _) = await run([[setValue()], [press], [finished]])
        XCTAssertEqual(pressed.histories.count, 3, "a press after the edit")
        XCTAssertTrue(pressedScreen.openEditAsked.isEmpty)
        let (closed, screen, _) = await run([[setValue()], [finished]], open: false)
        XCTAssertEqual(closed.histories.count, 2, "the field is gone or skipped")
        XCTAssertEqual(screen.openEditAsked.count, 1)
    }

    func testOtherOutcomesAndNoEditAreNotAsked() async {
        let (none, screen, _) = await run([[key], [finished]])
        XCTAssertEqual(none.histories.count, 2)
        XCTAssertTrue(screen.openEditAsked.isEmpty, "no edit, no question to the screen")
        let failed = DesktopToolCall(name: "done", args: ["summary": "No.", "outcome": "failed", "check": "x"])
        let (other, _, _) = await run([[setValue()], [failed]])
        XCTAssertEqual(other.histories.count, 2, "only outcome done is held back")
    }

    // MARK: CHANGE60: Escape right after an edit

    private var escape: DesktopToolCall { DesktopToolCall(name: "key", args: ["combo": "escape"]) }
    static let escapeRefusal = "You pressed Escape right after your change, and in many apps Escape cancels an edit. Check the value where the app shows it saved; if it shows the old value, make the change again and close the editor the way this app keeps changes."

    /// S768: the field is gone after Escape, so the open-edit check says closed; the key still earns a refusal.
    func testADoneRightAfterAnEditAndEscapeIsRefusedEvenWhenTheFieldIsGone() async {
        let (provider, _, result) = await run([[setValue()], [escape], [finished], [finished]], open: false)
        XCTAssertEqual(refusalText(provider, history: 3)?.hasPrefix(Self.escapeRefusal), true, "\(provider.histories.count)")
        XCTAssertEqual(result.kind, .done, "the second done goes through when the field is closed and Escape is not the last key")
    }

    func testTypedTextThenEscapeCountsTheSameAndSharesTheLimit() async {
        let (provider, _, _) = await run([[typeText()], [escape], [finished]], open: false)
        XCTAssertEqual(refusalText(provider, history: 3)?.hasPrefix(Self.escapeRefusal), true)
        var guardState = DesktopEndGuard()
        for _ in 0..<3 { _ = guardState.checkEscapedEdit(outcome: "done", escapedEdit: true) }
        if case .allow = guardState.checkEscapedEdit(outcome: "done", escapedEdit: true) {} else { XCTFail("three refusals, then it passes") }
    }

    func testEscapeWithoutAnEditOrAnEditBeforeAnotherActionIsNotRefused() async {
        let (plain, _, _) = await run([[escape], [finished]], open: false)
        XCTAssertEqual(plain.histories.count, 2, "no edit before the Escape")
        let press = DesktopToolCall(name: "press", args: ["id": 2])
        let (later, _, _) = await run([[setValue()], [escape], [press], [finished]], open: false)
        XCTAssertEqual(later.histories.count, 4, "a press after the Escape")
        let submitted = DesktopToolCall(name: "set_value", args: ["id": 1, "text": "15:00", "submit": true])
        let (sent, _, _) = await run([[submitted], [escape], [finished]], open: false)
        XCTAssertEqual(sent.histories.count, 3, "a submitted value is not an open edit")
    }

    func testTheEscapeRefusalEndsWithTheAppNote() async {
        let screen = FakeScreen()
        screen.tree = "Frontmost app: Calendar\n[1] textfield \"Start\""
        screen.frontNote = "Press Return twice."
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { screen.appExists($0) }))
        let provider = FakeProvider([[setValue()], [escape], [finished], [finished]])
        agent.makeProvider = { provider }
        agent.confirm = { _ in true }
        _ = await agent.run(transcript: "move the event to 15:00", timing: DesktopTiming())
        XCTAssertEqual(refusalText(provider, history: 3)?.hasPrefix(Self.escapeRefusal + " Press Return twice."), true)
    }
}
