import XCTest
@testable import IronPetCore

/// The request bodies of a long task: the price lookup, and the controls (pause, Esc, a no) at any step.
@MainActor
final class DesktopLongTaskBodyTests: XCTestCase {
    let anthropic = AnthropicDesktopProvider(key: { "k" }, transport: FakeTransport())
    let system = DesktopAgentPrompt.system
    let tools = DesktopAgentTools.all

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
