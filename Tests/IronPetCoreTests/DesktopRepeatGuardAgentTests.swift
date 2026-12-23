import XCTest
@testable import IronPetCore

/// Part AW2 against the loop: a drag that had no effect is not made again (S504, S508, S509).
@MainActor
final class DesktopRepeatGuardAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?
    var logged: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func drag(_ fromX: Double = 959, _ toX: Double = 1114) -> DesktopToolCall {
        call("drag", ["from_x": fromX, "from_y": 320, "to_x": toX, "to_y": 320])
    }
    private func results(_ history: [DesktopMessage]) -> [DesktopMessage.Result] {
        history.flatMap { message -> [DesktopMessage.Result] in
            if case .results(let list, _) = message { return list }
            return []
        }
    }

    func testTheSameDragAfterANoEffectDragIsRefusedAndTheModelEditsTheEventInstead() async {
        screen.result = { call in
            call.name == "drag" ? DesktopToolResult(text: "error: " + DesktopDragCheck.noEffectText, isError: true) : DesktopToolResult(text: "ok", how: "fake")
        }
        let open = call("click", ["id": 9, "count": 2]), edit = call("set_value", ["id": 9, "text": "Sunday"])
        provider = FakeProvider([[drag()], [drag()], [open], [edit], [call("done", ["summary": "Moved."])]])
        let result = await agent.run(transcript: "move the Gym event to tomorrow", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.filter { $0.name == "drag" }.count, 1, "the identical drag never ran twice")
        XCTAssertEqual(screen.performed.map(\.name), ["drag", "click", "set_value"])
        let refused = results(provider?.histories.last ?? []).first { $0.call.name == "drag" && $0.outcome.how == "refused" }
        XCTAssertEqual(refused?.outcome.text.hasPrefix("error: " + DesktopRepeatGuard.dragRefusal), true, refused?.outcome.text ?? "")
        XCTAssertTrue(logged.contains { $0.hasPrefix("Refused a repeat of a drag that had no effect (") }, "\(logged)")
    }

    /// Benchmark test 4: the whole-display picture never held still (a clock, other windows), so the repeat of a page down that left a
    /// 30-line list as it was never counted as a miss. A long tree that did not change is enough.
    func testKeysThatLeftALongTreeUnchangedAreRefusedEvenWhenTheDisplayPictureKeptChanging() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] button \"Item \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        let pages = call("key", ["sequence": Array(repeating: "pagedown", count: 20)])
        provider = FakeProvider([[pages], [pages], [pages], [call("done", ["summary": "Could not scroll."])]])
        _ = await agent.run(transcript: "click item 87", timing: DesktopTiming())
        XCTAssertEqual(screen.performed.filter { $0.name == "key" }.count, 2, "the third identical sequence never ran")
        XCTAssertTrue(logged.contains { $0.hasPrefix("Refused a repeat of key presses that had no effect") }, "\(logged)")
    }

    /// Benchmark test 4, round 2 (run a): the model varied the number of page downs (15, 20, 10, 30, 200...) and the scroll area it
    /// pointed at, so no two calls were the same string, no repeat was ever refused and 400 key presses ran. The list stood at Items 20 to 32.
    func testAListThatStaysPutEndsTheTaskWhateverTheCountOfKeysAndTheScrollAreaVary() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] button \"Item \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        var turns: [[DesktopToolCall]] = []
        for index in 0..<14 {
            turns.append([call("scroll", ["direction": "down", "amount": 10 + index]),
                          call("key", ["sequence": Array(repeating: "pagedown", count: [15, 20, 10, 30, 40, 5][index % 6])])])
        }
        turns.append([call("done", ["summary": "Could not find it."])])
        provider = FakeProvider(turns)
        let result = await agent.run(transcript: "click item 87", timing: DesktopTiming())
        if case .noProgress? = result.early {} else { XCTFail("ended as \(result.kind) \(String(describing: result.early)) \(result.summary) \(logged.suffix(6))") }
        XCTAssertLessThanOrEqual(provider?.histories.count ?? 99, 8, "the stop came within a few turns, not after fourteen")
        XCTAssertLessThanOrEqual(screen.performed.filter { $0.name == "key" }.count, 3, "after two misses a page down is refused whatever its count")
    }

    /// Issue 1129: the event was saved and only the check kept failing. With every step done, four acting turns on an unchanged screen end the
    /// request as finished but not checked. With a step still open it stays the no-progress failure.
    func testNoProgressWithEveryStepDoneEndsAsFinishedButNotChecked() async {
        let items = ["Create the event"]
        provider = FakeProvider([[call("steps", ["items": items]), call("scroll", ["direction": "down", "amount": 7])], [call("steps", ["done": [1]]), call("scroll", ["direction": "down", "amount": 14])],
                                 [call("scroll", ["direction": "down", "amount": 21])], [call("scroll", ["direction": "down", "amount": 28])], [call("scroll", ["direction": "down", "amount": 35])], [call("scroll", ["direction": "down", "amount": 42])]])
        let result = await agent.run(transcript: "add the event", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done, "\(result.summary)")
        XCTAssertEqual(result.check, .notRun)
        XCTAssertNil(result.early)
        XCTAssertEqual(screen.performed.count, 4, "the stop came on the fourth acting turn")
        let outcome = DesktopRequestOutcome(result: result, targetName: "Ghost")
        XCTAssertEqual(outcome?.reason, .done(.done))
        let notice = DesktopEndNotice.make(reason: .done(.done), check: result.check, summary: result.summary)
        XCTAssertTrue(notice.text.hasPrefix("Finished, but I could not check the result on screen."), notice.text)
        XCTAssertTrue(notice.text.contains("4 actions in a row left the screen unchanged"), notice.text)
    }

    func testNoProgressWithAStepOpenStaysTheNoProgressFailure() async {
        provider = FakeProvider([[call("steps", ["items": ["Create the event", "Invite Sam"]]), call("scroll", ["direction": "down", "amount": 7])],
                                 [call("steps", ["done": [1]]), call("scroll", ["direction": "down", "amount": 14])], [call("scroll", ["direction": "down", "amount": 21])], [call("scroll", ["direction": "down", "amount": 28])], [call("scroll", ["direction": "down", "amount": 35])]])
        let result = await agent.run(transcript: "add the event", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        if case .noProgress(let why)? = result.early { XCTAssertEqual(why, "4 actions in a row left the screen unchanged") } else { XCTFail("\(String(describing: result.early))") }
        XCTAssertTrue(result.summary.contains("Left: Invite Sam"), result.summary)
    }

    /// CHANGE57, round 11 test 17: a canvas game has a long tree that never changes while its board moves with every key. The front window
    /// differs after each turn, so six turns of the same key sequence run on and nothing is refused or stopped.
    func testAGameWhoseWindowMovesIsNotAStuckListWhateverItsTreeSays() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] link \"Ad \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        screen.windowChange = true
        let moves = call("key", ["sequence": ["left", "left", "space"]])
        provider = FakeProvider(Array(repeating: [moves], count: 7) + [[call("done", ["summary": "Played."])]])
        let result = await agent.run(transcript: "play until game over", timing: DesktopTiming())
        XCTAssertEqual(screen.performed.filter { $0.name == "key" }.count, 7, "no repeat was refused: \(logged.suffix(4))")
        XCTAssertNil(result.early, "no stop for no progress: \(String(describing: result.early))")
    }

    /// CHANGE57, round 5 test 4: the same long tree and the same window after each turn is a list that did not move, however the rest of
    /// the display changes.
    func testAListWhoseWindowStaysPutIsAMissEvenWhenTheDisplayChanges() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] button \"Item \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        screen.windowChange = false
        let pages = call("key", ["sequence": Array(repeating: "pagedown", count: 20)])
        provider = FakeProvider([[pages], [pages], [pages], [call("done", ["summary": "Could not scroll."])]])
        _ = await agent.run(transcript: "click item 87", timing: DesktopTiming())
        XCTAssertEqual(screen.performed.filter { $0.name == "key" }.count, 2, "the third identical sequence never ran")
    }

    func testAKeyTurnWritesWhatTheRepeatGuardSawToTheHelperLog() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] button \"Item \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        provider = FakeProvider([[call("key", ["combo": "pagedown"])], [call("done", ["summary": "x"])]])
        _ = await agent.run(transcript: "click item 87", timing: DesktopTiming())
        XCTAssertTrue(logged.contains { $0.hasPrefix("Keys and scrolls: picture changed, tree same (30 lines)") }, "\(logged.map { $0.prefix(80) })")
        XCTAssertEqual(DesktopAgent.keyTurnLine(pictureChanged: nil, before: "a\nb", after: "a\nc"), "Keys and scrolls: no picture compared, tree differs at line 2 of 2: \"b\" became \"c\"")
    }

    /// Benchmark test 4, round 4 (log lines of 6667cfe0): every `scroll` the model sent came back as an error, "the page did not scroll. The
    /// wheel and Page Down both left the view as it was" (the 364 `key pagedown` rows are the tool's own fallback). An error is not an acting
    /// call, so neither the repeat guard nor the no-progress stop ever saw a miss, and the model varied the amount and the area.
    func testAScrollThatFailedBecauseTheViewDidNotMoveIsAMissWhateverItsAmountAndArea() async {
        screen.treeOverride = DesktopTree(text: (1...30).map { "[\($0)] button \"Item \($0)\" 10,\($0)" }.joined(separator: "\n"), count: 30)
        let a = DesktopPixelPrint(width: 1, height: 1, cells: [1]), b = DesktopPixelPrint(width: 1, height: 1, cells: [9])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: a, last: b, elapsed: 0.5)
        screen.result = { call in
            call.name == "scroll" ? DesktopToolResult(text: "error: the page did not scroll. The wheel and Page Down both left the view as it was (no content change, already at the end?).", isError: true) : DesktopToolResult(text: "ok", how: "fake")
        }
        var turns: [[DesktopToolCall]] = (0..<12).map { index in [call("scroll", ["direction": "down", "amount": 10 + index])] }
        turns.append([call("done", ["summary": "Could not find it."])])
        provider = FakeProvider(turns)
        let result = await agent.run(transcript: "click item 87", timing: DesktopTiming())
        XCTAssertLessThanOrEqual(screen.performed.filter { $0.name == "scroll" }.count, 2, "the second scroll down is refused whatever its amount: \(result.kind) \(String(describing: result.early)) turns \(provider?.histories.count ?? 0)")
        if case .noProgress? = result.early {} else { XCTAssertLessThanOrEqual(provider?.histories.count ?? 99, 8, "stopped early: \(result.kind) \(logged.suffix(3))") }
        XCTAssertTrue(logged.contains { $0.hasPrefix("Refused a repeat of a scroll") }, "\(logged.map { $0.prefix(90) })")
    }

    func testADragWithOtherPointsRunsAfterANoEffectDrag() async {
        screen.result = { call in
            call.name == "drag" ? DesktopToolResult(text: "error: " + DesktopDragCheck.noEffectText, isError: true) : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[drag()], [drag(959, 1300)], [call("done", ["summary": "Tried."])]])
        _ = await agent.run(transcript: "move the Gym event to tomorrow", timing: DesktopTiming())
        XCTAssertEqual(screen.performed.filter { $0.name == "drag" }.count, 2)
    }

    func testTheRepeatGuardRefusesBeforeTheNoProgressStopCouldEndTheTask() async {
        screen.result = { call in
            call.name == "drag" ? DesktopToolResult(text: "error: " + DesktopDragCheck.noEffectText, isError: true) : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[drag()], [drag()], [call("done", ["summary": "Could not move it."])]])
        let result = await agent.run(transcript: "move the Gym event to tomorrow", timing: DesktopTiming())
        XCTAssertEqual(screen.performed.filter { $0.name == "drag" }.count, 1)
        XCTAssertEqual(result.kind, .done, "the task ends by its own done, not by the no-progress stop")
    }
}

/// The guard on its own (S504 to S506). Plain XCTestCase: the tests need no main actor.
final class DesktopRepeatGuardTests: XCTestCase {
    private func drag(_ fx: Double, _ fy: Double, _ tx: Double, _ ty: Double) -> DesktopToolCall {
        DesktopToolCall(name: "drag", args: ["from_x": fx, "from_y": fy, "to_x": tx, "to_y": ty])
    }
    private func click(_ x: Double, _ y: Double) -> DesktopToolCall { DesktopToolCall(name: "click_at", args: ["x": x, "y": y]) }

    func testADragWithTheSamePointsWithinEightPixelsIsRefusedAfterNoEffect() {
        var guardrail = DesktopRepeatGuard()
        XCTAssertNil(guardrail.check(drag(959, 320, 1114, 320)))
        guardrail.noteNoEffect(drag(959, 320, 1114, 320))
        XCTAssertEqual(guardrail.check(drag(959, 320, 1114, 320)), DesktopRepeatGuard.dragRefusal)
        XCTAssertEqual(guardrail.check(drag(965, 326, 1108, 313)), DesktopRepeatGuard.dragRefusal, "within 8 px at both ends")
        XCTAssertNil(guardrail.check(drag(969, 320, 1114, 320)), "9 px away at the start is another drag")
        XCTAssertNil(guardrail.check(drag(959, 320, 1300, 320)))
    }

    /// S524: two freehand paths are the same drag only when every point is within 8 px.
    func testTwoPathsAreTheSameDragOnlyWhenEveryPointIsClose() {
        func path(_ points: [[Double]]) -> DesktopToolCall {
            DesktopToolCall(name: "drag", args: ["from_x": 10, "from_y": 10, "to_x": 90, "to_y": 10, "path": points])
        }
        var guardrail = DesktopRepeatGuard()
        guardrail.noteNoEffect(path([[30, 30], [50, 40], [70, 30]]))
        XCTAssertEqual(guardrail.check(path([[33, 28], [50, 44], [66, 30]])), DesktopRepeatGuard.dragRefusal)
        XCTAssertNil(guardrail.check(path([[30, 30], [50, 60], [70, 30]])), "one point 20 px away is another drag")
        XCTAssertNil(guardrail.check(path([[30, 30], [70, 30]])), "another number of points is another drag")
        XCTAssertNil(guardrail.check(DesktopToolCall(name: "drag", args: ["from_x": 10, "from_y": 10, "to_x": 90, "to_y": 10])), "a straight drag is another drag")
    }

    /// Bench test 3: Edit > Mark Done pressed ten times in one request, because a menu command shows nothing on screen.
    func testAMenuCommandPressedOnceIsRefusedUntilTheUserSpeaks() {
        var guardrail = DesktopRepeatGuard()
        XCTAssertEqual(DesktopRepeatGuard.menuItemName(inElement: "menuitem \"Mark Done\""), "Mark Done")
        XCTAssertNil(DesktopRepeatGuard.menuItemName(inElement: "button \"Mark Done\""))
        XCTAssertNil(DesktopRepeatGuard.menuItemName(inElement: "none found under the point"))
        XCTAssertNil(guardrail.check(click(500, 90)))
        guardrail.noteMenuCommand(click(500, 90), name: "Mark Done")
        guardrail.screenChanged()  // opening the menu again changes the screen: the refusal stays
        XCTAssertEqual(guardrail.check(click(503, 92)), DesktopRepeatGuard.menuRefusal)
        let press = DesktopToolCall(name: "press", args: ["id": 12])
        XCTAssertEqual(guardrail.check(press, label: "Mark Done"), DesktopRepeatGuard.menuRefusal, "the same item by id")
        XCTAssertNil(guardrail.check(click(500, 140)), "another place is another item")
        XCTAssertNil(guardrail.check(press, label: "Mark Undone"), "a different menu item")
        XCTAssertNil(guardrail.check(press, label: "Step 1"), "a button may repeat (bench test 25)")
        XCTAssertTrue(DesktopRepeatGuard.menuRefusal.contains("went through"))
        XCTAssertTrue(DesktopRepeatGuard.menuRefusal.contains("often show no change"))
        XCTAssertTrue(DesktopRepeatGuard.menuRefusal.contains("Call done"))
        guardrail.userSpoke()
        XCTAssertNil(guardrail.check(click(500, 90)))
        XCTAssertNil(guardrail.check(press, label: "Mark Done"))
    }

    func testAMenuPressByIdIsRememberedByName() {
        var guardrail = DesktopRepeatGuard()
        let press = DesktopToolCall(name: "press", args: ["id": 7])
        guardrail.noteMenuCommand(press, name: "Mark Done")
        XCTAssertEqual(guardrail.check(DesktopToolCall(name: "press", args: ["id": 31]), label: "Mark Done"), DesktopRepeatGuard.menuRefusal, "ids change on every read")
        XCTAssertNil(guardrail.check(click(500, 90)), "a press by id has no point")
    }

    func testAClickAtTheSamePointIsRefusedAfterAClickWithNoEffect() {
        var guardrail = DesktopRepeatGuard()
        guardrail.noteNoEffect(click(100, 200))
        XCTAssertEqual(guardrail.check(click(104, 197)), DesktopRepeatGuard.clickRefusal)
        XCTAssertNil(guardrail.check(click(300, 200)))
        XCTAssertNil(guardrail.check(drag(100, 200, 100, 200)), "a click does not refuse a drag")
    }

    /// Found by the benchmark (test 4): fourteen steps in a row pressed page down twenty times, and the list never moved.
    func testAKeyOrAScrollThatChangedNothingIsRefusedWhenRepeatedUnchanged() {
        func keys(_ combos: [String]) -> DesktopToolCall { DesktopToolCall(name: "key", args: ["sequence": combos]) }
        let pages = Array(repeating: "pagedown", count: 20)
        var guardrail = DesktopRepeatGuard()
        XCTAssertNil(guardrail.check(keys(pages)))
        guardrail.noteNoEffect(keys(pages))
        XCTAssertNil(guardrail.check(keys(pages)), "one miss is allowed: a game may repeat a move (S579)")
        guardrail.noteNoEffect(keys(pages))
        XCTAssertEqual(guardrail.check(keys(pages)), DesktopRepeatGuard.keyRefusal)
        XCTAssertNil(guardrail.check(keys(["pageup"])), "another key is another call")
        XCTAssertEqual(guardrail.check(keys(Array(repeating: "pagedown", count: 10))), DesktopRepeatGuard.keyRefusal, "another count of the same key is the same call (bench test 4, run a)")
        XCTAssertEqual(guardrail.check(DesktopToolCall(name: "key", args: ["combo": "pagedown", "sequence": pages])), DesktopRepeatGuard.keyRefusal)
        let scroll = DesktopToolCall(name: "scroll", args: ["direction": "down", "amount": 20])
        guardrail.noteNoEffect(scroll)
        XCTAssertEqual(guardrail.check(DesktopToolCall(name: "scroll", args: ["direction": "down", "amount": 20])), DesktopRepeatGuard.scrollRefusal)
        XCTAssertNil(guardrail.check(DesktopToolCall(name: "scroll", args: ["direction": "up", "amount": 20])))
        XCTAssertNil(guardrail.check(DesktopToolCall(name: "scroll", args: ["direction": "down", "amount": 20, "id": 3])), "another scroll area")
        XCTAssertEqual(guardrail.check(DesktopToolCall(name: "scroll", args: ["direction": "down", "amount": 6])), DesktopRepeatGuard.scrollRefusal, "another amount is the same miss")
        guardrail.screenChanged()
        XCTAssertNil(guardrail.check(keys(pages)))
        XCTAssertNil(guardrail.check(scroll))
    }

    func testTheSameKeyIsTheSameWhateverHowManyTimesItIsPressed() {
        func key(_ args: [String: Any]) -> DesktopToolCall { DesktopToolCall(name: "key", args: args) }
        var guardrail = DesktopRepeatGuard()
        guardrail.noteNoEffect(key(["sequence": Array(repeating: "pagedown", count: 15)]))
        guardrail.noteNoEffect(key(["sequence": Array(repeating: "PageDown", count: 20)]))
        XCTAssertNotNil(guardrail.check(key(["combo": "pagedown"])))
        XCTAssertNotNil(guardrail.check(key(["sequence": Array(repeating: "pagedown", count: 3)])))
        // A different key, or the same keys in another order, is another move.
        XCTAssertNil(guardrail.check(key(["sequence": ["pagedown", "up"]])))
        XCTAssertNil(guardrail.check(key(["combo": "pageup"])))
    }

    func testTheUserSpeakingOrTheScreenChangingLiftsTheGuard() {
        var guardrail = DesktopRepeatGuard()
        guardrail.noteNoEffect(drag(1, 2, 3, 4))
        guardrail.userSpoke()
        XCTAssertNil(guardrail.check(drag(1, 2, 3, 4)))
        guardrail.noteNoEffect(drag(1, 2, 3, 4))
        guardrail.screenChanged()
        XCTAssertNil(guardrail.check(drag(1, 2, 3, 4)))
    }

    func testTheWordsOfS505ToS507() {
        XCTAssertEqual(DesktopRepeatGuard.dragRefusal, "The same drag already had no effect. Do not repeat it: try another way, such as opening the item and changing it in its editor, an element action or a menu, or tell the user you could not.")
        XCTAssertEqual(DesktopDragCheck.noEffectText, "drag had no effect: nothing moved at the start or the end point. Do not repeat this drag; try another way or tell the user it did not work.")
        XCTAssertEqual(DesktopRepeatGuard.logLine(for: drag(2577, 860, 2983, 860)), "Refused a repeat of a drag that had no effect (2577,860 to 2983,860)")
        XCTAssertTrue(DesktopAgentPrompt.system.contains("- When a drag has no effect, do not repeat it. Try another way: open the item (double-click it) and change it in its editor, for example a calendar event's date and time in its details, or use a menu or an element action. If none works, tell the user you could not move it."))
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("A drag that had no effect is not repeated by the helper; it opens the item and edits it, or says it could not."))
    }
}

/// S717: a permission prompt is the user's decision, in the helper's prompt and in the skill, word for word.
final class DesktopPermissionPromptRuleTests: XCTestCase {
    static let rule = "- A permission prompt (an app or macOS asking for access to files, the camera, the microphone, contacts, location or similar) is the user's decision. Never press Allow or Don't Allow. Ask the user to answer it: end with done, outcome partial, and a blocker of kind needs_user whose reason names the app and what it asks for. Go on with the task when they say so."

    // S728 to S731: two rules from bench tests 4 and 9, word for word in the prompt and in short in the skill.
    static let listRule = "- A list or page shows only some of its rows. Before you say an item is not there, scroll until the list stops moving, or use its search field."
    static let savedRule = "- After you change a value, check it where the app shows the saved result (the item itself, after its editor or field is closed), not in the field you typed in. If it still shows the old value, it was not saved: press Return or click outside the field, then check again."

    // S732: slowness on a long list is a product problem, so the prompt names the fast routes.
    static let farRowRule = "- To reach a row far down a long list, use its search field if it has one; else press End or Home, or send many page keys in one key call with sequence, then read the rows. Do not page one screen per turn."

    // S733 to S737: a move of an event changed its end time in bench test 9.
    static let onlyAskedRule = "- Change only what the user asked for. When you move an event or item to a new time, keep its length unless the user says otherwise."

    // S738 to S743: round 6 test 9 set three date fields and the end came out as 20:00.
    static let moveEventRule = "- To move an event, change only its start; the app moves the end with it. Then read the start and the end back from the event, and fix the end last only if it is wrong."

    func testThePromptCarriesTheMoveAnEventRuleAndTheSkillInShort() {
        for effort in [false, true] { XCTAssertTrue(DesktopAgentPrompt.system(effort: effort).contains(Self.moveEventRule), "effort \(effort)") }
        let skill = BundledSkills.named("ironpet-desktop")?.content ?? ""
        XCTAssertTrue(skill.contains("change only its start"))
    }

    func testThePromptCarriesTheChangeOnlyWhatWasAskedRuleAndTheSkillInShort() {
        for effort in [false, true] { XCTAssertTrue(DesktopAgentPrompt.system(effort: effort).contains(Self.onlyAskedRule), "effort \(effort)") }
        let skill = BundledSkills.named("ironpet-desktop")?.content ?? ""
        XCTAssertTrue(skill.contains("keep its length unless the user says otherwise"))
    }

    func testThePromptCarriesTheFarRowRuleAfterTheListRuleAndTheSkillInShort() {
        for effort in [false, true] {
            let prompt = DesktopAgentPrompt.system(effort: effort)
            XCTAssertTrue(prompt.contains(Self.farRowRule), "far row rule, effort \(effort)")
            if let list = prompt.range(of: Self.listRule)?.upperBound, let far = prompt.range(of: Self.farRowRule)?.lowerBound {
                XCTAssertTrue(far >= list, "next to the list rule")
            }
        }
        let skill = BundledSkills.named("ironpet-desktop")?.content ?? ""
        XCTAssertTrue(skill.contains("press End or Home"), "the skill's short rule")
    }

    func testThePromptCarriesTheListAndSavedValueRulesAndTheSkillCarriesThemInShort() {
        for effort in [false, true] {
            let prompt = DesktopAgentPrompt.system(effort: effort)
            XCTAssertTrue(prompt.contains(Self.listRule), "list rule, effort \(effort)")
            XCTAssertTrue(prompt.contains(Self.savedRule), "saved rule, effort \(effort)")
            let standing = prompt.range(of: "- There is one standing task")?.lowerBound
            let list = prompt.range(of: Self.listRule)?.lowerBound
            XCTAssertNotNil(standing)
            XCTAssertNotNil(list)
            if let standing, let list { XCTAssertTrue(list > standing, "next to the standing-task line") }
        }
        let skill = BundledSkills.named("ironpet-desktop")?.content ?? ""
        XCTAssertTrue(skill.contains("scroll until the list stops moving"), "the skill's short list rule")
        XCTAssertTrue(skill.contains("not in the field you typed in"), "the skill's short saved-value rule")
    }

    func testTheSystemPromptAndTheSkillCarryTheRule() {
        XCTAssertTrue(DesktopAgentPrompt.system(effort: false).contains(Self.rule))
        XCTAssertTrue(DesktopAgentPrompt.system(effort: true).contains(Self.rule))
        XCTAssertTrue(BundledSkills.named("ironpet-desktop")?.content.contains(Self.rule) == true)
    }
}
