import XCTest
@testable import IronPetCore

/// A transport whose tries each play a script: lines, pauses and a hang that keeps the connection open.
final class StallingTransport: DesktopModelTransport, @unchecked Sendable {
    enum Step { case line(String), pause(TimeInterval), hang }

    private let lock = NSLock()
    private var scripts: [[Step]]
    private(set) var requests: [DesktopHTTPRequest] = []
    private(set) var cancelled = 0
    /// Seconds before the headers arrive, per try.
    var headerDelay: [TimeInterval] = []

    init(_ scripts: [[Step]]) { self.scripts = scripts }

    func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream {
        lock.lock()
        let index = requests.count
        requests.append(request)
        let script = index < scripts.count ? scripts[index] : []
        let delay = index < headerDelay.count ? headerDelay[index] : 0
        lock.unlock()
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        let lines = AsyncThrowingStream<String, Error> { continuation in
            let work = Task {
                for step in script {
                    switch step {
                    case .line(let line): continuation.yield(line)
                    case .pause(let seconds): try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    case .hang: while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
                    }
                    if Task.isCancelled { return }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                if work.isCancelled == false { work.cancel() }
                self.lock.lock(); self.cancelled += 1; self.lock.unlock()
            }
        }
        return DesktopHTTPStream(status: 200, lines: lines)
    }

    func warm(_ url: URL) async {}
}

/// Part AC, the stall guard (S227 to S235).
@MainActor
final class DesktopStallGuardTests: XCTestCase {
    private let limit: TimeInterval = 0.2
    private let thinkingLimit: TimeInterval = 0.6

    private func data(_ object: [String: Any]) -> String { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
    private var start: String { data(["type": "message_start", "message": ["usage": ["input_tokens": 100, "cache_read_input_tokens": 50]]]) }
    private var ping: String { data(["type": "ping"]) }
    private func text(_ value: String) -> String { data(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": value]]) }
    private func tool(_ index: Int, _ id: String, _ name: String, _ json: String) -> [String] {
        [data(["type": "content_block_start", "index": index, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()]]),
         data(["type": "content_block_delta", "index": index, "delta": ["type": "input_json_delta", "partial_json": json]]),
         data(["type": "content_block_stop", "index": index])]
    }
    private var finish: [String] { [data(["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 12]]), data(["type": "message_stop"])] }

    private func lines(_ values: [String]) -> [StallingTransport.Step] { values.map { .line($0) } }

    private func provider(_ transport: StallingTransport, limit stall: TimeInterval? = nil, thinking: TimeInterval? = nil) -> AnthropicDesktopProvider {
        AnthropicDesktopProvider(key: { "k" }, transport: transport,
                                 stall: DesktopStallGuard(stallSeconds: stall ?? limit, thinkingStallSeconds: thinking ?? thinkingLimit))
    }

    private func turn(_ provider: AnthropicDesktopProvider, ran: Ran = Ran()) async throws -> DesktopTurn {
        try await provider.turn(history: [.user("open")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all) { call in
            ran.add(call.name)
            return DesktopToolResult(text: "ok")
        }
    }

    final class Ran: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
    }

    // S227
    func testASlowButSteadyStreamIsNeverCut() async throws {
        // The real clock runs here, so the limit is wide against a slow runner: each pause is a fifth of it, and the six pauses
        // together are longer than the limit, which shows that the guard measures the gap and not the whole stream.
        let wide: TimeInterval = 2.0
        var script: [StallingTransport.Step] = [.line(start)]
        for index in 0..<6 { script += [.pause(wide * 0.2), .line(text("w\(index) "))] }
        script += lines(finish)
        let transport = StallingTransport([script])
        let result = try await turn(provider(transport, limit: wide))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(result.attempts.count, 1)
        XCTAssertNil(result.attempts[0].stalled)
        XCTAssertEqual(result.text, "w0 w1 w2 w3 w4 w5 ")
    }

    func testNoEventBeforeTheFirstOneIsAStallThatRetriesOnceWithTheSameBody() async throws {
        let good = lines([start, text("Hi")] + tool(1, "t1", "open_url", #"{"url":"https://a.example"}"#) + finish)
        let transport = StallingTransport([[.hang], good])
        let ran = Ran()
        let result = try await turn(provider(transport), ran: ran)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[0].body, transport.requests[1].body, "the identical body, so the cached prefix is unchanged")
        XCTAssertEqual(result.text, "Hi", "the turn is the retry's alone")
        XCTAssertEqual(ran.all, ["open_url"], "the action ran once")
        XCTAssertEqual(result.attempts.map { $0.stalled?.phase }, [.beforeFirstEvent, nil])
        XCTAssertGreaterThanOrEqual(result.attempts[0].waited, limit)
        XCTAssertGreaterThanOrEqual(result.total, limit, "the stalled try is part of the time")
        XCTAssertEqual(result.stopReason, "tool_use")
    }

    func testAHangWaitingForTheHeadersCountsFromTheRequestStart() async throws {
        let good = lines([start, text("Ok")] + finish)
        let transport = StallingTransport([good, good])
        transport.headerDelay = [limit * 5, 0]
        let result = try await turn(provider(transport))
        XCTAssertEqual(result.attempts.map { $0.stalled?.phase }, [.beforeFirstEvent, nil])
        XCTAssertEqual(transport.requests.count, 2)
    }

    // S228
    func testPingsAndCommentLinesAreNotProgressButStillCountAsFirstByte() async throws {
        var anthropic = DesktopStallClassifier.anthropic
        XCTAssertFalse(anthropic.feed(ping))
        XCTAssertFalse(anthropic.feed("event: ping"))
        XCTAssertFalse(anthropic.feed(": keep-alive"))
        XCTAssertTrue(anthropic.feed(start))
        XCTAssertTrue(anthropic.feed(text("x")))
        var openai = DesktopStallClassifier.openai
        XCTAssertFalse(openai.feed(": keep-alive"))
        XCTAssertFalse(openai.feed("event: response.created"))
        XCTAssertTrue(openai.feed(#"data: {"type":"response.created"}"#))

        // A stream of pings only stalls, and the first line still sets the first byte of the retry.
        let good = lines([start, text("Ok")] + finish)
        let transport = StallingTransport([[.line(ping), .pause(limit * 0.4), .line(ping), .pause(limit * 0.4), .line(ping), .hang], good])
        let result = try await turn(provider(transport))
        XCTAssertEqual(result.attempts.map { $0.stalled?.phase }, [.beforeFirstEvent, nil])
        XCTAssertNotNil(result.firstByte)
    }

    func testAThinkingBlockAllowsALongerQuiet() async throws {
        var classifier = DesktopStallClassifier.anthropic
        XCTAssertTrue(classifier.feed(data(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking"]])))
        XCTAssertTrue(classifier.thinkingOpen)
        XCTAssertTrue(classifier.feed(data(["type": "content_block_stop", "index": 0])))
        XCTAssertFalse(classifier.thinkingOpen)
        let thinking = data(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking"]])
        let stop = data(["type": "content_block_stop", "index": 0])
        // 0.4 s of quiet is more than the 0.2 s limit and far less than a 5 s thinking limit, so a slow runner cannot reach it.
        let transport = StallingTransport([lines([start, thinking]) + [.pause(limit * 2)] + lines([stop, text("Ok")] + finish)])
        let result = try await turn(provider(transport, thinking: 5))
        XCTAssertEqual(transport.requests.count, 1, "no stall inside an open thinking block")
        XCTAssertEqual(result.text, "Ok")
    }

    // S229
    func testAStallMidStreamBeforeAnyCallDiscardsTheTextAndRetries() async throws {
        let good = lines([start, text("Second")] + tool(1, "t1", "open_url", #"{"url":"https://a.example"}"#) + finish)
        let transport = StallingTransport([lines([start, text("First half ")]) + [.hang], good])
        let result = try await turn(provider(transport))
        XCTAssertEqual(result.text, "Second", "the half text of the stalled try is not kept")
        XCTAssertEqual(result.calls.map(\.name), ["open_url"])
        XCTAssertEqual(result.attempts.map { $0.stalled?.phase }, [.midStream, nil])
        XCTAssertEqual(transport.cancelled, 2, "the stalled try's HTTP stream was cancelled")
    }

    // S230
    func testAStallAfterACallRanKeepsTheCallsAndDoesNotRetry() async throws {
        let transport = StallingTransport([lines([start, text("Working")] + tool(0, "t1", "open_url", #"{"url":"https://a.example"}"#)
                                                  + tool(1, "t2", "scroll", #"{"direction":"down"}"#)
                                                  + [data(["type": "content_block_start", "index": 2, "content_block": ["type": "tool_use", "id": "t3", "name": "key", "input": [String: Any]()]]),
                                                     data(["type": "content_block_delta", "index": 2, "delta": ["type": "input_json_delta", "partial_json": "{\"combo\":\"cm"]])]) + [.hang]])
        let ran = Ran()
        let result = try await turn(provider(transport), ran: ran)
        XCTAssertEqual(transport.requests.count, 1, "no retry, it would run the actions again")
        XCTAssertEqual(ran.all, ["open_url", "scroll"])
        XCTAssertEqual(result.calls.map(\.name), ["open_url", "scroll"], "the half-received call is dropped")
        XCTAssertEqual(result.stopReason, "stalled")
        XCTAssertEqual(result.attempts.count, 1)
        XCTAssertEqual(result.attempts[0].ran, 2)
        let record = DesktopStepRecord(step: 1, firstToken: nil, model: 1, actions: 0, settle: 0, picture: 0, usage: nil, attempts: result.attempts)
        XCTAssertEqual(record.stallLines(provider: "Anthropic").first, "Stall after 2 actions ran; kept them, no retry")
    }

    // S231
    func testASecondStallThrowsTheStalledError() async throws {
        let transport = StallingTransport([[.hang], [.hang]])
        do {
            _ = try await turn(provider(transport))
            XCTFail("expected a stall")
        } catch let error as DesktopProviderError {
            XCTAssertTrue(error.isStall)
            XCTAssertEqual(error.message, "The model stopped answering. Say continue to try again.")
            XCTAssertEqual(error.attempts.count, 2)
            XCTAssertEqual(transport.requests.count, 2, "at most one retry")
        }
    }

    // S234
    func testEachAttemptsUsageIsReportedOnceAndSummed() async throws {
        let good = lines([start, text("Ok")] + finish)
        let transport = StallingTransport([lines([start]) + [.hang], good])
        let result = try await turn(provider(transport))
        XCTAssertEqual(result.attempts.count, 2, "each attempt carries its own usage once")
        XCTAssertEqual(result.attempts[0].usage, DesktopUsage(input: 100, output: nil, cacheRead: 50, cacheWrite: nil))
        XCTAssertEqual(result.usage, DesktopUsage(input: 200, output: 12, cacheRead: 100, cacheWrite: nil))

        let silent = StallingTransport([[.hang], good])
        let again = try await turn(provider(silent))
        XCTAssertNil(again.attempts[0].usage, "a try with no usage adds nothing")
        XCTAssertEqual(again.usage, DesktopUsage(input: 100, output: 12, cacheRead: 50, cacheWrite: nil))
        let record = DesktopStepRecord(step: 1, firstToken: nil, model: 1, actions: 0, settle: 0, picture: 0, usage: again.usage, attempts: again.attempts)
        XCTAssertTrue(record.stallLines(provider: "Anthropic")[0].hasSuffix("retried, usage not reported"))
    }

    // S232
    func testACancelledTaskCancelsTheAttemptAtOnceWithoutARetry() async throws {
        let transport = StallingTransport([lines([start, text("Hi")]) + [.hang], [.hang]])
        let guarded = AnthropicDesktopProvider(key: { "k" }, transport: transport, stall: DesktopStallGuard(stallSeconds: 5, thinkingStallSeconds: 30))
        let task = Task { try await self.turn(guarded) }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let started = Date()
        do { _ = try await task.value; XCTFail("expected a cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(transport.requests.count, 1, "no retry after a stop")
    }

    // S233
    func testTheTurnCarriesFirstByteAndStreamTime() async throws {
        let transport = StallingTransport([[.pause(0.05)] + lines([ping, start, text("Ok")]) + [.pause(0.05)] + lines(finish)])
        let result = try await turn(provider(transport))
        XCTAssertGreaterThanOrEqual(result.firstByte ?? 0, 0.05)
        XCTAssertGreaterThanOrEqual(result.streamTime ?? 0, 0.05)
        XCTAssertEqual(result.attempts.count, 1)
    }

    func testStallLinesNameTheAttemptAndHowItEnded() async {
        let stall = DesktopStall(.beforeFirstEvent, waited: 8)
        let retried = DesktopStepRecord(step: 1, firstToken: nil, model: 1, actions: 0, settle: 0, picture: 0, usage: nil,
                                        attempts: [DesktopAttempt(stalled: stall, usage: DesktopUsage(input: 5)), DesktopAttempt()])
        XCTAssertEqual(retried.stallLines(provider: "Anthropic"), ["Stall: Anthropic, attempt 1, no answer for 8.0 s, retried"])
        let gave = DesktopStepRecord(step: 1, firstToken: nil, model: 1, actions: 0, settle: 0, picture: 0, usage: nil,
                                     attempts: [DesktopAttempt(stalled: stall, usage: DesktopUsage(input: 5)), DesktopAttempt(stalled: stall, usage: DesktopUsage(input: 5))])
        XCTAssertEqual(gave.stallLines(provider: "OpenAI"), ["Stall: OpenAI, attempt 1, no answer for 8.0 s, retried", "Stall: OpenAI, attempt 2, no answer for 8.0 s, gave up"])
    }

    // S235
    func testTheStallSwitchParses() async {
        XCTAssertEqual(DesktopStallSwitch("first"), .first)
        XCTAssertEqual(DesktopStallSwitch("after:20"), .after(20))
        XCTAssertEqual(DesktopStallSwitch(" After:3 "), .after(3))
        XCTAssertNil(DesktopStallSwitch("after:x"))
        XCTAssertNil(DesktopStallSwitch("after:-1"))
        XCTAssertNil(DesktopStallSwitch(""))
        XCTAssertNil(DesktopStallSwitch(nil))
        XCTAssertEqual(DesktopStallSwitch.first.lines, 0)
        XCTAssertEqual(DesktopStallSwitch.after(20).lines, 20)
    }

    // S227, the defaults
    func testTheDefaultLimitsAreEightAndThirtySeconds() async {
        XCTAssertEqual(DesktopStallGuard().stallSeconds, 8)
        XCTAssertEqual(DesktopStallGuard().thinkingStallSeconds, 30)
    }

    // The OpenAI reader goes through the same turn.
    func testOpenAIRetriesOnceAndGivesUpOnTheSecondStall() async throws {
        let transport = StallingTransport([[.hang], [.hang]])
        let openai = OpenAIDesktopProvider(key: { "k" }, transport: transport, stall: DesktopStallGuard(stallSeconds: limit, thinkingStallSeconds: thinkingLimit))
        do {
            _ = try await openai.turn(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: []) { _ in DesktopToolResult(text: "ok") }
            XCTFail("expected a stall")
        } catch let error as DesktopProviderError {
            XCTAssertTrue(error.isStall)
            XCTAssertEqual(transport.requests.count, 2)
        }
    }
}

/// The agent ends the task through the one end path when both tries stall (S231).
@MainActor
final class DesktopStallEndTests: XCTestCase {
    private struct StallingProvider: DesktopModelProvider {
        var name: String { "Stalling" }
        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            let stall = DesktopStall(.beforeFirstEvent, waited: 8)
            throw DesktopProviderError.stalled(attempts: [DesktopAttempt(stalled: stall, waited: 8), DesktopAttempt(stalled: stall, waited: 8)])
        }
    }

    func testASecondStallEndsTheTaskWithTheStalledNoticeAndLogsBothTries() async {
        let agent = DesktopAgent(screen: FakeScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { StallingProvider() }
        let logged = LoggedLines()
        agent.writeLog = { logged.add($0) }
        let result = await agent.run(transcript: "open youtube", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.early, .modelStalled)
        let notice = DesktopRequestOutcome(result: result, targetName: "Ghost").map { DesktopEndNotice.make(for: $0) }
        XCTAssertEqual(notice?.text, "The model stopped answering. Say continue to try again.")
        XCTAssertEqual(notice?.spoken, notice?.text)
        XCTAssertEqual(notice?.kind, .failure)
        XCTAssertEqual(DesktopRequestOutcome(result: result, targetName: "Ghost")?.check, .notRun)
        XCTAssertTrue(logged.all.contains("Stall: Stalling, attempt 1, no answer for 8.0 s, retried, usage not reported"), logged.all.joined(separator: "\n"))
        XCTAssertTrue(logged.all.contains("Stall: Stalling, attempt 2, no answer for 8.0 s, gave up, usage not reported"))
        let row = agent.activity.entries(at: Date()).first
        XCTAssertTrue(row?.actions.contains("Stall: Stalling, attempt 2, no answer for 8.0 s, gave up, usage not reported") == true)
    }

    final class LoggedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }
}
