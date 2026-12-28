import XCTest
@testable import IronPetCore

/// A desktop that records what the loop did to it.
@MainActor
final class FakeScreen: DesktopScreen {
    var unavailable: String?
    /// The scroll areas of the front window and whether text went into a search field (CHANGE54).
    var scrollAreas: [DesktopEndGuard.ScrollArea] = []
    var typedIntoSearch = false
    /// CHANGE55: whether the field the last edit went into is still on screen and may hold an uncommitted value, and what the agent asked.
    var windowChange: Bool?
    func windowChanged(first: DesktopPixelPrint?, last: DesktopPixelPrint?) async -> Bool? { windowChange }
    /// The front window the `draw` tool's marks watch.
    var frontProbe: DesktopFrontProbe?
    func frontWindowProbe() async -> DesktopFrontProbe? { frontProbe }
    var openEditOpen = false
    var openEditAsked: [Int?] = []
    var openEditCause = ""
    var openEditNote = ""
    var frontNote = ""
    func frontAppNote() async -> String { frontNote }
    func openEditStillOpen(id: Int?) async -> Bool { openEditAsked.append(id); return openEditOpen }
    func scrollAreaStates() async -> [DesktopEndGuard.ScrollArea] { scrollAreas }
    var apps: Set<String> = ["safari"]
    var tree = "Frontmost app: Chrome\n[1] button \"Submit review\"\n[2] button \"Cancel\"\n[3] passwordfield"
    var labels: [Int: String] = [1: "Submit review", 2: "Cancel"]
    var secure: Set<Int> = [3]
    var frames: [Int: DesktopRect] = [:]
    /// What the page shows for a button that pays, by element id.
    var payments: [Int: DesktopPayment] = [:]
    var performed: [DesktopToolCall] = []
    var reads = 0
    var resets = 0
    /// Runs inside `perform`, so a test can press a key while an action is under way.
    var during: ((DesktopToolCall) -> Void)?
    /// A scroll answers as the real screen does when its view probe saw the content move.
    var result: (DesktopToolCall) -> DesktopToolResult = { call in
        var result = DesktopToolResult(text: "ok", how: "fake")
        result.contentMoved = call.name == "scroll"
        return result
    }
    var events: Events?
    /// A question the screen's own rules raise while it performs a call, such as a key that quits an app.
    var screenAsks: String?

    final class Events { var list: [String] = [] }

    func appExists(_ name: String) -> Bool { apps.contains(name.lowercased()) }
    func reset() { resets += 1 }
    /// How often a redirect asked for the working region to go (part AY).
    var regionClears = 0
    func clearWorkingRegion() { regionClears += 1 }
    var mouseTaken = 0
    func userTookMouse() { mouseTaken += 1 }
    /// Replaces the tree, for a window the privacy rules refuse.
    var treeOverride: DesktopTree?
    /// Part AM: a hook that replaces a read, a settle, a screen block or a front state, so a test can make one never return.
    var treeHook: (() async -> DesktopTree)?
    var settleHook: (() async -> DesktopSettle.Result)?
    var frontStateHook: (() async -> DesktopStepChange.State)?
    var screenBlockHook: (() async -> DesktopScreenBlock)?
    var performHook: ((DesktopToolCall) async -> Void)?
    func readTree() async -> DesktopTree {
        reads += 1
        if let treeHook { return await treeHook() }
        return treeOverride ?? DesktopTree(text: tree, count: 3)
    }
    /// What a handed-over request carries, and what it asked for.
    var handover: DesktopHandoverContext?
    var handoverAsked: [DesktopHandoverWith] = []
    func handoverContext(with: DesktopHandoverWith) async -> DesktopHandoverContext? { handoverAsked.append(with); return handover }
    var recordingCancels = 0
    func cancelRecording() { recordingCancels += 1 }
    /// What each change read returns, in order. The last one repeats.
    var changeReads: [DesktopChangeSnapshot?] = []
    var changeReadCount = 0
    var onChangeRead: (() -> Void)?
    func readChange() async -> DesktopChangeSnapshot? {
        defer { changeReadCount += 1 }
        onChangeRead?()
        guard !changeReads.isEmpty else { return nil }
        return changeReads[min(changeReadCount, changeReads.count - 1)]
    }
    /// What the settle after a turn returns, how often it ran, and the screens the loop took.
    var settleResult = DesktopSettle.Result(outcome: .noSource, first: nil, last: nil, elapsed: 0)
    var settles = 0
    var screenBlocks: [DesktopSettle.Outcome?] = []
    var picture: DesktopPicture?
    /// The image limit and the tiles setting the loop set before each screen (part AZ).
    var pictureLimits: [(limit: DesktopImageLimit, tiles: Bool)] = []
    func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) { pictureLimits.append((limit, tiles)) }
    var state = DesktopStepChange.State(app: "Chrome", window: "Reviews", lines: [])
    func settle(stopped: @escaping () -> Bool) async -> DesktopSettle.Result {
        settles += 1
        events?.list.append("settle")
        if let settleHook { return await settleHook() }
        return settleResult
    }
    func screenBlock(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock {
        screenBlocks.append(after)
        events?.list.append("screen")
        if let screenBlockHook { return await screenBlockHook() }
        return DesktopScreenBlock(text: (after == nil ? "Screen:\n" : "New screen:\n") + tree.shown, picture: picture)
    }
    func frontState(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State {
        if let frontStateHook { return await frontStateHook() }
        var out = state
        out.lines = tree.shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        out.print = print
        return out
    }
    func target(of call: DesktopToolCall) async -> DesktopTarget {
        let id = call.elementID ?? 0
        var target = DesktopTarget(point: frames[id]?.center ?? DesktopPoint(x: 10, y: 20), label: labels[id] ?? "", secure: secure.contains(id), frame: frames[id])
        target.payment = payments[id]
        return target
    }

    func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        events?.list.append("perform \(call.name)")
        performed.append(call)
        during?(call)
        if let performHook { await performHook(call) }
        if let question = screenAsks, !(await ask(question)) {
            return DesktopToolResult(text: "error: the user declined", isError: true, declined: true)
        }
        return result(call)
    }
}

/// A model that plays a script: one list of calls per turn. Each call goes through `run` the way a streamed one does.
final class FakeProvider: DesktopModelProvider, @unchecked Sendable {
    var name = "Fake model"
    var script: [[DesktopToolCall]]
    private(set) var histories: [[DesktopMessage]] = []
    /// The screen block each request carried.
    private(set) var screens: [DesktopScreenBlock] = []

    init(_ script: [[DesktopToolCall]]) { self.script = script }

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let index = histories.count
        histories.append(history)
        screens.append(screen)
        var calls = index < script.count ? script[index] : []
        for number in calls.indices {
            calls[number].id = "turn\(index)-\(number)"
            _ = await run(calls[number])
        }
        return DesktopTurn(text: calls.isEmpty ? "Nothing to do." : "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: calls.isEmpty ? nil : 0.02, total: 0.03)
    }
}

@MainActor
final class DesktopAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?
    var logged: [String] = []
    var stepLines: [String] = []
    var markers: [DesktopPoint?] = []
    var questions: [String] = []
    var answers: [Bool] = []
    var events = FakeScreen.Events()

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        screen.events = events
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in if $0.hasPrefix("Step ") { stepLines.append($0) } else { logged.append($0) } }
        agent.showMarker = { [unowned self] point in markers.append(point); if point != nil { events.list.append("marker") } }
        agent.confirm = { [unowned self] question in
            questions.append(question)
            events.list.append("ask")
            return answers.isEmpty ? false : answers.removeFirst()
        }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done(_ summary: String = "Finished.") -> DesktopToolCall { call("done", ["summary": summary]) }

    private func run(_ text: String) async -> DesktopAgentResult {
        await agent.run(transcript: text, timing: DesktopTiming())
    }

    // MARK: Fast path (S1, S5)

    func testScrollDownRunsWithNoModelCallAndLogsATable() async {
        agent.makeProvider = { XCTFail("the fast path must not ask for a model"); return nil }
        let result = await run("scroll down")
        var expected = DesktopAgentResult(kind: .done, path: "fast path, no model call", summary: "Scrolled down.", actions: ["scroll"])
        expected.check = .passed
        XCTAssertEqual(result, expected)
        XCTAssertEqual(screen.performed.map(\.name), ["scroll"])
        XCTAssertEqual(screen.reads, 2, "the check reads the screen before and after, and no model is asked")
        let table = try? XCTUnwrap(logged.first)
        XCTAssertEqual(logged.count, 1)
        for expected in ["fast path, no model call", "action scroll", "fake", "total (from shortcut)"] {
            XCTAssertTrue(table?.contains(expected) ?? false, "\(expected) in \(table ?? "")")
        }
    }

    func testAgainRepeatsTheLastFastPathCalls() async {
        _ = await run("new tab")
        let again = await run("again")
        XCTAssertEqual(screen.performed.map(\.name), ["key", "key"])
        XCTAssertEqual(again.path, "fast path (again)")
    }

    func testNoiseIsIgnored() async {
        let result = await run("Thank you.")
        XCTAssertEqual(result.kind, .ignored)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testAMissingAccessibilityGrantFailsBeforeAnythingRuns() async {
        screen.unavailable = "ironpet has no Accessibility access."
        let result = await run("scroll down")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, "ironpet has no Accessibility access.")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testAMissingKeySaysSoAndPointsToSettings() async {
        agent.makeProvider = { nil }
        let result = await run("approve this PR")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, agent.missingKey)
        XCTAssertTrue(agent.missingKey.contains("Settings"))
        XCTAssertEqual(screen.reads, 0)
    }

    // MARK: Model path

    /// Part R: one step line per model turn goes to the log and to the request's activity entry, in order.
    func testEveryModelTurnWritesOneStepLineToTheLogAndTheActivity() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Cancelled the dialog.")]])
        _ = await run("close the dialog")
        XCTAssertEqual(stepLines.count, 2, "two model turns, two lines: \(stepLines)")
        XCTAssertTrue(stepLines[0].hasPrefix("Step 1: first byte not reported, first token not reported, stream not reported, model "), stepLines[0])
        XCTAssertTrue(stepLines[1].hasPrefix("Step 2: "), stepLines[1])
        XCTAssertTrue(stepLines[0].hasSuffix("tokens not reported"), "the fake provider reports no tokens: \(stepLines[0])")
        let steps = agent.activity.entries(at: Date()).first?.steps.map(\.line)
        XCTAssertEqual(steps, stepLines, "the Helper log has the same lines")
        XCTAssertFalse(stepLines.joined().contains("close the dialog"), "no words in the step lines")
    }

    func testEachCallRunsAsItArrivesAndTheNextTurnSeesTheNewScreen() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Cancelled the dialog.")]])
        let result = await run("close the dialog")
        XCTAssertEqual(result, DesktopAgentResult(kind: .done, path: "Fake model", summary: "Cancelled the dialog.", actions: ["press"]))
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
        guard let second = provider?.histories.last, second.count == 3 else { return XCTFail("history is \(String(describing: provider?.histories.last))") }
        guard case .user(let first) = second[0] else { return XCTFail("first message is the request") }
        XCTAssertTrue(first.contains("Request: close the dialog"), first)
        XCTAssertTrue(provider?.screens.first?.text.contains("Submit review") == true, "the first tree is the first screen block")
        guard case .assistant(_, let calls, _) = second[1], case .results(let results, _) = second[2] else { return XCTFail("shape") }
        XCTAssertEqual(calls.map(\.name), ["press"])
        XCTAssertEqual(results.map(\.call.id), ["turn0-0"])
        XCTAssertTrue(provider?.screens.last?.text.contains("Frontmost app") == true)
        let table = logged.first ?? ""
        for expected in ["tree read", "model → 1st action (turn 1)", "action press", "model turn 1 headers", "total (from shortcut)", "Fake model"] {
            XCTAssertTrue(table.contains(expected), "\(expected) in \(table)")
        }
    }

    // S133: five acting turns. The stored history is text and append-only, and the screen goes with each request separately.
    func testTheStoredHistoryIsTextAndAppendOnlyAndTheScreenIsPassedSeparately() async {
        provider = FakeProvider([[call("press", ["id": 2])], [call("scroll", ["direction": "down"])], [call("press", ["id": 2])], [call("scroll", ["direction": "up"])],
                                 [call("press", ["id": 2])], [done("Finished.")]])
        var n = 0
        screen.during = { [unowned self] _ in n += 1; screen.tree = screen.tree + "\nline \(n)" }
        screen.result = { call in call.name == "screenshot" ? DesktopToolResult(text: "shot", image: Data([1])) : DesktopToolResult(text: "ok") }
        _ = await run("press it five times")
        let histories = provider?.histories ?? []
        XCTAssertGreaterThanOrEqual(histories.count, 6)
        func text(_ message: DesktopMessage) -> String {
            switch message {
            case .user(let text): return text
            case .assistant(let text, let calls, _): return text + calls.map { $0.id + $0.name }.joined()
            case .results(let list, let note): return list.map { $0.call.id + $0.outcome.text }.joined() + note
            }
        }
        for (index, history) in histories.enumerated() {
            let joined = history.map(text).joined(separator: "\n")
            XCTAssertFalse(joined.contains("New screen"), "request \(index)")
            XCTAssertFalse(joined.contains("Screen:"), "request \(index)")
            for message in history { if case .results(let list, _) = message { XCTAssertTrue(list.allSatisfy { $0.outcome.image == nil }) } }
            if index > 0 {
                let before = histories[index - 1].map(text)
                XCTAssertEqual(Array(history.map(text).prefix(before.count)), before, "request \(index) starts with request \(index - 1)")
            }
        }
        XCTAssertEqual(provider?.screens.count, histories.count)
        XCTAssertTrue(provider?.screens.allSatisfy { !$0.text.isEmpty } == true)
    }

    func testCallsAfterDoneAreSkipped() async {
        // The first done is held once so the model can check the press; the calls after it in its turn are skipped.
        provider = FakeProvider([[call("press", ["id": 2]), done(), call("press", ["id": 2])], [done()]])
        let result = await run("close it")
        XCTAssertEqual(result.summary, "Finished.")
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testAMalformedCallIsAnErrorTheModelSees() async {
        var broken = call("press")
        broken.malformed = true
        provider = FakeProvider([[broken], [done()]])
        _ = await run("press it")
        XCTAssertTrue(screen.performed.isEmpty)
        guard case .results(let results, _)? = provider?.histories.last?.last else { return XCTFail("no results") }
        XCTAssertTrue(results[0].outcome.isError)
    }

    /// S158: no turn limit. Each turn scrolls by another amount and the tree changes, so the progress check never stops it.
    func testTheLoopHasNoTurnLimit() async {
        provider = FakeProvider((0..<500).map { [call("scroll", ["direction": "down", "amount": Double($0 + 1)])] } + [[done()]])
        var scrolls = 0
        screen.during = { [unowned self] _ in scrolls += 1; screen.tree = "Frontmost app: Chrome\n[1] button \"Submit review\"\nscrolled \(scrolls)" }
        let result = await run("loop for a long time")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider?.histories.count, 501, "the request was still running at turn 500")
    }

    // MARK: Confirmation (S2)

    func testAButtonThatSubmitsShowsTheMarkerThenAsksThenRunsOnlyAfterYes() async {
        provider = FakeProvider([[call("press", ["id": 1])], [done("Submitted.")]])
        answers = [true]
        let result = await run("submit the review")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(events.list.filter { $0 != "screen" && $0 != "settle" }, ["marker", "ask", "perform press"], "the marker comes first, the action only after the answer")
        XCTAssertEqual(questions, ["Press \"Submit review\"?"])
        XCTAssertTrue(logged[0].contains("confirm"))
    }

    func testANoCancelsTheRequestAndTheActionNeverRuns() async {
        provider = FakeProvider([[call("press", ["id": 1])], [call("press", ["id": 2])], [done()]])
        answers = [false]
        let result = await run("submit the review")
        XCTAssertEqual(result.kind, .declined)
        XCTAssertTrue(screen.performed.isEmpty, "the action ran: \(screen.performed.map(\.name))")
        XCTAssertEqual(provider?.histories.count, 1, "no second turn after a no")
        XCTAssertTrue(logged[0].contains("declined"))
    }

    func testSilenceIsANo() async {
        provider = FakeProvider([[call("press", ["id": 1])]])
        answers = []
        let result = await run("submit the review")
        XCTAssertEqual(result.kind, .declined)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testTheModelsFlagAsksEvenForAnInnocentButton() async {
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        answers = [true]
        _ = await run("cancel it")
        XCTAssertEqual(questions.count, 1)
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testTypingIntoAPasswordFieldAsksFirst() async {
        provider = FakeProvider([[call("set_value", ["id": 3, "text": "hunter2"])]])
        answers = [false]
        let result = await run("log in")
        XCTAssertEqual(questions, ["Type into a password field?"])
        XCTAssertEqual(result.kind, .declined)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testNothingIsAskedForAnOrdinaryButton() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        _ = await run("cancel")
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testAQuestionTheScreenAsksGoesThroughTheSamePillAndANoCancels() async {
        provider = FakeProvider([[call("key", ["combo": "cmd+q"])], [done()]])
        screen.screenAsks = "Quit Notes?"
        answers = [false]
        let result = await run("quit the app")
        XCTAssertEqual(questions, ["Quit Notes?"])
        XCTAssertEqual(result.kind, .declined)
        XCTAssertEqual(provider?.histories.count, 1)
    }

    // MARK: Pause, resume and stop (S4)

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what)
    }

    func testTouchingTheKeyboardPausesBeforeTheNextActionAndTheShortcutResumes() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in if screen.performed.count == 1 { agent.receive(.key(code: 0)) } }
        let task = agent.start(transcript: "press cancel twice")
        await waitUntil("paused") { self.agent.state == .paused }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(screen.performed.count, 1, "the second action waits while paused")
        agent.resume()
        let result = await task?.value
        XCTAssertEqual(screen.performed.count, 2)
        XCTAssertEqual(result?.kind, .done)
    }

    func testAPauseDuringTheLastActionOfATurnHoldsTheNextModelTurn() async {
        let fake = FakeProvider([[call("press", ["id": 2])], [done()]])
        provider = fake
        screen.during = { [unowned self] _ in agent.receive(.key(code: 0)) }
        let task = agent.start(transcript: "go")
        await waitUntil("paused") { self.agent.state == .paused }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(agent.state, .paused, "the pause is not overwritten")
        XCTAssertEqual(fake.histories.count, 1, "the second model turn waits for the shortcut")
        agent.resume()
        let result = await task?.value
        XCTAssertEqual(fake.histories.count, 2)
        XCTAssertEqual(result?.kind, .done)
    }

    func testEscapeTwiceStopsAPausedRequest() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in if screen.performed.count == 1 { agent.pause() } }
        let task = agent.start(transcript: "go")
        await waitUntil("paused") { self.agent.state == .paused }
        agent.receive(.key(code: 53))
        agent.receive(.key(code: 53))
        let result = await task?.value
        XCTAssertEqual(result?.kind, .stopped)
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testAStopBeforeTheRequestBeginsIsKept() async {
        agent.makeProvider = { XCTFail("no model"); return nil }
        let task = agent.start(transcript: "scroll down")
        agent.stop(reason: "shortcut")
        let result = await task?.value
        XCTAssertEqual(result?.kind, .stopped)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testTheAgentsOwnDragEventsDoNotPauseButTheUsersStillDo() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        var states: [DesktopAgent.State] = []
        screen.during = { [unowned self] _ in
            guard screen.performed.count == 1 else { return }
            let own = DesktopInputGuard.ownEventMarker
            agent.receive(.mouseMoved(distance: 500), userData: own)
            agent.receive(.mouseDown, userData: own)
            agent.receive(.key(code: 0), userData: own)
            states.append(agent.state)
            agent.receive(.mouseDown) // the user's real click
        }
        let task = agent.start(transcript: "go")
        await waitUntil("paused by the user's own click") { self.agent.state == .paused }
        XCTAssertNotEqual(states.first, .paused, "ironpet's own events were ignored")
        agent.resume()
        _ = await task?.value
    }

    func testTheAgentsOwnSystemWideKeySequenceDoesNotPauseButTheUsersKeyStill() async throws {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        var states: [DesktopAgent.State] = []
        let stroke = try XCTUnwrap(try? DesktopKeys.parse("cmd+tab").get())
        screen.during = { [unowned self] _ in
            guard screen.performed.count == 1 else { return }
            for event in DesktopKeySequence.events(for: stroke) { agent.receive(.key(code: event.keyCode), userData: event.marker) }
            states.append(agent.state)
            agent.receive(.key(code: 0)) // the user's own key
        }
        let task = agent.start(transcript: "go")
        await waitUntil("paused by the user's own key") { self.agent.state == .paused }
        XCTAssertNotEqual(states.first, .paused, "the agent's own Cmd+Tab did not pause it")
        agent.resume()
        _ = await task?.value
    }

    // MARK: S128

    func testAFailedActionsLogLineHasItsReason() async {
        screen.result = { _ in DesktopToolResult(text: "error: no scroll area to scroll", isError: true) }
        let result = await run("scroll down")
        XCTAssertNotEqual(result.kind, .done)
        let table = logged.first ?? ""
        let row = table.split(separator: "\n").first { $0.hasPrefix("action scroll") }.map(String.init) ?? table
        XCTAssertTrue(row.contains("failed: no scroll area to scroll"), row)
        XCTAssertFalse(row.contains("error:"), "the lead is dropped")
    }

    func testAScrollThatDidNotMoveThePageIsNeverDone() async {
        screen.result = { _ in DesktopToolResult(text: "error: the page did not scroll. The wheel and Page Down both left the view as it was. Try scroll with the id.", isError: true) }
        let result = await run("scroll down")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertNotEqual(result.summary, "Done.")
        XCTAssertEqual(result.summary, "The page did not scroll.")
    }

    func testAFailureWithNoTextStillSaysSo() async {
        XCTAssertEqual(DesktopAgent.reason(of: DesktopToolResult(text: "", isError: true)), "no reason given")
        let long = DesktopAgent.reason(of: DesktopToolResult(text: "error: " + String(repeating: "x", count: 400), isError: true))
        XCTAssertEqual(long.count, 160)
    }

    func testAnySmallMouseMoveDoesNotPauseButALargeOneDoes() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in
            guard screen.performed.count == 1 else { return }
            agent.receive(.mouseMoved(distance: 10))
            XCTAssertNotEqual(agent.state, .paused)
            agent.receive(.mouseMoved(distance: 60))
        }
        let task = agent.start(transcript: "go")
        await waitUntil("paused") { self.agent.state == .paused }
        agent.resume()
        _ = await task?.value
        XCTAssertEqual(screen.performed.count, 2)
    }

    func testStoppingWhilePausedEndsTheRequestWithoutTheNextAction() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in if screen.performed.count == 1 { agent.pause() } }
        let task = agent.start(transcript: "go")
        await waitUntil("paused") { self.agent.state == .paused }
        agent.stop(reason: "shortcut")
        let result = await task?.value
        XCTAssertEqual(result?.kind, .stopped)
        XCTAssertEqual(screen.performed.count, 1)
        XCTAssertEqual(agent.state, .idle)
        XCTAssertNil(markers.last ?? nil, "the marker is hidden")
    }

    func testEscapeTwiceStopsARunningRequest() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in
            guard screen.performed.count == 1 else { return }
            agent.receive(.key(code: 53))
            agent.receive(.key(code: 53))
        }
        let result = await run("go")
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertEqual(screen.performed.count, 1)
    }

    func testStoppingWhileAQuestionWaitsDismissesIt() async {
        provider = FakeProvider([[call("press", ["id": 1])]])
        var dismissed = 0
        var release: CheckedContinuation<Bool, Never>?
        agent.confirm = { _ in await withCheckedContinuation { release = $0 } }
        agent.dismissConfirmation = { dismissed += 1; release?.resume(returning: false); release = nil }
        let task = agent.start(transcript: "submit")
        await waitUntil("asking") { self.agent.state == .confirming }
        agent.receive(.key(code: 0))
        XCTAssertEqual(agent.state, .confirming, "typing the answer does not pause")
        agent.stop(reason: "shortcut")
        let result = await task?.value
        XCTAssertEqual(dismissed, 1)
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertTrue([.stopped, .declined].contains(result?.kind))
    }

    func testASecondRequestWhileOneRunsIsRefused() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        let first = agent.start(transcript: "go")
        XCTAssertNil(agent.start(transcript: "go again"))
        _ = await first?.value
        XCTAssertNotNil(agent.start(transcript: "scroll down"))
    }

    // MARK: Screenshots

    /// S145: the first request carries a screen with no settle, a turn with calls settles once (not once per call) and gets a fresh
    /// screen, a turn of only reads gets a screen without a settle, and no screenshot is taken for any of it.
    func testEveryRequestEndsWithTheCurrentScreenAndNoScreenshotIsTaken() async {
        let click = call("click_at", ["x": 5, "y": 5])
        provider = FakeProvider([[click, click, click, click], [call("read_window")], [done()]])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.45), first: nil, last: nil, elapsed: 0.45)
        _ = await run("click around")
        XCTAssertEqual(screen.performed.map(\.name), ["click_at", "click_at", "click_at", "click_at", "read_window"], "no blind limit and no screenshot")
        XCTAssertEqual(screen.settles, 1, "one settle for the turn of four clicks, none for the read")
        XCTAssertEqual(screen.screenBlocks.count, 3, "the first request, after the clicks, after the read")
        XCTAssertNil(screen.screenBlocks[0], "the first screen has no settle")
        XCTAssertEqual(screen.screenBlocks[1], .settled(after: 0.45))
        XCTAssertNil(screen.screenBlocks[2], "a turn of reads has nothing to settle")
        XCTAssertEqual(provider?.screens.count, 3)
        XCTAssertTrue(provider?.screens.first?.text.contains("\nScreen:") == true, "the clock line comes first")
    }

    func testTheLastResultOfATurnCarriesTheChangeLine() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        _ = await run("press it")
        guard case .results(let results, _)? = provider?.histories.last?.last(where: { if case .results = $0 { return true } else { return false } }) else { return XCTFail("no results") }
        XCTAssertTrue(results.last?.outcome.text.contains("Nothing on the screen changed.") == true, results.last?.outcome.text ?? "")
    }

    func testNoScreenshotCallIsRefusedForACount() async {
        let shot = call("screenshot")
        provider = FakeProvider([Array(repeating: shot, count: 9), [done()]])
        screen.result = { call in call.name == "screenshot" ? DesktopToolResult(text: "shot", image: Data([1])) : DesktopToolResult(text: "ok") }
        _ = await run("look")
        XCTAssertEqual(screen.performed.filter { $0.name == "screenshot" }.count, 9)
    }
}
