import XCTest
@testable import IronPetCore

/// A clock a test moves by sleeping, so a wait of 60 s takes no time.
private final class WaitClock: @unchecked Sendable {
    var time = Date(timeIntervalSince1970: 1_000)
    func sleep(_ seconds: TimeInterval) { time = time.addingTimeInterval(seconds) }
    var elapsed: TimeInterval { time.timeIntervalSince1970 - 1_000 }
}

/// S56 to S58: `wait_for_change` inside the agent, with a scripted screen and an injected clock.
@MainActor
final class DesktopChangeWaitTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private let clock = WaitClock()
    private var statuses: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen)
        let clock = clock
        agent.now = { clock.time }
        agent.sleeper = { clock.sleep($0) }
        agent.confirm = { _ in true }
        agent.onStatus = { [unowned self] in statuses.append($0) }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func game(after: Bool, picture: DesktopPixelPrint? = nil) -> DesktopChangeSnapshot {
        DesktopChangeSnapshot(app: "browser", lines: after ? ["Game", "Black played e5"] : ["Game"], pixels: picture)
    }

    private func grey(_ patch: [Int: UInt8] = [:]) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 100, count: 1024)
        for (i, v) in patch { cells[i] = v }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    // S56
    func testTheWaitRunsAfterTheStreamAndTheNextTurnGetsTheChange() async throws {
        let clock = clock
        screen.onChangeRead = { [unowned screen] in
            screen?.changeReads = [self.game(after: clock.elapsed >= 1)]
        }
        let provider = FakeProvider([[call("press", ["id": 1]), call("wait_for_change"), call("press", ["id": 2])], [call("done", ["summary": "Moved."])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "play the game", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"], "the first press ran, the second was skipped")
        guard case .results(let results, _) = try XCTUnwrap(provider.histories.last?.last) else { return XCTFail("no results") }
        XCTAssertEqual(results[1].outcome.text.hasPrefix("The window changed after "), true, results[1].outcome.text)
        XCTAssertTrue(results[1].outcome.text.contains("New or changed:\nStaticText: Black played e5") || results[1].outcome.text.contains("Black played e5"), results[1].outcome.text)
        XCTAssertEqual(results[2].outcome.text, "skipped: read the reply first, then decide")
        XCTAssertTrue(statuses.contains("Waiting for a change…"))
        let lines = agent.activity.entries(at: Date(timeIntervalSince1970: 1_000)).first?.actions ?? agent.activity.entries(at: clock.time).first?.actions ?? []
        XCTAssertTrue(lines.contains("wait_for_change up to 60 s"), "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("change seen after ") }, "\(lines)")
    }

    func testAPictureOnlyChangeOwesAScreenshotToTheNextTurn() async throws {
        let clock = clock
        screen.onChangeRead = { [unowned screen] in
            screen?.changeReads = [DesktopChangeSnapshot(app: "browser", lines: ["Game"], pixels: self.grey(clock.elapsed >= 1 ? [0: 200] : [:]))]
        }
        screen.result = { call in call.name == "screenshot" ? DesktopToolResult(text: "shot", image: Data([7])) : DesktopToolResult(text: "ok") }
        let provider = FakeProvider([[call("wait_for_change")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "wait", timing: DesktopTiming())
        guard case .results? = provider.histories.last?.last else { return XCTFail("no results") }
        XCTAssertEqual(provider.screens.last?.picture?.data, Data([7]), "a screenshot follows a picture-only change")
        XCTAssertTrue(screen.performed.contains { $0.name == "screenshot" })
    }

    func testTheWaitIsFineForTheProgressCheckAndWaitingWasTrue() async {
        var sawWaiting = false
        screen.onChangeRead = { [unowned self] in
            if agent.waiting { sawWaiting = true }
            screen.changeReads = [game(after: clock.elapsed >= 1)]
        }
        let provider = FakeProvider([[call("wait_for_change")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "wait", timing: DesktopTiming())
        XCTAssertTrue(sawWaiting)
        var progress = DesktopProgress()
        for turn in 0..<8 {
            XCTAssertEqual(progress.record(calls: [call("wait_for_change", ["seconds": 60])], tree: "A", shot: nil, held: false), .fine, "turn \(turn)")
        }
    }

    // S57
    func testStopEndsTheWaitWithinAnIntervalAndTheEntryEndsStopped() async {
        screen.changeReads = [game(after: false)]
        screen.onChangeRead = { [unowned self] in
            if screen.changeReadCount == 3 { agent.stop(reason: "Esc") }
        }
        let provider = FakeProvider([[call("wait_for_change")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "wait", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertLessThan(clock.elapsed, 3)
        XCTAssertEqual(provider.histories.count, 1)
        let entry = agent.activity.entries(at: clock.time).first
        XCTAssertEqual(entry?.outcome, .stopped)
        XCTAssertEqual(entry?.actions.last, "wait stopped")
    }

    // S58
    func testTheToolTextsAndLists() async throws {
        let tool = try XCTUnwrap(DesktopAgentTools.all.first { $0.name == "wait_for_change" })
        XCTAssertEqual((tool.properties["seconds"] as? [String: Any])?["type"] as? String, "number")
        XCTAssertTrue(tool.required.isEmpty)
        XCTAssertTrue(DesktopAgentTools.afterStream.contains("wait_for_change"))
        XCTAssertTrue(DesktopProgress.quiet.contains("wait_for_change"))
        XCTAssertTrue(DesktopHistory.answerTools.contains("wait_for_change"))
        XCTAssertEqual(DesktopStepTitle.title(for: call("wait_for_change")), "Waiting for a change")
        XCTAssertTrue(DesktopAgentPrompt.system.contains("When the user asks you to keep doing something until it is done (play the whole game, go through every item), repeat act, wait_for_change and check within this request until the goal is reached, the user stops you, or you run out of steps. Never call done after one step to ask whether to go on."))
        let names = DesktopAgentTools.all.map(\.name)
        XCTAssertEqual(names.firstIndex(of: "wait_for_change"), (names.firstIndex(of: "wait_for_reply") ?? -2) + 1)
    }
}
