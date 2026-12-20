import XCTest
@testable import IronPetCore

/// A model that plays one behaviour per request: the first can hang for good (it never returns, even when cancelled), the next ones answer.
final class RedirectProvider: DesktopModelProvider, @unchecked Sendable {
    var name = "Redirect"
    var writer: DesktopSummaryWriter?
    private(set) var screens: [DesktopScreenBlock] = []
    private(set) var requests = 0
    /// One closure per request, in order. A request past the list answers `done`.
    var behaviours: [(@Sendable (@escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> [DesktopToolCall])] = []
    var summaryWriter: DesktopSummaryWriter? { writer }

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let index = requests
        requests += 1
        screens.append(screen)
        var calls: [DesktopToolCall]
        if index < behaviours.count {
            calls = try await behaviours[index](run)
        } else {
            calls = [DesktopToolCall(id: "d\(index)", name: "done", args: ["summary": "Finished.", "outcome": "done", "check": "ok"])]
            for call in calls { _ = await run(call) }
        }
        return DesktopTurn(text: "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: 0.02, total: 0.03)
    }

    /// Never returns, and ignores a cancel: the request of a stub that no stream cancel can reach.
    static let hang: @Sendable (@escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> [DesktopToolCall] = { _ in
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return []
    }
}

final class RedirectWriter: DesktopSummaryWriter, @unchecked Sendable {
    var model = "stub-cheap"
    var answer: String
    var delay: TimeInterval
    var cost: Double?
    private(set) var calls = 0
    private(set) var inputs: [String] = []
    init(_ answer: String, delay: TimeInterval = 0, cost: Double? = nil) { self.answer = answer; self.delay = delay; self.cost = cost }
    func summarize(_ text: String) async throws -> DesktopSummary { DesktopSummary(text: "") }
    func complete(system: String, text: String, maxTokens: Int) async throws -> DesktopSummary {
        calls += 1
        inputs.append(text)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        return DesktopSummary(text: answer, usage: DesktopUsage(input: 412, output: 12), cost: cost)
    }
}

/// Part AO, redirect mid-task (S372 to S380): add or replace, and a replace that does not wait for the old request.
@MainActor
final class DesktopRedirectTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: RedirectProvider!
    var logged: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        provider = RedirectProvider()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in logged.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    /// Waits until the first request is in flight.
    private func untilRequesting() async {
        for _ in 0..<300 where provider.requests == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    // MARK: S373, a stop word with a rest

    func testAStopWordWithARestReplacesTheTaskWithoutWaitingForTheOldRequest() async throws {
        provider.behaviours = [RedirectProvider.hang]
        _ = agent.start(transcript: "open the mail app and write to Anna")
        await untilRequesting()
        XCTAssertEqual(agent.hear("stop, open Calendar instead"), .stopped(rest: "open Calendar instead"))
        let started = Date()
        let task = agent.replace(with: "open Calendar instead")
        XCTAssertNotNil(task, "the new task starts at once")
        XCTAssertEqual(agent.currentTask?.ending, .stopped(by: .replaced("open Calendar instead")), "the old task ended with the replace reason")
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the new task did not wait for the old request")
        XCTAssertEqual(agent.currentTask?.text, "open Calendar instead")
        XCTAssertEqual(agent.state, .idle)
    }

    // MARK: S375, no tool call of the old task after the replace

    func testNoToolCallOfTheOldTaskRunsAfterTheReplace() async throws {
        let late = Late()
        provider.behaviours = [{ run in
            await late.wait()
            _ = await run(DesktopToolCall(id: "old-click", name: "click_at", args: ["x": 10, "y": 10]))
            return []
        }]
        _ = agent.start(transcript: "write a long email to Anna")
        await untilRequesting()
        let task = agent.replace(with: "open Calendar")
        XCTAssertEqual(provider.requests, 1)
        late.release()
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(screen.performed.contains { $0.name == "click_at" }, "the click the old model queued never ran: \(screen.performed.map(\.name))")
    }

    // MARK: S379 and S380, the old run changes nothing after the replace

    func testAnOldAnswerThatArrivesAfterTheReplaceChangesNoSharedState() async throws {
        let late = Late()
        let newGate = Late()
        provider.behaviours = [
            { _ in await late.wait(); return [] },
            { _ in await newGate.wait(); return [] },
        ]
        _ = agent.start(transcript: "first task")
        await untilRequesting()
        let task = agent.replace(with: "second task")
        for _ in 0..<200 where provider.requests < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(provider.requests, 2)
        let logsBefore = logged.count
        late.release()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(agent.isRunning, "the old run's end did not set the new run idle")
        XCTAssertEqual(agent.currentTask?.text, "second task")
        XCTAssertEqual(agent.requestsInFlight, 1, "the new request is still the one in flight")
        XCTAssertEqual(provider.requests, 2, "no model call came from the old task: no check turn")
        XCTAssertEqual(logged.count, logsBefore, "the old run wrote no log line for the new task: \(logged.dropFirst(logsBefore))")
        newGate.release()
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
        XCTAssertEqual(provider.requests, 2, "the new task made its own request and no check turn came from the old one")
    }

    func testAReplaceWithNothingRunningIsAnOrdinaryStart() async {
        let task = agent.replace(with: "open Calendar")
        XCTAssertNotNil(task)
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
    }

    // MARK: S374, the decider

    func testWordsThatChangeTheGoalAskTheDeciderOnceAndReplace() async throws {
        let writer = RedirectWriter("{\"decision\": \"replace\", \"task\": \"open my calendar\"}", cost: 0.0004)
        provider.writer = writer
        provider.behaviours = [RedirectProvider.hang]
        _ = agent.start(transcript: "write an email to Anna")
        await untilRequesting()
        let heard = await agent.hearGated("actually just open my calendar", path: "sentence")
        XCTAssertEqual(heard, .replace(task: "open my calendar"))
        XCTAssertEqual(writer.calls, 1, "one decision call")
        XCTAssertTrue(writer.inputs[0].contains("write an email to Anna") && writer.inputs[0].contains("actually just open my calendar"))
        XCTAssertTrue(logged.contains { $0.hasPrefix("Decided: replace") }, "\(logged)")
        XCTAssertEqual(agent.currentTask?.cost ?? 0, 0.0004, accuracy: 0.00001, "the decision's cost counts in the task")
    }

    func testWordsThatAddAreQueuedAndShownAsHeard() async throws {
        let writer = RedirectWriter("{\"decision\": \"add\"}")
        provider.writer = writer
        provider.behaviours = [RedirectProvider.hang]
        var announced: [String] = []
        agent.onHeard = { announced.append($0) }
        _ = agent.start(transcript: "write an email to Anna")
        await untilRequesting()
        let heard = await agent.hearGated("also open Calendar", path: "sentence")
        XCTAssertEqual(heard, .queued)
        XCTAssertEqual(announced, ["also open Calendar"], "the label hears it before the decision returns")
        XCTAssertEqual(writer.calls, 1)
    }

    func testAStopWordNeverAsksTheDecider() async throws {
        let writer = RedirectWriter("{\"decision\": \"replace\", \"task\": \"x\"}")
        provider.writer = writer
        provider.behaviours = [RedirectProvider.hang]
        _ = agent.start(transcript: "write an email to Anna")
        await untilRequesting()
        let heard = await agent.hearGated("stop", path: "sentence")
        XCTAssertEqual(heard, .stopped(rest: ""))
        XCTAssertEqual(writer.calls, 0)
    }

    // MARK: S378, the decider times out

    func testADeciderThatNeverAnswersFallsBackToAddAfterTheCap() async {
        let decider = DesktopRedirectDecider(writer: RedirectWriter("", delay: 30))
        let started = Date()
        let result = await decider.decide(task: "t", steps: [], words: "w", timeout: 0.1)
        XCTAssertEqual(result.decision, .add)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(result.line, "Redirect decision timed out, treated as add")
    }

    func testAnAnswerThatIsNotTheJSONAskedForIsAnAdd() async {
        for answer in ["sure, replace it", "{\"decision\": \"maybe\"}", "{\"decision\": \"replace\"}", ""] {
            let result = await DesktopRedirectDecider(writer: RedirectWriter(answer)).decide(task: "t", steps: [], words: "w")
            XCTAssertEqual(result.decision, .add, answer)
        }
    }

    func testTheDecisionIsParsedFromStrictJSONWithOrWithoutFences() async {
        XCTAssertEqual(DesktopRedirectDecider.parse("{\"decision\":\"add\"}"), .add)
        XCTAssertEqual(DesktopRedirectDecider.parse("```json\n{\"decision\":\"replace\",\"task\":\"open Calendar\"}\n```"), .replace(task: "open Calendar"))
    }

    func testTheDecisionCallCarriesTheTaskTheLastFiveStepsAndTheWords() async {
        let text = DesktopRedirectDecider.input(task: "write to Anna", steps: (1...7).map { "step \($0)" }, words: "also Bob")
        XCTAssertTrue(text.contains("Task: write to Anna"))
        XCTAssertFalse(text.contains("step 2"))
        XCTAssertTrue(text.contains("step 3") && text.contains("step 7"))
        XCTAssertTrue(text.hasSuffix("New words: also Bob"))
        XCTAssertEqual(DesktopRedirectDecider.maxTokens, 80)
        XCTAssertEqual(DesktopRedirectDecider.cap, 3)
    }

    // MARK: S376, an addition reaches a request that has made no call for four seconds

    func testAnAdditionIsSentWithTheRequestAgainWhenItMadeNoCallForTheLimit() async throws {
        agent.resendAfter = 0.2
        provider.behaviours = [{ _ in
            // The first request cannot be cancelled by a stub stream either, so it waits on the cancel the way a real stream does.
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return []
        }]
        _ = agent.start(transcript: "write an email to Anna")
        await untilRequesting()
        XCTAssertEqual(agent.hear("also open Calendar"), .queued)
        for _ in 0..<300 where provider.requests < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(provider.requests, 2, "the request was cancelled and sent again")
        XCTAssertTrue(provider.screens[1].text.contains("also open Calendar"), provider.screens[1].text)
        XCTAssertFalse(provider.screens[0].text.contains("also open Calendar"))
        XCTAssertTrue(logged.contains("Request sent again with the words heard meanwhile"))
    }

    // MARK: S352, the queue

    func testSixthSentenceDuringOneRequestIsNotSent() async throws {
        provider.behaviours = [RedirectProvider.hang]
        _ = agent.start(transcript: "write an email to Anna")
        await untilRequesting()
        for number in 1...5 { XCTAssertEqual(agent.hear("also item \(number)"), .queued) }
        XCTAssertEqual(agent.hear("also item 6"), .notSent(DesktopHeardQueue.tooManyText))
        XCTAssertTrue(logged.contains { $0.contains("not sent") })
    }
}

/// A gate a test opens later.
final class Late: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if open { lock.unlock(); continuation.resume() } else { waiters.append(continuation); lock.unlock() }
        }
    }
    func release() {
        lock.lock()
        open = true
        let all = waiters
        waiters = []
        lock.unlock()
        all.forEach { $0.resume() }
    }
}
