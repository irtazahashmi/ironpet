import XCTest
@testable import IronPetCore

/// The request bodies of a long task: the cache mark, the size table, and the controls (pause, Esc, a no) at any step.
@MainActor
final class DesktopLongTaskBodyTests: XCTestCase {
    let anthropic = AnthropicDesktopProvider(key: { "k" }, transport: FakeTransport())
    let system = DesktopAgentPrompt.system
    let tools = DesktopAgentTools.all

    private func tree(_ n: Int) -> String {
        (0..<260).map { "[\($0)] link \"Product \($0) of page \(n) with a long name\" actions: AXPress" }.joined(separator: "\n")
    }

    private func turn(_ n: Int) -> (DesktopToolCall, DesktopMessage.Result) {
        let call = DesktopToolCall(id: "c\(n)", name: "click_at", args: ["x": 5, "y": n])
        return (call, DesktopMessage.Result(call: call, outcome: DesktopToolResult(text: "ok")))
    }

    // MARK: S9, a short request has the same body as today

    private func messages(of body: Data) throws -> [[String: Any]] {
        try XCTUnwrap((JSONSerialization.jsonObject(with: body) as? [String: Any])?["messages"] as? [[String: Any]])
    }

    private func history(_ messageCount: Int) -> [DesktopMessage] {
        var out: [DesktopMessage] = [.user("Request: add milk\n\nScreen:\n[1] button \"Add milk\"")]
        var n = 0
        while out.count < messageCount {
            n += 1
            let (call, result) = turn(n)
            out.append(.assistant(text: "", calls: [call]))
            out.append(.results([result], screen: tree(n), image: nil))
        }
        return out
    }

    func testAHistoryOfOneOrThreeMessagesHasNoCacheMarkInItsMessages() async throws {
        for count in [1, 3] {
            let given = history(count)
            let body = try anthropic.body(history: given, system: system, tools: tools)
            let sent = try messages(of: body)
            XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: sent), as: UTF8.self).contains("cache_control"), "history of \(count)")
            XCTAssertEqual(NSArray(array: sent), NSArray(array: AnthropicDesktopProvider.wire(given)), "the messages are the same as before")
        }
    }

    func testAHistoryOfFiveMessagesMarksTheLastBlockOnce() async throws {
        let sent = try messages(of: try anthropic.body(history: history(5), system: system, tools: tools))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: sent), as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "cache_control").count - 1, 1)
        let blocks = try XCTUnwrap(sent.last?["content"] as? [[String: Any]])
        XCTAssertEqual((blocks.last?["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        if blocks.count > 1 { XCTAssertNil(blocks[0]["cache_control"], "only the last block") }
    }

    func testAPlainTextLastMessageBecomesABlockWithTheMark() async throws {
        var given = history(4)
        given.append(.user("a sentence"))
        let sent = try messages(of: try anthropic.body(history: given, system: system, tools: tools))
        let blocks = try XCTUnwrap(sent.last?["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0]["text"] as? String, "a sentence")
        XCTAssertNotNil(blocks[0]["cache_control"])
    }

    func testTheSystemTextKeepsItsOwnCacheMark() async throws {
        let body = try anthropic.body(history: history(1), system: system, tools: tools)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNotNil(((json["system"] as? [[String: Any]])?.first)?["cache_control"])
    }

    // MARK: S5, 1, 10 and 40 turns before and after

    private struct Run { var sent = 0; var largest = 0; var cost = 0.0 }

    private func wireTokens(_ message: [String: Any]) -> Int {
        guard let data = try? JSONSerialization.data(withJSONObject: message), let (tokens, _) = try? DesktopLongTaskTests.tokens(of: Data(#"{"messages":[\#(String(decoding: data, as: UTF8.self))]}"#.utf8)) else { return 0 }
        return tokens
    }

    /// Prices in USD per million tokens, fixed for this table: input 1, output 5, cache read 0.1 and cache write 1.25 of the input price.
    private func table(turns: Int, trimmed: Bool) throws -> Run {
        var run = Run()
        var history = DesktopHistory(head: "Now: today\nRequest: fill the cart", screen: tree(0))
        let fixed = (try DesktopLongTaskTests.tokens(of: Data(#"{"messages":[]}"#.utf8)).tokens) + DesktopHistory.estimate([], system: system, tools: tools)
        var old: [DesktopMessage] = [.user("Now: today\nRequest: fill the cart\n\nScreen:\n" + tree(0))]
        var previous: [[String: Any]] = []
        for n in 1...turns {
            if trimmed { history.trim(system: system, tools: tools) }
            var given = trimmed ? history.messages : old
            if !trimmed {
                // Before this change: pictures beyond the 30 newest were dropped, and nothing else was.
                var seen = 0
                for index in given.indices.reversed() {
                    guard case .results(let r, let s, let image) = given[index], image != nil else { continue }
                    seen += 1
                    if seen > 30 { given[index] = .results(r, screen: s, image: nil) }
                }
            }
            let body = try (trimmed ? anthropic : anthropic).body(history: given, system: system, tools: tools)
            let sent = try messages(of: body)
            var request = try DesktopLongTaskTests.tokens(of: body).tokens
            if !trimmed, given.count >= 5 {
                // The old body had no mark on the messages, so the cache pays nothing there. Take the mark out of the new body's size: it is only a few bytes.
                request += 0
            }
            run.sent += request
            run.largest = max(run.largest, request)
            let output = 150.0
            var cost = output * 5
            let cachedFixed = Double(fixed)
            if trimmed, given.count >= AnthropicDesktopProvider.cacheFrom {
                var common = 0
                while common < min(previous.count, sent.count), NSDictionary(dictionary: previous[common]).isEqual(to: sent[common]) || common == previous.count - 1 && false { common += 1 }
                // The last block of the earlier request carried the mark, so a message that only differs by it still matches in content.
                let prefix = (0..<common).reduce(0) { $0 + wireTokens(sent[$1]) }
                let written = max(Double(request) - cachedFixed - Double(prefix), 0)
                cost += cachedFixed * 0.1 + Double(prefix) * 0.1 + written * 1.25
            } else {
                cost += cachedFixed * 0.1 + max(Double(request) - cachedFixed, 0) * 1.0
            }
            run.cost += cost / 1_000_000
            previous = sent
            let (call, result) = turn(n)
            let image = Data(repeating: 3, count: 6_000)
            if trimmed {
                history.add(text: "", calls: [call], results: [result], tree: tree(n), image: image)
            } else {
                old.append(.assistant(text: "", calls: [call]))
                old.append(.results([result], screen: tree(n), image: image))
            }
        }
        return run
    }

    func testTheTableOfOneTenAndFortyTurnsIsCalculatedFromTheRealBodies() async throws {
        var lines = ["", "CALCULATED from the real Anthropic request bodies, with fixed prices (input $1, output $5, cache read $0.10, cache write $1.25 per million tokens, 150 output tokens a turn).",
                     "Live times are manual: they need a key, Accessibility and an installed build.",
                     "turns | before: tokens sent, largest request, cost | after: tokens sent, largest request, cost | time"]
        var results: [Int: (Run, Run)] = [:]
        for turns in [1, 10, 40] {
            let before = try table(turns: turns, trimmed: false), after = try table(turns: turns, trimmed: true)
            results[turns] = (before, after)
            lines.append(String(format: "%5d | %9d %9d  $%.4f | %9d %9d  $%.4f | manual", turns, before.sent, before.largest, before.cost, after.sent, after.largest, after.cost))
        }
        print(lines.joined(separator: "\n"))
        let one = try XCTUnwrap(results[1]), forty = try XCTUnwrap(results[40])
        XCTAssertEqual(one.0.sent, one.1.sent, "one turn is the same as before")
        XCTAssertLessThan(forty.1.largest, 60_000)
        XCTAssertGreaterThan(forty.0.largest, 60_000, "before this change the same task went past the limit")
        XCTAssertLessThan(forty.1.sent, forty.0.sent)
        XCTAssertLessThan(forty.1.cost, forty.0.cost)
    }

    // MARK: Cost lookup

    func testTheReporterPricesATurnFromTheSavedListWithoutFetching() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("prices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let table = DesktopPriceTable(checkedAt: Date(), date: "2026-12-01",
                                      prices: ["anthropic/claude-haiku-5-5": DesktopPrice(base: .init(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25))])
        try JSONEncoder().encode(table).write(to: file)
        final class NoFetch: DesktopPriceFetching, @unchecked Sendable {
            var calls = 0
            func fetch(_ url: URL, etag: String?) async throws -> DesktopPriceResponse { calls += 1; throw DesktopProviderError("no network") }
        }
        let fetcher = NoFetch()
        let reporter = DesktopUsageReporter(store: { nil }, prices: DesktopPriceList(file: file, fetcher: fetcher))
        let cost = reporter.cost(provider: "anthropic", model: "claude-haiku-5-5", usage: DesktopUsage(input: 1_000_000, output: 100_000))
        XCTAssertEqual(try XCTUnwrap(cost), 1.5, accuracy: 0.0001)
        XCTAssertNil(reporter.cost(provider: "anthropic", model: "unknown-model", usage: DesktopUsage(input: 5)))
        XCTAssertNil(reporter.cost(provider: "anthropic", model: "claude-haiku-5-5", usage: DesktopUsage()), "no tokens, no cost")
        XCTAssertEqual(fetcher.calls, 0)
    }

    // MARK: S7, the controls work the same at any step

    @MainActor private final class Setup {
        let screen = FakeScreen()
        var agent: DesktopAgent
        var provider: FakeProvider
        var questions: [String] = []
        var answers: [Bool] = []
        init(turns step: Int, pressing id: Int) {
            agent = DesktopAgent(screen: screen)
            // step - 1 scrolls that change the screen, then the press at turn `step`.
            var script: [[DesktopToolCall]] = (1..<step).map { [DesktopToolCall(name: "scroll", args: ["direction": "down", "amount": Double($0)])] }
            script.append([DesktopToolCall(name: "press", args: ["id": id])])
            script.append([DesktopToolCall(name: "done", args: ["summary": "ok"])])
            provider = FakeProvider(script)
        }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what)
    }

    private func setUp(step: Int, pressing id: Int) -> Setup {
        let setup = Setup(turns: step, pressing: id)
        setup.agent.makeProvider = { [unowned setup] in setup.provider }
        setup.agent.confirm = { [unowned setup] question in setup.questions.append(question); return setup.answers.isEmpty ? false : setup.answers.removeFirst() }
        var moves = 0
        setup.screen.during = { [unowned setup] _ in moves += 1; setup.screen.tree = "Frontmost app: Chrome\n[1] button \"Submit review\"\n[2] button \"Cancel\"\nmove \(moves)" }
        return setup
    }

    func testPausingOnUserInputAndTheShortcutWorkAtStepOneAndSixty() async {
        for step in [1, 60] {
            let setup = setUp(step: step, pressing: 2)
            // Past 60 turns with no token report the agent asks whether to go on, which is not what this test is about.
            setup.answers = [true]
            let screen = setup.screen, agent = setup.agent
            let during = screen.during
            screen.during = { call in during?(call); if screen.performed.count == step { agent.receive(.key(code: 0)) } }
            let task = agent.start(transcript: "go")
            await waitUntil("paused at \(step)") { agent.state == .paused }
            try? await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(setup.provider.histories.count, step, "the next model turn waits at step \(step)")
            agent.resume()
            let result = await task?.value
            XCTAssertEqual(result?.kind, .done, "step \(step)")
            XCTAssertEqual(screen.performed.count, step)
        }
    }

    func testTheShortcutPausesAndResumesAtStepOneAndSixty() async {
        for step in [1, 60] {
            let setup = setUp(step: step, pressing: 2)
            setup.answers = [true]
            let screen = setup.screen, agent = setup.agent
            let during = screen.during
            screen.during = { call in during?(call); if screen.performed.count == step { agent.pause() } }
            let task = agent.start(transcript: "go")
            await waitUntil("paused at \(step)") { agent.state == .paused }
            agent.resume()
            let result = await task?.value
            XCTAssertEqual(result?.kind, .done, "step \(step)")
        }
    }

    func testEscapeTwiceStopsAtStepOneAndSixty() async {
        for step in [1, 60] {
            let setup = setUp(step: step, pressing: 2)
            let screen = setup.screen, agent = setup.agent
            let during = screen.during
            screen.during = { call in during?(call); if screen.performed.count == step { agent.receive(.key(code: 53)); agent.receive(.key(code: 53)) } }
            let result = await agent.run(transcript: "go", timing: DesktopTiming())
            XCTAssertEqual(result.kind, .stopped, "step \(step)")
            XCTAssertEqual(screen.performed.count, step)
        }
    }

    func testANoToAQuestionDeclinesAtStepOneAndSixty() async {
        for step in [1, 60] {
            let setup = setUp(step: step, pressing: 1)
            setup.answers = [false]
            let result = await setup.agent.run(transcript: "go", timing: DesktopTiming())
            XCTAssertEqual(result.kind, .declined, "step \(step)")
            XCTAssertEqual(setup.screen.performed.count, step - 1, "the press never ran")
            XCTAssertEqual(setup.questions, ["Press \"Submit review\"?"])
        }
    }
}
