import XCTest
@testable import IronPetCore

/// Talking to the helper while a task runs (feat 1325): the sentence the desktop app hears is stopped or paused by its words, the app
/// never takes its own voice for a command, and the helper's notices and questions are read aloud only with Speak replies on.
@MainActor
final class DesktopAgentTalkTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var runner: DesktopAgentRunner!
    private var provider: FakeProvider?
    private var config = Config()
    private var views: [DesktopAgentView] = []
    private var released = false
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try await super.setUp()
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.now = { [unowned self] in clock }
        config = Config()
        config.desktopControl.enabled = true
        runner = DesktopAgentRunner(agent: agent, config: { [unowned self] in config })
        runner.now = { [unowned self] in clock }
        runner.sleeper = { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        runner.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        runner.onChange = { [unowned self] view in views.append(view) }
    }

    override func tearDown() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// A task that stays in a step until the test lets it go.
    private func startRunningTask() async throws -> Task<Void, Never> {
        let started = expectation(description: "the step runs")
        released = false
        screen.performHook = { [unowned self] _ in
            started.fulfill()
            for _ in 0..<3000 where !released { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        provider = FakeProvider([[call("press", ["id": 2])], [call("done", ["summary": "Finished."])]])
        let task = try XCTUnwrap(runner.start(transcript: "press cancel"))
        await fulfillment(of: [started], timeout: 5)
        return task
    }

    // MARK: S1

    func testAStopWordHeardWhileATaskRunsStopsItAndAWaitWordPausesIt() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.resolve(stopEntries: DesktopInterruptWords.defaults.stop + ["halt"], waitEntries: DesktopInterruptWords.defaults.wait).lists
        runner.turnModeOn()
        let task = try await startRunningTask()

        let paused = await runner.heard(clip: Data("hold on".utf8), mime: "audio/wav")
        XCTAssertEqual(paused, .paused)
        XCTAssertEqual(agent.state, .paused)
        XCTAssertEqual(runner.view.mode, .paused)

        let stopped = await runner.heard(clip: Data("halt, that's enough".utf8), mime: "audio/wav")
        XCTAssertEqual(stopped, .stopped)
        released = true
        await task.value
        XCTAssertEqual(agent.currentTask?.ending, .stopped(by: .voice))
        XCTAssertFalse(agent.isRunning)
    }

    func testAnyOtherSentenceIsDroppedAndTheTaskKeepsRunning() async throws {
        runner.turnModeOn()
        let task = try await startRunningTask()
        let outcome = await runner.heard(clip: Data("open the calendar instead".utf8), mime: "audio/wav")
        XCTAssertEqual(outcome, .ignored)
        XCTAssertTrue(agent.isRunning)
        XCTAssertEqual(agent.state, .acting)
        runner.stop()
        released = true
        await task.value
    }

    func testNothingIsHeardWithTheModeOffOrWithNoTaskRunning() async throws {
        let off = await runner.heard(clip: Data("stop".utf8), mime: "audio/wav")
        XCTAssertEqual(off, .ignored)
        runner.turnModeOn()
        let idle = await runner.heard(clip: Data("stop".utf8), mime: "audio/wav")
        XCTAssertEqual(idle, .ignored, "with nothing running there is nothing to stop")
    }

    func testAWordTakenOutOfTheListsNoLongerStops() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.resolve(stopEntries: ["halt"], waitEntries: ["hold on"]).lists
        runner.turnModeOn()
        let task = try await startRunningTask()
        let outcome = await runner.heard(clip: Data("stop".utf8), mime: "audio/wav")
        XCTAssertEqual(outcome, .ignored)
        XCTAssertTrue(agent.isRunning)
        runner.stop()
        released = true
        await task.value
    }

    // MARK: S4

    func testTheAppsOwnVoiceIsNeverTakenForAStopWord() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        runner.turnModeOn()
        let task = try await startRunningTask()
        // The helper reads this line aloud, and the microphone hears it back.
        let line = "Stop the music when the song ends"
        agent.echo.began(line, at: clock)
        let outcome = await runner.heard(clip: Data(line.utf8), mime: "audio/wav")
        XCTAssertEqual(outcome, .ownVoice)
        XCTAssertTrue(agent.isRunning, "the task keeps running")
        XCTAssertEqual(agent.state, .acting)
        // Once the line is over and its tail has passed, the same words are the user's.
        agent.echo.ended(at: clock)
        clock = clock.addingTimeInterval(DesktopEchoGuard.tail + DesktopEchoGuard.lag + 1)
        let later = await runner.heard(clip: Data("stop".utf8), mime: "audio/wav")
        XCTAssertEqual(later, .stopped)
        released = true
        await task.value
    }

    // MARK: S3

    private func endTaskAndReadView(_ words: String = "press cancel") async throws -> DesktopAgentView {
        provider = FakeProvider([[call("press", ["id": 2])], [call("done", ["summary": "Cancelled the review. More text follows."])]])
        let task = try XCTUnwrap(runner.start(transcript: words))
        await task.value
        return try XCTUnwrap(views.last { $0.card != nil })
    }

    func testTheViewCarriesNoLineToSpeakWhileSpeakRepliesIsOff() async throws {
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        XCTAssertFalse(config.desktopControl.speakReplies, "the Mac's default")
        _ = try await endTaskAndReadView()
        XCTAssertTrue(views.allSatisfy { $0.speak == nil })
        XCTAssertFalse(agent.echo.isSpeaking)
    }

    func testTheNoticeAtTheEndOfATaskIsSpokenWhenSpeakRepliesIsOnAndASpeechModelIsSet() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        _ = try await endTaskAndReadView()
        let spoken = try XCTUnwrap(views.compactMap(\.speak).last)
        let card = try XCTUnwrap(views.compactMap(\.card).last)
        XCTAssertEqual(spoken.text, card.text, "the card's own words are read")
        XCTAssertEqual(runner.speechText(id: spoken.id), spoken.text)
        XCTAssertEqual(runner.view.json(part: "state")["speak"] as? [String: AnyHashable], ["id": spoken.id, "text": spoken.text])
        XCTAssertTrue(agent.echo.isSpeaking, "the line is marked as playing")
        runner.speechEnded(id: spoken.id)
        XCTAssertFalse(agent.echo.isSpeaking, "and ends when the app says so")
    }

    func testWithNoSpeechModelNothingIsSpokenEvenWithSpeakRepliesOn() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = ""
        _ = try await endTaskAndReadView()
        XCTAssertTrue(views.allSatisfy { $0.speak == nil })
    }

    func testAQuestionOnTheCardIsSpokenWhenSpeakRepliesIsOn() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [call("done", ["summary": "Done."])]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        let question = try XCTUnwrap(runner.view.card?.text)
        XCTAssertEqual(runner.view.speak?.text, question)
        runner.approve()
        await task.value
    }

    func testTheQuestionIsNotSpokenWithSpeakRepliesOff() async throws {
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [call("done", ["summary": "Done."])]])
        let task = try XCTUnwrap(runner.start(transcript: "cancel the review"))
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }
        XCTAssertNil(runner.view.speak)
        runner.approve()
        await task.value
    }

    func testALineIsEndedAfterTheLimitEvenIfTheAppNeverSaysSo() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        var limits: [TimeInterval] = []
        runner.sleeper = { seconds in limits.append(seconds) }
        _ = try await endTaskAndReadView()
        try await waitUntil("the limit passed") { !self.agent.echo.isSpeaking }
        XCTAssertTrue(limits.contains(DesktopAgentRunner.speechLimit))
    }

    func testTurningTheModeOffEndsALineThatStillPlays() async throws {
        config.desktopControl.speakReplies = true
        config.speech.model = "mlx-community/Kokoro-82M-bf16"
        runner.turnModeOn()
        _ = try await endTaskAndReadView()
        XCTAssertTrue(agent.echo.isSpeaking)
        runner.turnModeOff(.shortcut)
        XCTAssertFalse(agent.echo.isSpeaking)
    }
}
