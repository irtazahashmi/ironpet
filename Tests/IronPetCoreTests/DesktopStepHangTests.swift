import XCTest
@testable import IronPetCore

/// Part AM against the loop: a step that never returns, a label that stays on Thinking, a toggle pressed twice, a gate nobody releases
/// (S321 to S324, S325, S333, S334, S365 to S368).
@MainActor
final class DesktopStepHangTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?
    var logged: [String] = []
    var states: [DesktopStatusState] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
        agent.onStatusState = { [unowned self] in states.append($0) }
        agent.deadlines.settle = 0.1
        agent.deadlines.tree = 0.1
        agent.deadlines.picture = 0.1
        agent.deadlines.frontState = 0.1
        agent.deadlines.tool = 0.1
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done(_ summary: String = "Finished.") -> DesktopToolCall { call("done", ["summary": summary]) }
    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }
    private func results(_ history: [DesktopMessage]) -> [DesktopMessage.Result] {
        history.flatMap { message -> [DesktopMessage.Result] in
            if case .results(let list, _) = message { return list }
            return []
        }
    }
    private func never() async { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }

    // MARK: S323, an animated player: the settle never settles, or a sample never returns

    func testASettleThatNeverReturnsEndsAtItsCapAndTheStepGoesOn() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Playing.")]])
        screen.settleHook = { [unowned self] in await never(); return screen.settleResult }
        let started = Date()
        let result = await run("play music")
        XCTAssertEqual(result.kind, .done)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "a hung settle must not hang the task")
        XCTAssertEqual(provider?.histories.count, 2, "the next request was sent")
        XCTAssertEqual(screen.screenBlocks.last, .stillChanging)
        XCTAssertTrue(logged.contains { $0.contains("Screen still changing after") }, "\(logged)")
    }

    func testAScreenPictureThatNeverReturnsIsSentWithoutIt() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        var blocks = 0
        screen.screenBlockHook = { [unowned self] in
            blocks += 1
            if blocks >= 2 { await never() }
            return DesktopScreenBlock(text: "Screen:\n" + screen.tree)
        }
        let result = await run("press cancel")
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(provider?.screens.last?.text.contains("No picture this step") == true, provider?.screens.last?.text ?? "")
    }

    func testAWindowReadThatNeverReturnsIsSentWithoutTheTree() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        var reads = 0
        screen.treeHook = { [unowned self] in
            reads += 1
            if reads >= 2 { await never() }
            return DesktopTree(text: screen.tree, count: 3)
        }
        let result = await run("press cancel")
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(provider?.screens.last?.text.contains("could not be read in time") == true, provider?.screens.last?.text ?? "")
    }

    func testAToolThatNeverReturnsIsAbandonedAsAnErrorAndTheModelSeesIt() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        screen.performHook = { [unowned self] _ in await never() }
        let result = await run("press cancel")
        XCTAssertEqual(result.kind, .done)
        let outcome = results(provider?.histories.last ?? []).first { $0.call.name == "press" }?.outcome
        XCTAssertEqual(outcome?.isError, true)
        XCTAssertTrue(outcome?.text.contains("did not finish within") == true, outcome?.text ?? "")
        XCTAssertTrue(logged.contains { $0.contains("press took over") })
    }

    // MARK: S322, the watchdog

    func testAFrontStateThatNeverReturnsIsCappedAndAHungStepThatIsNotCappedEndsTheTask() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        agent.stepSilence = 0.3
        agent.deadlines.frontState = 3600
        screen.frontStateHook = { [unowned self] in
            await never()
            return screen.state
        }
        let started = Date()
        let result = await run("press cancel")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(result.summary.contains("The helper stopped responding at taking the screen."), result.summary)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(logged.contains { $0.hasPrefix("Step hung: taking the screen for") }, "\(logged)")
        XCTAssertEqual(agent.requestsInFlight, 0)
    }

    // MARK: S324 and S334, Thinking is the requests in flight

    func testThinkingIsOnlyWhileAModelRequestIsInFlight() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        var changes: [Bool] = []
        agent.onRequesting = { changes.append($0) }
        _ = await run("press cancel")
        XCTAssertEqual(changes, [true, false, true, false], "two requests, each on for its own time")
        XCTAssertEqual(agent.requestsInFlight, 0)
        let thinking = states.filter { $0 == .thinking || $0 == .checking }
        XCTAssertEqual(thinking.count, 2)
        XCTAssertTrue(states.contains(.looking), "the work after a turn shows Looking at the screen")
        XCTAssertTrue(states.contains(.reading), "and Reading the window")
    }

    func testTheAgentIsNotThinkingWhileItReadsTheFirstScreenBeforeAnyRequest() async {
        provider = FakeProvider([[done()]])
        var duringFirstRead: (state: DesktopAgent.State, thinking: Bool, inFlight: Int)?
        screen.treeHook = { [unowned self] in
            if duringFirstRead == nil { duringFirstRead = (agent.state, agent.showsThinking, agent.requestsInFlight) }
            return DesktopTree(text: screen.tree, count: 3)
        }
        _ = await run("press cancel")
        XCTAssertEqual(duringFirstRead?.inFlight, 0)
        XCTAssertEqual(duringFirstRead?.thinking, false, "but the look is not Thinking: no request exists yet (S324, S334)")
    }

    func testStartSetsTheStateAtOnceButTheLookIsNotThinkingUntilARequestIsInFlight() async {
        provider = FakeProvider([[done()]])
        let task = agent.start(transcript: "press cancel")
        XCTAssertEqual(agent.state, .thinking, "DesktopAgent.start sets the state before any request exists")
        XCTAssertFalse(agent.showsThinking)
        _ = await task?.value
    }

    // MARK: A stop reaches the model request in flight

    /// Round 1f of the bench: a stop left the helper running for 1.6 to 2.2 s, the time of the model response in flight. The request ran in
    /// a task of its own, so cancelling the run never reached it.
    func testAStopEndsATaskWhoseModelRequestIsInFlightAtOnce() async {
        let slow = SlowProvider()
        provider = nil
        agent.makeProvider = { slow }
        let task = agent.start(transcript: "press cancel")
        while !slow.began { try? await Task.sleep(nanoseconds: 10_000_000) }
        let stopped = Date()
        agent.stop(reason: "you said stop")
        let result = await task?.value
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 0.5, "the run waited for the model request instead of cancelling it")
        XCTAssertEqual(result?.kind, .stopped)
        XCTAssertTrue(slow.cancelled, "the request in flight was cancelled")
        XCTAssertEqual(agent.state, .idle)
    }

    // MARK: S333, a gate nobody releases

    func testAGateThatIsNeverReleasedEndsTheTaskInsteadOfHangingIt() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        let gate = DesktopActionGate(limit: 0.2)
        let started = Date()
        let result = await agent.run(transcript: "press cancel", timing: DesktopTiming(), gate: gate)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "a session that never answers its gate cannot leave the agent waiting forever")
        XCTAssertEqual(result.kind, .ignored)
        XCTAssertTrue(screen.performed.isEmpty, "the held action never ran")
    }

    // MARK: S325 and S363, the toggle

    func testTheSecondToggleOfThe2213SequenceIsRefusedAndTheModelCallsCountTwo() async {
        screen.labels = [1: "Pause", 2: "Play"]
        provider = FakeProvider([[call("press", ["id": 1])], [call("system_key", ["name": "play_pause"])], [done("Paused.")]])
        let result = await run("pause the music")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"], "the play_pause key never ran")
        XCTAssertEqual(provider?.histories.count, 3)
        let refused = results(provider?.histories.last ?? []).first { $0.call.name == "system_key" }
        XCTAssertTrue(refused?.outcome.text.hasPrefix("error: " + DesktopToggleGuard.mediaRefusal) == true, refused?.outcome.text ?? "")
        XCTAssertEqual(refused?.outcome.isError, true)
    }

    // MARK: S365 to S367, a window already in front

    func testThreeFocusWindowCallsThatSayAlreadyInFrontStopTheTask() async {
        screen.result = { call in
            if call.name == "focus_window" || call.name == "open_app" { return DesktopToolResult(text: "already in front, nothing changed", how: "already in front") }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        let focus = call("focus_window", ["window": "w3"]), open = call("open_app", ["name": "Chrome"])
        provider = FakeProvider([[focus], [open], [focus], [open], [focus], [open], [focus], [done()]])
        let result = await run("focus chrome")
        XCTAssertEqual(result.kind, .failed, "the loop ends with the no-progress reason, not at the eighth turn")
        XCTAssertLessThanOrEqual(provider?.histories.count ?? 99, 6)
    }
}

/// A model request that answers only when it is cancelled, as a response that is still streaming does.
final class SlowProvider: DesktopModelProvider, @unchecked Sendable {
    var name = "Slow model"
    private(set) var began = false
    private(set) var cancelled = false

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        began = true
        // Gives up after 3 s, so a request that is never cancelled fails the test instead of hanging it.
        for _ in 0..<300 where !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
        cancelled = Task.isCancelled
        throw CancellationError()
    }
}
