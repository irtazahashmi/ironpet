import XCTest
@testable import IronPetCore

/// A writer that returns a canned summary, fails or never answers, and records what it was given.
final class FakeSummaryWriter: DesktopSummaryWriter, @unchecked Sendable {
    enum Mode { case answer(String), fail, empty, hang }
    var model = "fake-cheap"
    var mode: Mode
    private(set) var inputs: [String] = []
    private let lock = NSLock()

    init(_ mode: Mode) { self.mode = mode }

    func summarize(_ text: String) async throws -> DesktopSummary {
        lock.lock(); inputs.append(text); lock.unlock()
        switch mode {
        case .answer(let text): return DesktopSummary(text: text, usage: DesktopUsage(input: 3_000, output: 400), cost: 0.01)
        case .fail: throw DesktopProviderError("boom")
        case .empty: return DesktopSummary(text: "  \n")
        case .hang:
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return DesktopSummary(text: "late")
        }
    }
}

/// Compaction of a long task (S166 to S170).
@MainActor
final class DesktopCompactionTests: XCTestCase {
    func call(_ id: Int, _ name: String = "press") -> DesktopToolCall { DesktopToolCall(id: "call-\(id)", name: name, args: ["id": id]) }

    func filled(turns: Int, text: String = "pressed it") -> DesktopHistory {
        var history = DesktopHistory(head: "Now: today\nRequest: fill the cart")
        for turn in 1...turns {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [DesktopMessage.Result(call: c, outcome: DesktopToolResult(text: "\(text) \(turn)"))])
        }
        return history
    }

    func describe(_ message: DesktopMessage) -> String {
        switch message {
        case .user(let text): return "u:" + text
        case .assistant(let text, let calls, _): return "a:" + text + calls.map { "\($0.id)\($0.args)" }.joined()
        case .results(let list, let note): return "r:" + list.map { $0.outcome.text + $0.call.id }.joined() + note
        }
    }

    // MARK: S166

    func testItAsksOnlyPastTheThresholdFromTheReportedPromptMinusTheScreen() async {
        let history = filled(turns: 20)
        XCTAssertNil(DesktopCompaction.plan(history: history, reportedPrompt: 60_000 + 1_500, screenEstimate: 1_500), "exactly the threshold is not past it")
        let plan = DesktopCompaction.plan(history: history, reportedPrompt: 61_500 + 1, screenEstimate: 1_500)
        XCTAssertEqual(plan, DesktopCompaction.Plan(fold: 14, size: 60_001))
        XCTAssertNil(DesktopCompaction.plan(history: history, reportedPrompt: 40_000, screenEstimate: 1_500))
    }

    func testWithNoReportedCountItUsesTheEstimate() async {
        let big = filled(turns: 20, text: String(repeating: "long result text ", count: 700))
        XCTAssertGreaterThan(DesktopHistory.estimate(big.messages, system: "", tools: []), DesktopCompaction.threshold)
        XCTAssertEqual(DesktopCompaction.plan(history: big, reportedPrompt: nil, screenEstimate: 0)?.fold, 14)
        XCTAssertNil(DesktopCompaction.plan(history: filled(turns: 20), reportedPrompt: nil, screenEstimate: 0))
    }

    func testItKeepsTheNewestSixAndNeverCompactsWithFewerThanEightTurns() async {
        XCTAssertNil(DesktopCompaction.plan(history: filled(turns: DesktopCompaction.keep + 1), reportedPrompt: 900_000, screenEstimate: 0))
        XCTAssertEqual(DesktopCompaction.plan(history: filled(turns: DesktopCompaction.keep + 2), reportedPrompt: 900_000, screenEstimate: 0)?.fold, 2)
    }

    func testAScreenBlockIsEstimatedFromItsTextAndPictures() async {
        XCTAssertEqual(DesktopCompaction.screenEstimate(DesktopScreenBlock(text: "")), 0)
        var block = DesktopScreenBlock(text: String(repeating: "a", count: 350))
        XCTAssertEqual(DesktopCompaction.screenEstimate(block), 100)
        block.picture = DesktopPicture(data: Data([1]), mediaType: "image/jpeg", width: 1, height: 1)
        XCTAssertEqual(DesktopCompaction.screenEstimate(block), 100 + DesktopCompaction.pictureTokens)
    }

    // MARK: S167

    func testCompactingReplacesTheOldTurnsAndKeepsTheNewOnesByteForByte() async {
        var history = filled(turns: 20)
        let plan = DesktopCompaction.plan(history: history, reportedPrompt: 900_000, screenEstimate: 0)!
        let kept = Array(history.messages.suffix(2 * DesktopCompaction.keep)).map(describe)
        history.compact(summary: "Added 14 items.", oldest: plan.fold)
        let messages = history.messages
        XCTAssertEqual(messages.count, 1 + 2 * DesktopCompaction.keep)
        XCTAssertEqual(describe(messages[0]), "u:Now: today\nRequest: fill the cart\n\nSummary of the earlier steps of this task:\nAdded 14 items.")
        XCTAssertEqual(Array(messages.dropFirst()).map(describe), kept, "the kept turns are unchanged")
    }

    func testEveryToolUseKeepsItsToolResultAfterACompaction() async {
        var history = filled(turns: 20)
        history.compact(summary: "s", oldest: 14)
        var uses = Set<String>(), results = Set<String>()
        for message in history.messages {
            switch message {
            case .assistant(_, let calls, _): calls.forEach { uses.insert($0.id) }
            case .results(let list, _): list.forEach { results.insert($0.call.id) }
            case .user: break
            }
        }
        XCTAssertEqual(uses, results)
        XCTAssertEqual(uses.count, DesktopCompaction.keep)
    }

    func testAfterACompactionTheHistoryOnlyGrowsAgain() async {
        var history = filled(turns: 20)
        history.compact(summary: "s", oldest: 14)
        var previous = history.messages.map(describe)
        for turn in 21...23 {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [DesktopMessage.Result(call: c, outcome: DesktopToolResult(text: "ok \(turn)"))])
            let now = history.messages.map(describe)
            XCTAssertEqual(Array(now.prefix(previous.count)), previous, "the new prefix is stable until the next compaction")
            previous = now
        }
    }

    func testASecondCompactionFoldsTheFirstSummaryAndTheNewerTurns() async {
        var history = filled(turns: 20)
        history.compact(summary: "first summary", oldest: 14)
        for turn in 21...30 {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [DesktopMessage.Result(call: c, outcome: DesktopToolResult(text: "ok \(turn)"))])
        }
        let plan = DesktopCompaction.plan(history: history, reportedPrompt: 900_000, screenEstimate: 0)!
        XCTAssertEqual(plan.fold, 10)
        let text = history.foldedText(oldest: plan.fold)
        XCTAssertTrue(text.hasPrefix("Summary so far:\nfirst summary"), text)
        XCTAssertTrue(text.contains("Result of press: pressed it 15"), text)
        history.compact(summary: "second summary", oldest: plan.fold)
        let first = describe(history.messages[0])
        XCTAssertTrue(first.hasSuffix("second summary"))
        XCTAssertFalse(first.contains("first summary"))
    }

    func testTheFoldedTextHoldsCallsArgumentsResultsAndNotes() async {
        var history = DesktopHistory(head: "Request: go")
        let c = DesktopToolCall(id: "c1", name: "type", args: ["text": "milk"])
        history.add(text: "I will type", calls: [c], results: [DesktopMessage.Result(call: c, outcome: DesktopToolResult(text: "typed", isError: true))], note: "The user said: use oat")
        let text = history.foldedText(oldest: 1)
        XCTAssertTrue(text.contains("The agent wrote: I will type"))
        XCTAssertTrue(text.contains("Action: type {\"text\":\"milk\"}"))
        XCTAssertTrue(text.contains("Result of type (error): typed"))
        XCTAssertTrue(text.contains("Note: The user said: use oat"))
    }

    // MARK: S168

    func testTheWriterAnswerIsTheSummary() async throws {
        let writer = FakeSummaryWriter(.answer("Did a lot."))
        let summary = try await DesktopCompaction.write("steps", with: writer)
        XCTAssertEqual(summary.text, "Did a lot.")
        XCTAssertEqual(writer.inputs, ["steps"])
    }

    func testAFailureAnEmptyAnswerAndATimeoutAreErrors() async {
        for mode in [FakeSummaryWriter.Mode.fail, .empty] {
            do { _ = try await DesktopCompaction.write("x", with: FakeSummaryWriter(mode)); XCTFail("should throw") } catch {}
        }
        let started = Date()
        do { _ = try await DesktopCompaction.write("x", with: FakeSummaryWriter(.hang), timeout: 0.1); XCTFail("should time out") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testTheAnthropicWriterSendsOneRequestWithNoToolsToTheCheapModel() async throws {
        let transport = FakeTransport()
        let json = #"{"content":[{"type":"text","text":"The summary."}],"usage":{"input_tokens":2000,"output_tokens":300}}"#
        transport.batches = [[json]]
        let writer = AnthropicSummaryWriter(key: { "sk-ant-test" }, transport: transport)
        let summary = try await writer.summarize("folded steps")
        XCTAssertEqual(summary.text, "The summary.")
        XCTAssertEqual(summary.usage, DesktopUsage(input: 2_000, output: 300))
        XCTAssertEqual(transport.requests.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 1_500)
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertNil(body["tools"])
        XCTAssertEqual(body["system"] as? String, DesktopCompaction.system)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["content"] as? String, "folded steps")
        XCTAssertEqual(transport.requests[0].headers["x-api-key"], "sk-ant-test")
    }

    func testTheOpenAIWriterUsesTheMiniModelWithNoTools() async throws {
        let transport = FakeTransport()
        let json = #"{"output":[{"type":"message","content":[{"type":"output_text","text":"Short summary."}]}],"usage":{"input_tokens":1000,"output_tokens":200,"input_tokens_details":{"cached_tokens":100}}}"#
        transport.batches = [[json]]
        let writer = OpenAISummaryWriter(key: { "sk-test" }, transport: transport)
        let summary = try await writer.summarize("folded steps")
        XCTAssertEqual(summary.text, "Short summary.")
        XCTAssertEqual(summary.usage, DesktopUsage(input: 900, output: 200, cacheRead: 100))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gpt-5-mini")
        XCTAssertNil(body["tools"])
        XCTAssertEqual(transport.requests[0].headers["authorization"], "Bearer sk-test")
    }

    func testAWriterFailureReportsTheStatus() async {
        let transport = FakeTransport()
        transport.status = 500
        transport.batches = [[#"{"error":{"message":"overloaded"}}"#]]
        do { _ = try await AnthropicSummaryWriter(key: { "k" }, transport: transport).summarize("x"); XCTFail("should throw") } catch {
            XCTAssertTrue("\(error.localizedDescription)".contains("overloaded"))
        }
    }

    func testOnlyTheApiProvidersHaveAWriter() async {
        let transport = FakeTransport()
        XCTAssertNotNil(AnthropicDesktopProvider(key: { "k" }, transport: transport).summaryWriter)
        XCTAssertNotNil(OpenAIDesktopProvider(key: { "k" }, transport: transport).summaryWriter)
        XCTAssertNil(FakeProvider([]).summaryWriter, "a provider with its own thread, like Codex, has none")
    }

    // MARK: S169

    func testRightAfterACompactionTheBreakpointsAreOnTheSystemAndTheNewHistory() async throws {
        var history = filled(turns: 20)
        let provider = AnthropicDesktopProvider(key: { "k" }, transport: FakeTransport())
        let before = try provider.body(history: history.messages, screen: DesktopScreenBlock(text: "screen"), system: "sys", tools: [])
        history.compact(summary: "Did a lot.", oldest: 14)
        let after = try provider.body(history: history.messages, screen: DesktopScreenBlock(text: "screen"), system: "sys", tools: [])
        func marks(_ data: Data) throws -> (system: Bool, messages: [Int]) {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let system = ((body["system"] as? [[String: Any]])?.first?["cache_control"]) != nil
            var indexes: [Int] = []
            for (index, message) in (body["messages"] as? [[String: Any]] ?? []).enumerated() {
                for block in message["content"] as? [[String: Any]] ?? [] where block["cache_control"] != nil { indexes.append(index) }
            }
            return (system, indexes)
        }
        let a = try marks(before), b = try marks(after)
        XCTAssertTrue(a.system && b.system, "breakpoint 1 is unchanged")
        XCTAssertEqual(a.messages, [2 * 20], "before: on the last stored block")
        XCTAssertEqual(b.messages, [2 * DesktopCompaction.keep], "after: on the last block of the new history")
        let bodyText = String(decoding: after, as: UTF8.self)
        XCTAssertTrue(bodyText.contains("Summary of the earlier steps of this task:\\nDid a lot."))
    }

    // MARK: S170 and the loop

    private func longRun(writer: DesktopSummaryWriter?, timeout: TimeInterval = DesktopCompaction.timeout) async -> (DesktopAgentResult, DesktopAgent, [String], ScriptedProvider, DesktopTiming) {
        let shop = ShopScreen()
        let agent = DesktopAgent(screen: shop)
        var logs: [String] = []
        agent.writeLog = { logs.append($0) }
        agent.compactionTimeout = timeout
        let provider = ScriptedProvider { index, history in
            var folded = false
            if case .user(let first)? = history.first { folded = first.contains("Summary of the earlier steps") || first.contains("Progress so far") }
            if index < 10 { return .init(calls: [DesktopToolCall(name: "press", args: ["id": (index % 10) + 1])], usage: DesktopUsage(input: folded ? 6_000 : 70_000, output: 50)) }
            return .init(calls: [DesktopToolCall(name: "done", args: ["summary": "All in the cart."])], usage: DesktopUsage(input: 5_000, output: 50))
        }
        provider.summaryWriter = writer
        agent.makeProvider = { provider }
        let timing = DesktopTiming()
        let result = await agent.run(transcript: "fill the cart", timing: timing)
        return (result, agent, logs, provider, timing)
    }

    func testTheLoopCompactsOnceAndLogsItWithNoWords() async {
        let writer = FakeSummaryWriter(.answer("Pressed ten products. The cart is full."))
        let (result, agent, logs, provider, timing) = await longRun(writer: writer)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(writer.inputs.count, 1, "one compaction, then the history is small again")
        let compacted = provider.histories.first { history in history.contains { if case .user(let t) = $0 { return t.contains("Pressed ten products") } else { return false } } }
        XCTAssertNotNil(compacted, "a later request starts with the summary")
        let lines = agent.activity.entries(at: Date()).flatMap(\.actions).filter { $0.hasPrefix("Compacted the earlier steps") }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("tokens to"), lines[0])
        XCTAssertFalse(lines[0].contains("Pressed ten"), "the summary text is not in the log")
        XCTAssertFalse(logs.joined().contains("Pressed ten"))
        XCTAssertTrue(timing.table(path: "p", result: "done").contains("compaction"))
    }

    func testAFailedSummaryFallsBackToTheStepListAndTheTaskGoesOn() async {
        let (result, _, logs, provider, _) = await longRun(writer: FakeSummaryWriter(.fail))
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(logs.contains("compaction fell back to the step list"), "\(logs)")
        let later = provider.histories.last ?? []
        guard case .user(let first) = later.first else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("Progress so far"), first)
    }

    func testASlowSummaryTimesOutAndFallsBack() async {
        let started = Date()
        let (result, _, logs, _, _) = await longRun(writer: FakeSummaryWriter(.hang), timeout: 0.1)
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(logs.contains("compaction fell back to the step list"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testAProviderWithNoWriterNeverCompacts() async {
        let (result, agent, logs, _, _) = await longRun(writer: nil)
        XCTAssertEqual(result.kind, .done)
        XCTAssertFalse(logs.contains("compaction fell back to the step list"))
        XCTAssertTrue(agent.activity.entries(at: Date()).flatMap(\.actions).filter { $0.hasPrefix("Compacted") }.isEmpty)
    }

    func testTheSummaryCallCostCountsTowardTheTask() async {
        let writer = FakeSummaryWriter(.answer("Done so far."))
        let (_, agent, _, _, _) = await longRun(writer: writer)
        let task = agent.currentTask
        XCTAssertEqual(task?.cost ?? 0, 0.01, accuracy: 0.0001, "the writer reported 0.01 and the scripted steps no price")
        XCTAssertEqual(task?.costSeen, true)
    }
}
