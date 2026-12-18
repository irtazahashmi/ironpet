import XCTest
@testable import IronPetCore

/// S176 and S182 to S186: the arguments of `wait`, the clock line, and the one wait tool inside the agent.
@MainActor
final class DesktopWaitTests: XCTestCase {
    private let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    private func parse(_ args: [String: Any], now: Date? = nil, zone: TimeZone? = nil) -> Result<DesktopWait, DesktopWait.Failure> {
        DesktopWait.parse(args: args, now: now ?? date("2026-12-18T11:00:00Z"), timeZone: zone ?? amsterdam)
    }

    private func message(_ result: Result<DesktopWait, DesktopWait.Failure>) -> String? {
        if case .failure(let failure) = result { return failure.message }
        return nil
    }

    // S176
    func testMaxSecondsHasNoUpperBoundAndDefaultsToSixty() async throws {
        let now = date("2026-12-18T11:00:00Z")
        XCTAssertEqual(try parse(["max_seconds": 900]).get().maxSeconds, 900)
        XCTAssertEqual(try parse(["max_seconds": 86_400]).get().deadline, now.addingTimeInterval(86_400))
        XCTAssertEqual(try parse([:]).get().maxSeconds, 60)
        XCTAssertEqual(try parse(["until": "17:15"]).get().maxSeconds, nil, "with an end time and no max_seconds there is no other limit")
        for bad: Any in [0, -3, "soon"] {
            XCTAssertEqual(message(parse(["max_seconds": bad])), "max_seconds must be more than 0.")
        }
    }

    func testUntilIsAClockTimeTodayOrAnIsoDateTime() async throws {
        XCTAssertEqual(try parse(["until": "17:15"]).get().until, date("2026-12-18T16:15:00Z"), "17:15 in Amsterdam")
        XCTAssertEqual(try parse(["until": "17:15"], zone: newYork).get().until, date("2026-12-18T22:15:00Z"), "17:15 in New York is EST")
        XCTAssertEqual(try parse(["until": "2026-12-18T17:15:00+01:00"]).get().until, date("2026-12-18T16:15:00Z"))
        for bad in ["tomorrow", "25:00", "17", ""] {
            XCTAssertEqual(message(parse(["until": bad])), "until is a time like 17:15 or 2026-12-18T17:15:00+01:00.", bad)
        }
        let passed = try parse(["until": "06:00"]).get()
        let deadline = try XCTUnwrap(passed.deadline)
        XCTAssertLessThanOrEqual(deadline, date("2026-12-18T11:00:00Z"), "a time that has passed ends the wait at once")
    }

    func testAClockTimeAcrossADaylightSavingChange() async throws {
        // Amsterdam changes from CET to CEST at 02:00 local on 2026-03-29. 01:30 CET is 00:30Z, and 03:30 local is then CEST, 01:30Z.
        let now = date("2026-03-29T00:30:00Z")
        XCTAssertEqual(try parse(["until": "03:30"], now: now).get().until, date("2026-03-29T01:30:00Z"))
    }

    func testTheEarlierOfMaxSecondsAndUntilEndsTheWait() async throws {
        let now = date("2026-12-18T11:00:00Z")
        XCTAssertEqual(try parse(["max_seconds": 60, "until": "17:15"]).get().deadline, now.addingTimeInterval(60))
        XCTAssertEqual(try parse(["max_seconds": 86_400, "until": "17:15"]).get().deadline, date("2026-12-18T16:15:00Z"))
    }

    func testMinIntervalAndUnknownArguments() async throws {
        XCTAssertEqual(try parse([:]).get().minInterval, 0)
        XCTAssertEqual(try parse(["min_interval_seconds": 0]).get().minInterval, 0)
        XCTAssertEqual(try parse(["min_interval_seconds": 10]).get().minInterval, 10)
        XCTAssertEqual(try parse(["max_seconds": 5, "min_interval_seconds": 50]).get().minInterval, 50, "longer than the wait is allowed")
        XCTAssertEqual(message(parse(["min_interval_seconds": -1])), "min_interval_seconds cannot be negative.")
        for key in ["wake_on", "region", "settle_seconds", "seconds"] {
            XCTAssertEqual(message(parse([key: 5])), "wait takes max_seconds, until and min_interval_seconds.", key)
        }
    }

    // S182
    func testTheClockLine() async {
        let friday = date("2026-12-18T16:02:40Z")
        XCTAssertEqual(DesktopTaskClock.line(now: friday, started: date("2026-12-18T15:47:05Z"), timeZone: amsterdam),
                       "Time: Fri 2026-12-18 17:02 CET. Task started 16:47 (15 min ago).")
        XCTAssertEqual(DesktopTaskClock.line(now: date("2026-12-18T00:02:40Z"), started: date("2026-12-17T22:50:00Z"), timeZone: amsterdam),
                       "Time: Fri 2026-12-18 01:02 CET. Task started Thu 2026-12-17 23:50 (1 h 12 min ago).")
        XCTAssertTrue(DesktopTaskClock.line(now: friday, started: friday.addingTimeInterval(-20), timeZone: amsterdam).hasSuffix("(just now)."))
        XCTAssertEqual(DesktopTaskClock.line(now: date("2026-12-18T22:02:40Z"), started: date("2026-12-18T21:47:05Z"), timeZone: newYork),
                       "Time: Fri 2026-12-18 17:02 EST. Task started 16:47 (15 min ago).")
        XCTAssertTrue(DesktopTaskClock.line(now: date("2026-07-17T14:00:00Z"), started: date("2026-07-17T13:00:00Z"), timeZone: amsterdam).contains("16:00 CEST"))
        let kolkata = TimeZone(identifier: "Asia/Kolkata")!
        XCTAssertTrue(DesktopTaskClock.line(now: friday, started: friday, timeZone: kolkata).contains("GMT+5:30"))
    }

    // The agent, with a scripted screen and an injected clock.
    private final class Time: @unchecked Sendable {
        var value = Date(timeIntervalSince1970: 1_000_000)
        func sleep(_ seconds: TimeInterval) { value = value.addingTimeInterval(seconds) }
        var elapsed: TimeInterval { value.timeIntervalSince1970 - 1_000_000 }
    }

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private let time = Time()

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen)
        let time = time
        agent.now = { time.value }
        agent.sleeper = { time.sleep($0) }
        agent.timeZone = amsterdam
        agent.confirm = { _ in true }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func grey(_ patch: [Int: UInt8] = [:]) -> DesktopChangeSnapshot {
        var cells = [UInt8](repeating: 100, count: 1024)
        for (index, value) in patch { cells[index] = value }
        return DesktopChangeSnapshot(app: "", lines: [], pixels: DesktopPixelPrint(width: 32, height: 32, cells: cells))
    }

    private func waitResult(_ provider: FakeProvider) throws -> String {
        guard case .results(let results, _) = try XCTUnwrap(provider.histories.last?.last) else { throw XCTSkip("no results") }
        return try XCTUnwrap(results.first { $0.call.name == "wait" || $0.call.name.hasPrefix("wait_") }).outcome.text
    }

    // S180
    func testTheWaitSamplesOnceASecondAndSendsNoRequestUntilItWakes() async throws {
        let time = time
        screen.onChangeRead = { [unowned screen] in screen?.changeReads = [self.grey(time.elapsed >= 2 ? [5: 220] : [:])] }
        let provider = FakeProvider([[call("wait", ["max_seconds": 120])], [call("done", ["summary": "Seen."])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "tell me when it changes", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(provider.histories.count, 2, "one request before the wait, one after it woke")
        XCTAssertEqual(screen.changeReadCount, 4, "the baseline and one sample a second until the change had held still")
        let text = try waitResult(provider)
        XCTAssertTrue(text.hasPrefix("woke: change after 3 s.\n"), text)
    }

    // S213: the avatar learns that a wait runs and that it ended, so the next model request shows the thinking look again.
    func testTheAgentTellsTheAvatarWhileAWaitRuns() async throws {
        var seen: [Bool] = []
        agent.onWaiting = { seen.append($0) }
        let provider = FakeProvider([[call("wait", ["max_seconds": 3])], [call("done", ["summary": "Seen."])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "wait a bit", timing: DesktopTiming())
        XCTAssertEqual(seen, [true, false])
        XCTAssertFalse(agent.waitRunning)
    }

    func testAnUnknownNameIsAnErrorTellingTheModelToUseWait() async throws {
        let provider = FakeProvider([[call("wait_for_reply")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "wait", timing: DesktopTiming())
        let text = try waitResult(provider)
        XCTAssertTrue(text.hasPrefix("Unknown tool. Use wait."), text)
    }

    func testBadArgumentsStartNoWait() async throws {
        let provider = FakeProvider([[call("wait", ["seconds": 5])], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "wait", timing: DesktopTiming())
        XCTAssertEqual(try waitResult(provider), "error: wait takes max_seconds, until and min_interval_seconds.")
        XCTAssertEqual(screen.changeReadCount, 0, "nothing was watched")
    }

    // S181
    func testStopEndsTheWaitAndTheRequest() async {
        screen.changeReads = [grey()]
        screen.onChangeRead = { [unowned self] in if screen.changeReadCount == 3 { agent.stop(reason: "Esc") } }
        let provider = FakeProvider([[call("wait", ["max_seconds": 600])], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "wait", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertLessThan(time.elapsed, 5)
        XCTAssertEqual(provider.histories.count, 1)
    }

    // S183
    func testTheClockLineOpensEveryScreenAndIsNeverStored() async throws {
        screen.changeReads = [grey()]
        let provider = FakeProvider([[call("wait", ["max_seconds": 120])], [call("wait", ["max_seconds": 120])], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "watch", timing: DesktopTiming())
        XCTAssertGreaterThanOrEqual(provider.screens.count, 2)
        for block in provider.screens {
            XCTAssertTrue(block.text.hasPrefix("Time: "), block.text)
            XCTAssertTrue(block.text.contains("Task started"), block.text)
        }
        XCTAssertNotEqual(provider.screens[0].text.split(separator: "\n").first, provider.screens[1].text.split(separator: "\n").first,
                          "two clock lines a minute or more apart differ, and each request has its own")
        for messages in provider.histories {
            for message in messages {
                switch message {
                case .user(let text): XCTAssertFalse(text.contains("Time: "), "the head holds no clock line")
                case .assistant(let text, _, _): XCTAssertFalse(text.contains("Time: "))
                case .results(let results, let note):
                    XCTAssertFalse(note.contains("Time: "))
                    for result in results { XCTAssertFalse(result.outcome.text.contains("Time: ")) }
                }
            }
        }
    }

    // S184
    func testThereIsOneWaitToolAndTheOldOnesAreGone() async throws {
        let names = DesktopAgentTools.all.map(\.name)
        XCTAssertEqual(names.filter { $0.hasPrefix("wait") }, ["wait"])
        let tool = try XCTUnwrap(DesktopAgentTools.all.first { $0.name == "wait" })
        XCTAssertEqual(Set(tool.properties.keys), ["max_seconds", "until", "min_interval_seconds"])
        XCTAssertTrue(tool.required.isEmpty)
        XCTAssertTrue(tool.description.hasPrefix("Wait, with no model call, until the screen changes and holds still for about a second, the time is up, or the user speaks."))
        XCTAssertTrue(tool.description.hasSuffix("The result says why it woke (change, time up or voice) and what changed, and the current screen follows. Make it the last call of the turn."))
        XCTAssertEqual(DesktopAgentTools.afterStream, ["wait"])
        XCTAssertTrue(DesktopProgress.quiet.contains("wait"))
        XCTAssertFalse(DesktopProgress.quiet.contains("wait_for_reply"))
        XCTAssertTrue(DesktopHistory.answerTools.contains("wait"))
        XCTAssertEqual(DesktopStepTitle.title(for: call("wait")), "Waiting")
    }

    // S185
    func testThePromptHasTheWaitParagraphAndNoOldNames() async {
        let paragraph = "- Waiting is one tool, wait, with different settings. A page or app that loads: wait with max_seconds 10. A reply in a chat or terminal: max_seconds 120; it wakes when the text has stopped changing. The other side's move in a game: max_seconds 600. A playing video or a fast game: add min_interval_seconds, such as 10, so you are not woken every second. \"Watch me for 15 minutes\": wait with until set to the end time, then look at the screen, act if the task needs it, and wait again until the time is up. The user's voice always wakes a wait. Waiting costs nothing; act again only when something changed that matters for the task. For a time limit compare the time at the top of the screen with the task's start, and call done when the time is up."
        XCTAssertTrue(DesktopAgentPrompt.system.contains(paragraph))
        for gone in ["wait_for_reply", "wait_for_change", "up to 3 seconds"] { XCTAssertFalse(DesktopAgentPrompt.system.contains(gone), gone) }
    }

    // S186
    func testEachWaitIsOneLineInTheHelperLog() async throws {
        let time = time
        screen.onChangeRead = { [unowned screen] in screen?.changeReads = [self.grey(time.elapsed >= 1 ? [5: 220] : [:])] }
        let provider = FakeProvider([[call("wait", ["max_seconds": 600])], [call("wait", ["max_seconds": 5])], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        let timing = DesktopTiming()
        _ = await agent.run(transcript: "watch", timing: timing)
        let actions = agent.activity.entries(at: time.value).first?.actions ?? []
        XCTAssertEqual(actions.filter { $0.hasPrefix("Waited") }.count, 2, "\(actions)")
        XCTAssertTrue(actions.contains { $0.hasPrefix("Waited 2 s: woke on change") }, "\(actions)")
        XCTAssertTrue(actions.contains { $0.contains("woke on time up") }, "\(actions)")
        XCTAssertEqual(timing.rows.filter { $0.step == "action wait" }.map(\.note), ["change", "time up"])
    }
}
