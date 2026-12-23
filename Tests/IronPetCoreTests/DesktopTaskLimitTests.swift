import XCTest
@testable import IronPetCore

/// The money limit of one task (S198 to S200): the setting, the budget rule and the end of a task that reaches it.
@MainActor
final class DesktopTaskLimitTests: XCTestCase {
    // MARK: S198

    func testTheDefaultIsOnAtTenDollarsAndAnOldConfigDecodesToIt() async throws {
        XCTAssertEqual(DesktopTaskLimit(), DesktopTaskLimit(enabled: true, dollars: 10))
        XCTAssertEqual(DesktopTaskLimit().amount, 10)
        XCTAssertEqual(Config.DesktopControl().taskLimit, DesktopTaskLimit())
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true,"elementList":false}"#.utf8))
        XCTAssertEqual(old.taskLimit, DesktopTaskLimit())
        let partial = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"taskLimit":{"enabled":false}}"#.utf8))
        XCTAssertEqual(partial.taskLimit, DesktopTaskLimit(enabled: false, dollars: 10))
        let bad = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"taskLimit":{"dollars":-4}}"#.utf8))
        XCTAssertEqual(bad.taskLimit.dollars, 10)
    }

    func testTheFieldTakesAmountsAndKeepsThePreviousValueForTheRest() async {
        XCTAssertEqual(DesktopTaskLimit.accept("25", previous: 10), 25)
        XCTAssertEqual(DesktopTaskLimit.accept("25.50", previous: 10), 25.5)
        XCTAssertEqual(DesktopTaskLimit.accept("$7", previous: 10), 7)
        XCTAssertEqual(DesktopTaskLimit.accept("3.456", previous: 10), 3.46, "two decimals")
        XCTAssertEqual(DesktopTaskLimit.accept("1000", previous: 10), 1_000)
        for bad in ["", "  ", "abc", "0", "-3", "1000.01", "5000", "nan"] {
            XCTAssertEqual(DesktopTaskLimit.accept(bad, previous: 12.5), 12.5, "'\(bad)' keeps the previous amount")
        }
    }

    func testTurningTheLimitOffKeepsTheAmount() async throws {
        var limit = DesktopTaskLimit(enabled: true, dollars: 7.5)
        limit.enabled = false
        XCTAssertNil(limit.amount)
        let round = try JSONDecoder().decode(DesktopTaskLimit.self, from: JSONEncoder().encode(limit))
        XCTAssertEqual(round.dollars, 7.5)
        var back = round
        back.enabled = true
        XCTAssertEqual(back.amount, 7.5)
    }

    // MARK: S199

    func testAStepThatReachesTheLimitStopsAndNeverNotices() async {
        XCTAssertEqual(DesktopTaskBudget.check(cost: 10.0, previous: 9.6, limit: 10), .stop(limit: 10))
        XCTAssertEqual(DesktopTaskBudget.check(cost: 11.4, previous: 9.2, limit: 10), .stop(limit: 10), "one large step, never a notice")
    }

    func testNoticesComeAtEveryDollarBelowTheLimit() async {
        var previous = 0.0
        var notices: [Int] = []
        for _ in 0..<40 {
            let cost = previous + 0.25
            switch DesktopTaskBudget.check(cost: cost, previous: previous, limit: 10) {
            case .notice(let dollars): notices.append(dollars)
            case .stop(let limit):
                XCTAssertEqual(limit, 10)
                XCTAssertEqual(notices, [1, 2, 3, 4, 5, 6, 7, 8, 9], "no notice at the step that reaches 10.00")
                return
            case .none: break
            }
            previous = cost
        }
        XCTFail("the limit never stopped the run")
    }

    func testWithTheLimitOffARunToFiftyNeverStops() async {
        var previous = 0.0
        var notices = 0
        while previous < 50 {
            let cost = previous + 0.5
            switch DesktopTaskBudget.check(cost: cost, previous: previous, limit: nil) {
            case .notice: notices += 1
            case .stop: XCTFail("the limit is off")
            case .none: break
            }
            previous = cost
        }
        XCTAssertEqual(notices, 50)
    }

    func testAChangedLimitAppliesAtTheNextStep() async {
        XCTAssertEqual(DesktopTaskBudget.check(cost: 6.4, previous: 6.2, limit: 5), .stop(limit: 5), "10.00 became 5.00 at 6.20")
        XCTAssertEqual(DesktopTaskBudget.check(cost: 10.2, previous: 9.5, limit: 20), .notice(dollars: 10), "10.00 became 20.00 at 9.50")
    }

    func testAStepThatCrossesSeveralDollarsGivesOneNotice() async {
        XCTAssertEqual(DesktopTaskBudget.check(cost: 4.3, previous: 1.8, limit: 10), .notice(dollars: 4))
        XCTAssertEqual(DesktopTaskBudget.check(cost: 4.3, previous: 4.1, limit: 10), .none)
    }

    // MARK: S200

    private final class PricedProvider: DesktopModelProvider, @unchecked Sendable {
        var name = "Priced model"
        var script: [[DesktopToolCall]]
        var costPerTurn: Double?
        private(set) var turns = 0
        init(_ script: [[DesktopToolCall]], costPerTurn: Double?) { self.script = script; self.costPerTurn = costPerTurn }

        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            let index = turns
            turns += 1
            var calls = index < script.count ? script[index] : []
            for number in calls.indices {
                calls[number].id = "turn\(index)-\(number)"
                _ = await run(calls[number])
            }
            return DesktopTurn(text: "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: 0.02, total: 0.03,
                               usage: costPerTurn == nil ? nil : DesktopUsage(input: 1_000, output: 100), cost: costPerTurn)
        }
    }

    private func makeAgent(_ provider: PricedProvider, limit: DesktopTaskLimit, notices: @escaping (String) -> Void = { _ in }) -> DesktopAgent {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { screen.appExists($0) }))
        agent.makeProvider = { provider }
        agent.taskLimit = { limit }
        agent.onCostNotice = notices
        return agent
    }

    private func steps(_ count: Int) -> [[DesktopToolCall]] {
        (0..<count).map { number in [DesktopToolCall(name: "update_task", args: ["mode": "add", "task": "step \(number)"])] }
    }

    func testTheTaskEndsAtTheLimitThroughTheOneEndPath() async {
        let provider = PricedProvider(steps(40), costPerTurn: 1.25)
        var noticeTexts: [String] = []
        let agent = makeAgent(provider, limit: DesktopTaskLimit(enabled: true, dollars: 10)) { noticeTexts.append($0) }
        var endings: [DesktopTask.Ending?] = []
        agent.onTask = { task in if let task, let ending = task.ending { endings.append(ending) } }
        let result = await agent.run(transcript: "watch the build", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertEqual(result.moneyLimit, 10)
        XCTAssertEqual(provider.turns, 8, "the step that reaches 10.00 finished and nothing ran after it")
        XCTAssertEqual(noticeTexts.count, 7, "$1.00 to $7.00 (8 steps cost 10.00; the step that reaches the limit gives only the stop)")
        XCTAssertEqual(result.summary, "Stopped at the $10.00 limit for one task. Change it in Settings.")
        let outcome = DesktopRequestOutcome(result: result, targetName: "Ghost")
        XCTAssertEqual(outcome?.reason, .moneyLimit(10))
        let notice = DesktopEndNotice.make(for: DesktopRequestOutcome.moneyLimit(10))
        XCTAssertEqual(notice.kind, .notice)
        XCTAssertTrue(notice.closable)
        XCTAssertEqual(notice.spoken, "Stopped at the $10.00 limit for one task. Change it in Settings.")
        let entries = agent.activity.entries(limit: 1, at: Date())
        XCTAssertTrue(entries.first?.actions.contains("Stopped at the $10.00 money limit") == true)
        XCTAssertEqual(entries.first?.outcome, .stopped)
    }

    func testTheNoticeFormatsTheConfiguredAmount() async {
        XCTAssertEqual(DesktopEndNotice.make(for: DesktopRequestOutcome.moneyLimit(7.5)).text, "Stopped at the $7.50 limit for one task. Change it in Settings.")
        XCTAssertEqual(DesktopEndNotice.make(for: DesktopRequestOutcome.moneyLimit(25)).text, "Stopped at the $25.00 limit for one task. Change it in Settings.")
    }

    func testWithTheLimitOffTheTaskRunsPastTenDollars() async {
        let provider = PricedProvider(steps(12) + [[DesktopToolCall(name: "done", args: ["summary": "Done."])]], costPerTurn: 1.25)
        let agent = makeAgent(provider, limit: DesktopTaskLimit(enabled: false, dollars: 10))
        let result = await agent.run(transcript: "watch the build", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertNil(result.moneyLimit)
        XCTAssertEqual(provider.turns, 13)
    }

    func testAModelWithNoPriceIsNeverStoppedByTheLimit() async {
        let provider = PricedProvider(steps(12) + [[DesktopToolCall(name: "done", args: ["summary": "Done."])]], costPerTurn: nil)
        let agent = makeAgent(provider, limit: DesktopTaskLimit(enabled: true, dollars: 0.01))
        let result = await agent.run(transcript: "watch the build", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider.turns, 13)
    }

    func testAfterTheStopContinueStartsWithAFreshCostCount() async {
        let provider = PricedProvider(steps(40), costPerTurn: 3)
        let agent = makeAgent(provider, limit: DesktopTaskLimit(enabled: true, dollars: 10))
        let first = await agent.run(transcript: "watch the build", timing: DesktopTiming())
        XCTAssertEqual(first.kind, .stopped)
        XCTAssertEqual(provider.turns, 4, "3.00 per step reaches 10.00 at the fourth")
        let again = await agent.run(transcript: "continue", timing: DesktopTiming())
        XCTAssertEqual(again.kind, .stopped, "stopped again at its own limit, from a fresh count")
        XCTAssertEqual(provider.turns, 8)
    }
}
