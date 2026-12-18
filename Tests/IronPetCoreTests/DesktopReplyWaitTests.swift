import XCTest
@testable import IronPetCore

/// A clock a test moves by sleeping, so waits of 60 s take no time.
// @unchecked: only the test's own task and the injected sleeper touch it, one at a time.
private final class FakeClock: @unchecked Sendable {
    var time = Date(timeIntervalSince1970: 1_000)
    func sleep(_ seconds: TimeInterval) { time = time.addingTimeInterval(seconds) }
    var elapsed: TimeInterval { time.timeIntervalSince1970 - 1_000 }
}

final class DesktopReplyWatcherTests: XCTestCase {
    private func lines(_ text: [String]) -> DesktopLines { DesktopLines(app: "chat", lines: text) }
    func testReturnsTheFullNewTextOnceItHasBeenStableFor2Seconds() async {
        let clock = FakeClock()
        var reads = 0
        let outcome = await DesktopReplyWatcher.watch(
            limit: 60,
            read: { _ in
                reads += 1
                switch clock.elapsed {
                case ..<1: return self.lines(["Old message"])
                case ..<2: return self.lines(["Old message", "Build is"])
                case ..<3: return self.lines(["Old message", "Build is", "green, 412 tests passed."])
                default: return self.lines(["Old message", "Build is", "green, 412 tests passed."])
                }
            },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .settled)
        XCTAssertEqual(outcome.lines, ["Build is", "green, 412 tests passed."])
        XCTAssertTrue(outcome.text.contains("Build is\ngreen, 412 tests passed."))
        XCTAssertGreaterThanOrEqual(clock.elapsed, 2 + 2, "the last change was at 2 s, then 2 s of quiet")
        XCTAssertLessThan(clock.elapsed, 5)
        XCTAssertGreaterThan(reads, 5, "read every 0.4 s")
    }

    func testClocksAndCountersAreNotAReply() async {
        let clock = FakeClock()
        let outcome = await DesktopReplyWatcher.watch(
            limit: 10,
            read: { _ in self.lines(["Running for \(Int(clock.elapsed))s", "Old"]) },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .timedOut)
        XCTAssertTrue(outcome.lines.isEmpty)
    }
    func testNoNewTextEndsAtTheDefaultLimitWithANoReplyResult() async {
        let clock = FakeClock()
        let outcome = await DesktopReplyWatcher.watch(
            limit: DesktopReplyWatcher.limit(from: nil), read: { _ in self.lines(["Old"]) },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .timedOut)
        XCTAssertEqual(outcome.text, "No reply: no new text appeared in 60 seconds.")
        XCTAssertEqual(clock.elapsed, 60, accuracy: 0.5)
    }

    func testTheLimitIsAtLeast3AndHasNoUpperBound() {
        XCTAssertEqual(DesktopReplyWatcher.limit(from: nil), 60)
        XCTAssertEqual(DesktopReplyWatcher.limit(from: 120), 120)
        XCTAssertEqual(DesktopReplyWatcher.limit(from: 900), 900)
        XCTAssertEqual(DesktopReplyWatcher.limit(from: 0), 3)
    }

    func testTextThatKeepsChangingEndsAtTheLimitWithWhatIsThere() async {
        let clock = FakeClock()
        let outcome = await DesktopReplyWatcher.watch(
            limit: 20, read: { _ in self.lines(["Old", String(repeating: "x", count: Int(clock.elapsed / 0.4) + 1)]) },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .timedOut)
        XCTAssertTrue(outcome.text.hasPrefix("Time limit reached"))
    }
    func testAStopEndsTheWait() async {
        let clock = FakeClock()
        let outcome = await DesktopReplyWatcher.watch(
            limit: 60, read: { _ in self.lines(["Old"]) },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { clock.elapsed > 3 })
        XCTAssertEqual(outcome.ending, .stopped)
        XCTAssertLessThan(clock.elapsed, 4)
    }

    func testNoWindowFailsAtOnce() async {
        let clock = FakeClock()
        let outcome = await DesktopReplyWatcher.watch(limit: 60, read: { _ in nil }, now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .noWindow)
        XCTAssertEqual(clock.elapsed, 0)
    }

    func testReadsStayOnTheFirstAppAndSayWhenTheUserLeft() async {
        let clock = FakeClock()
        var asked: [String?] = []
        let outcome = await DesktopReplyWatcher.watch(
            limit: 5,
            read: { app in
                asked.append(app)
                if app == nil { return clock.elapsed > 0 ? DesktopLines(app: "mail", lines: []) : DesktopLines(app: "chat", lines: ["Old"]) }
                return DesktopLines(app: "chat", lines: ["Old", "Reply"])
            },
            now: { clock.time }, sleep: { clock.sleep($0) }, shouldStop: { false })
        XCTAssertEqual(outcome.ending, .settled)
        XCTAssertTrue(outcome.leftApp)
        XCTAssertTrue(outcome.text.contains("The user is in another app now"))
        XCTAssertEqual(asked.dropFirst().dropLast().compactMap { $0 }.first, "chat")
    }

    func testTextLinesTakesStaticTextHeadingsAndTextAreasAndSkipsPasswordsAndHidden() {
        let tree = AXNode(role: "Window", children: [
            AXNode(role: "StaticText", value: "Hello\n\n there "),
            AXNode(role: "Heading", value: "Title"),
            AXNode(role: "TextArea", value: "Draft"),
            AXNode(role: "TextArea", subrole: "SecureTextField", value: "hunter2"),
            AXNode(role: "StaticText", value: "Secret", hidden: true),
            AXNode(role: "Button", title: "OK"),
        ])
        XCTAssertEqual(DesktopReplyWatcher.textLines(in: tree), ["Hello", "there", "Title", "Draft"])
    }
}
final class DesktopInputGuardGraceTests: XCTestCase {
    func testMouseMovesWithin2SecondsOfAnAnswerDoNotPauseButLaterOnesDo() {
        var guardian = DesktopInputGuard()
        let answered = Date(timeIntervalSince1970: 100)
        guardian.confirmed(at: answered)
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 500), at: answered.addingTimeInterval(1.9), running: true, confirming: false), .none)
        XCTAssertEqual(guardian.handle(.mouseDown, at: answered.addingTimeInterval(1.9), running: true, confirming: false), .none)
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 500), at: answered.addingTimeInterval(2.1), running: true, confirming: false), .pause)
    }

    func testTypingStillPausesRightAfterAnAnswer() {
        var guardian = DesktopInputGuard()
        let answered = Date(timeIntervalSince1970: 100)
        guardian.confirmed(at: answered)
        XCTAssertEqual(guardian.handle(.key(code: 0), at: answered.addingTimeInterval(0.5), running: true, confirming: false), .pause)
    }

    func testNothingPausesWhileWaitingButEscTwiceStops() {
        var guardian = DesktopInputGuard()
        let start = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(guardian.handle(.key(code: 0), at: start, running: true, confirming: false, waiting: true), .none)
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 500), at: start, running: true, confirming: false, waiting: true), .none)
        XCTAssertEqual(guardian.handle(.key(code: 53), at: start, running: true, confirming: false, waiting: true), .none)
        XCTAssertEqual(guardian.handle(.key(code: 53), at: start.addingTimeInterval(0.3), running: true, confirming: false, waiting: true), .stop)
    }
}

@MainActor
final class DesktopReplyWaitAgentTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private let clock = FakeClock()

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen)
        let clock = clock
        agent.now = { clock.time }
        agent.sleeper = { clock.sleep($0) }
        agent.confirm = { _ in true }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func reply() {
        let clock = clock
        screen.textReads = [DesktopLines(app: "chat", lines: ["Old"])]
        screen.onTextRead = { [unowned screen] in
            screen?.textReads = [DesktopLines(app: "chat", lines: clock.elapsed < 1 ? ["Old"] : ["Old", "All tests pass."])]
        }
    }

    /// the model gets the text in full, and the wait makes no model call.
    func testTheModelGetsTheReplyAndMakesNoCallWhileWaiting() async throws {
        reply()
        let provider = FakeProvider([[call("type_text", ["text": "status?", "submit": true, "needs_confirmation": false]), call("wait_for_reply")],
                                     [call("done", ["summary": "Tests pass."])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "ask the agent for its status", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Tests pass.")
        XCTAssertEqual(provider.histories.count, 2, "one model call before the wait, one after")
        guard case .results(let results, _) = try XCTUnwrap(provider.histories.last?.last) else { return XCTFail("no results") }
        XCTAssertTrue(results.last?.outcome.text.contains("New text in the window:\nAll tests pass.") ?? false)
        XCTAssertEqual(screen.performed.map(\.name), ["type_text"], "the wait is not an action on the screen")
    }

    func testCallsAfterTheWaitInTheSameTurnDoNotRun() async throws {
        reply()
        let provider = FakeProvider([[call("wait_for_reply"), call("done", ["summary": "Guess."])], [call("done", ["summary": "Real answer."])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "ask", timing: DesktopTiming())
        XCTAssertEqual(result.summary, "Real answer.")
    }
    func testNoReplyComesBackAsNoReply() async throws {
        screen.textReads = [DesktopLines(app: "chat", lines: ["Old"])]
        let provider = FakeProvider([[call("wait_for_reply", ["seconds": 500])], [call("done", ["summary": "No answer."])]])
        agent.makeProvider = { provider }
        _ = await agent.run(transcript: "ask", timing: DesktopTiming())
        guard case .results(let results, _) = try XCTUnwrap(provider.histories.last?.last) else { return XCTFail("no results") }
        XCTAssertTrue(results.first?.outcome.text.hasPrefix("No reply: no new text appeared in 500 seconds.") == true, results.first?.outcome.text ?? "")
        XCTAssertEqual(clock.elapsed, 500, accuracy: 1)
    }
    func testEscTwiceStopsTheWaitAndTheUsersInputDoesNotPauseIt() async {
        screen.textReads = [DesktopLines(app: "chat", lines: ["Old"])]
        let provider = FakeProvider([[call("wait_for_reply")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        screen.onTextRead = { [unowned self] in
            guard screen.textReadCount == 3 else { return }
            agent.receive(.mouseMoved(distance: 900))
            agent.receive(.key(code: 0))
            XCTAssertNotEqual(agent.state, .paused)
        }
        let finish = Task { @MainActor in
            while self.screen.textReadCount < 6 { try? await Task.sleep(nanoseconds: 1_000_000) }
            self.agent.receive(.key(code: 53))
            self.agent.receive(.key(code: 53))
        }
        let slowClock = clock
        agent.sleeper = { slowClock.sleep($0); try? await Task.sleep(nanoseconds: 2_000_000) }
        let result = await agent.run(transcript: "ask", timing: DesktopTiming())
        await finish.value
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertLessThan(clock.elapsed, 60)
        XCTAssertEqual(provider.histories.count, 1)
    }

    /// The shortcut calls `stop` on a running request, which ends the wait.
    func testTheShortcutStopsTheWait() async {
        screen.textReads = [DesktopLines(app: "chat", lines: ["Old"])]
        let provider = FakeProvider([[call("wait_for_reply")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        screen.onTextRead = { [unowned self] in if screen.textReadCount == 3 { agent.stop(reason: "shortcut") } }
        let result = await agent.run(transcript: "ask", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .stopped)
        XCTAssertLessThan(clock.elapsed, 5)
        XCTAssertEqual(provider.histories.count, 1)
    }

    /// The live session starts the request behind a gate. The wait works once the gate is released.
    func testTheWaitWorksForARequestFromTheLiveSession() async throws {
        reply()
        let gate = DesktopActionGate()
        gate.release()
        let provider = FakeProvider([[call("wait_for_reply")], [call("done", ["summary": "Passes."])]])
        agent.makeProvider = { provider }
        let result = await agent.run(transcript: "ask the agent", timing: DesktopTiming(), gate: gate)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Passes.")
    }

    func testTalkingOnDuringALiveWaitDropsTheRequest() async {
        screen.textReads = [DesktopLines(app: "chat", lines: ["Old"])]
        let gate = DesktopActionGate()
        gate.release()
        let provider = FakeProvider([[call("wait_for_reply")], [call("done", ["summary": "x"])]])
        agent.makeProvider = { provider }
        screen.onTextRead = { [unowned self] in if screen.textReadCount == 3 { agent.stop(reason: "you kept talking"); gate.drop() } }
        let result = await agent.run(transcript: "ask", timing: DesktopTiming(), gate: gate)
        XCTAssertEqual(result.kind, .ignored)
        XCTAssertEqual(provider.histories.count, 1)
    }

    /// the mouse right after a yes does not pause.
    func testTheMouseRightAfterAYesDoesNotPauseTheAgent() async {
        let provider = FakeProvider([[call("press", ["id": 1]), call("press", ["id": 2])], [call("done", ["summary": "ok"])]])
        agent.makeProvider = { provider }
        screen.during = { [unowned self] c in
            guard screen.performed.count == 1 else { return }
            agent.receive(.mouseMoved(distance: 500))
            XCTAssertNotEqual(agent.state, .paused, "within 2 s of the answer")
            clock.sleep(2.5)
            agent.receive(.mouseMoved(distance: 500))
            XCTAssertEqual(agent.state, .paused, "after 2 s")
            agent.resume()
        }
        let result = await agent.run(transcript: "submit", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
    }
}
