import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

@MainActor
private final class FakeMic: ConversationListening {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    private(set) var started = false
    private(set) var startCount = 0
    private(set) var stopped = false
    private(set) var stopCount = 0
    private(set) var cuts = 0

    func start() throws { started = true; startCount += 1 }
    func stop() { stopped = true; stopCount += 1 }
    func cutNow() { cuts += 1 }

    func startTalking() { onEvent?(.speechStarted) }
    func finishTalking(_ text: String) { onEvent?(.utterance(Data(text.utf8))) }
}

@MainActor
final class SpokenMessageRecorderTests: XCTestCase {
    private var recorder: SpokenMessageRecorder!
    private var mic: FakeMic!
    private var messages: [String] = []
    private var failures: [String] = []
    private var started = 0
    private var ended = 0
    /// Silence timers fire when the test calls `elapse()`.
    private var elapse: (() -> Void)?
    private var sleeps: [TimeInterval] = []

    override func setUp() async throws {
        recorder = SpokenMessageRecorder()
        mic = FakeMic()
        messages = []
        failures = []
        started = 0
        ended = 0
        recorder.microphoneAllowed = { true }
        recorder.makeMic = { [unowned self] in mic }
        recorder.transcribe = { wav in String(decoding: wav, as: UTF8.self) }
        sleeps = []
        recorder.endPauseSeconds = { 2.5 }
        recorder.silenceSleep = { [unowned self] seconds in
            sleeps.append(seconds)
            try await withCheckedThrowingContinuation { (gate: CheckedContinuation<Void, Error>) in
                elapse = { [unowned self] in elapse = nil; gate.resume() }
            }
        }
        recorder.quietCheckInterval = 3600
        recorder.onMessage = { [unowned self] in messages.append($0) }
        recorder.onFailure = { [unowned self] in failures.append($0) }
        recorder.onStarted = { [unowned self] in started += 1 }
        recorder.onEnded = { [unowned self] in ended += 1 }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    private func listen() async {
        recorder.press()
        await settle()
    }

    func testPressListensThenASilenceEndedUtteranceIsSentAsOneMessage() async {
        await listen()
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertTrue(mic.started)
        XCTAssertEqual(started, 1)
        mic.startTalking()
        mic.finishTalking("what changed in the last hour")
        await settle()
        XCTAssertEqual(messages, [], "a short pause does not send yet")
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["what changed in the last hour"])
        XCTAssertEqual(recorder.state, .listening, "the conversation goes on while the reply is written")
        XCTAssertTrue(mic.stopped, "the microphone closes once the message is complete, then opens again")
        XCTAssertEqual(ended, 0)
    }

    func testAShortPauseInTheMiddleKeepsOneMessage() async {
        await listen()
        mic.startTalking()
        mic.finishTalking("what changed")
        await settle()
        mic.startTalking()
        mic.finishTalking("in the last hour")
        await settle()
        XCTAssertEqual(messages, [])
        XCTAssertEqual(recorder.state, .listening)
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["what changed in the last hour"])
    }

    func testTheMessageIsSentAfterTheConfiguredEndPause() async {
        recorder.endPauseSeconds = { 4 }
        await listen()
        mic.startTalking()
        mic.finishTalking("hello")
        await settle()
        XCTAssertEqual(sleeps.last, 4)
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["hello"])
    }

    func testTheDefaultEndPauseIsTwoAndAHalfSeconds() {
        XCTAssertEqual(Config().voiceMode.endPauseSeconds, 2.5)
    }

    // MARK: Desktop agent (S6)

    func testTheDesktopAgentEndsTheMessageAfterNineTenthsOfASecondByDefault() async {
        let desktop = Config.DesktopControl()
        XCTAssertEqual(desktop.agentEndPauseSeconds, 0.9, "the default is not chat's 2.5 s")
        recorder.endPauseSeconds = { desktop.agentEndPauseSeconds }
        await listen()
        mic.startTalking()
        mic.finishTalking("scroll down")
        await settle()
        XCTAssertEqual(sleeps.last, 0.9)
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["scroll down"])
    }

    func testChangingTheDesktopSettingChangesTheEndPause() async {
        var desktop = Config.DesktopControl()
        recorder.endPauseSeconds = { desktop.agentEndPauseSeconds }
        desktop.agentEndPauseSeconds = 1.4
        await listen()
        mic.startTalking()
        mic.finishTalking("open Safari")
        await settle()
        XCTAssertEqual(sleeps.last, 1.4)
    }

    func testARecordingForOneRequestEndsWithItsMessageInsteadOfListeningAgain() async {
        recorder.endsAfterMessage = true
        await listen()
        mic.startTalking()
        mic.finishTalking("new tab")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["new tab"])
        XCTAssertEqual(recorder.state, .idle, "no second message is waited for")
        XCTAssertEqual(ended, 1)
        XCTAssertFalse(recorder.isActive)
    }

    func testTheDesktopEndPauseIsKeptInItsRange() {
        var config = Config()
        config.desktopControl.agentEndPauseSeconds = 0.01
        XCTAssertEqual(config.sanitized().desktopControl.agentEndPauseSeconds, 0.3)
        config.desktopControl.agentEndPauseSeconds = 99
        XCTAssertEqual(config.sanitized().desktopControl.agentEndPauseSeconds, 5)
        config.desktopControl.agentEndPauseSeconds = .nan
        XCTAssertEqual(config.sanitized().desktopControl.agentEndPauseSeconds, 0.9)
    }

    func testTheDesktopShortcutDoesNotClashWithAnotherDefault() {
        let defaults = Config.Hotkeys()
        XCTAssertEqual(defaults.desktopAgent, "ctrl+opt+d")
        let others = [defaults.chat, defaults.captureWindow, defaults.captureRegion, defaults.voice, defaults.voiceMode, defaults.dictation,
                      defaults.replyDraft, defaults.meeting, defaults.copyVersion].filter { !$0.isEmpty }
        XCTAssertFalse(others.contains(defaults.desktopAgent))
        XCTAssertNotNil(Shortcut(defaults.desktopAgent))
    }

    func testTheDesktopShortcutIsRegisteredOnlyWithDesktopControlAndVoiceOn() {
        var config = Config()
        XCTAssertNil(DesktopAgentController.hotkey(in: config), "desktop control is off by default")
        config.desktopControl.enabled = true
        config.voice.enabled = true
        XCTAssertEqual(DesktopAgentController.hotkey(in: config), "ctrl+opt+d")
        config.voice.enabled = false
        XCTAssertNil(DesktopAgentController.hotkey(in: config))
        config.voice.enabled = true
        config.hotkeys.desktopAgent = ""
        XCTAssertNil(DesktopAgentController.hotkey(in: config))
    }

    func testAnOlderConfigFileGetsTheDesktopDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try #"{"desktopControl":{"enabled":true},"hotkeys":{"chat":"cmd+opt+h"}}"#.write(to: file, atomically: true, encoding: .utf8)
        let loaded = Config.load(from: file).config
        XCTAssertTrue(loaded.desktopControl.enabled)
        XCTAssertEqual(loaded.desktopControl.agentEndPauseSeconds, 0.9)
        XCTAssertEqual(loaded.hotkeys.desktopAgent, "ctrl+opt+d")
    }

    func testSecondPressAfterAPauseSendsEverythingSaidAtOnce() async {
        await listen()
        mic.startTalking()
        mic.finishTalking("one")
        await settle()
        recorder.press()
        await settle()
        XCTAssertEqual(messages, ["one"])
    }

    func testSecondPressWhileSpeakingEndsTheUtteranceAndSendsIt() async {
        await listen()
        mic.startTalking()
        recorder.press()
        XCTAssertEqual(mic.cuts, 1)
        mic.finishTalking("send this now")
        await settle()
        XCTAssertEqual(messages, ["send this now"])
    }

    func testSecondPressWhileSpeakingSendsEarlierUtterancesToo() async {
        await listen()
        mic.startTalking()
        mic.finishTalking("first")
        await settle()
        mic.startTalking()
        recorder.press()
        mic.finishTalking("second")
        await settle()
        XCTAssertEqual(messages, ["first second"])
    }

    func testSecondPressBeforeAnyWordDiscardsTheRecording() async {
        await listen()
        recorder.press()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(messages, [])
        XCTAssertTrue(mic.stopped)
    }

    func testEscapeDiscardsWhatWasSaid() async {
        await listen()
        mic.startTalking()
        recorder.cancel()
        mic.finishTalking("too late")
        await settle()
        XCTAssertEqual(messages, [])
        XCTAssertEqual(recorder.state, .idle)
    }

    func testSilenceNeverEndsVoiceMode() async {
        await listen()
        await settle()
        XCTAssertTrue(sleeps.isEmpty, "no silence timer is armed")
        elapse?()
        await settle()
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertEqual(ended, 0)
        await say("hello")
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .listening)
        elapse?()
        await settle()
        XCTAssertEqual(recorder.state, .listening, "silence after a reply keeps listening too")
        XCTAssertEqual(ended, 0)
    }

    private func say(_ text: String) async {
        mic.startTalking()
        mic.finishTalking(text)
        await settle()
        elapse?()
        await settle()
    }

    func testTheMicrophoneOpensWhileThePetReadsAndGetsTheRaisedBar() async {
        var speaking = true
        recorder.isSpeaking = { speaking }
        await listen()
        XCTAssertTrue(mic.playback, "the bar is raised from the start when the pet is already reading")
        await say("status?")
        XCTAssertEqual(recorder.state, .listening, "listening goes on while the reply is read")
        XCTAssertEqual(mic.startCount, 2)
        recorder.turnEnded(failed: false)
        XCTAssertEqual(mic.startCount, 2, "no third microphone")
        XCTAssertTrue(mic.playback)
        speaking = false
        recorder.speechEnded()
        XCTAssertFalse(mic.playback, "the normal bar again once the pet is quiet")
        XCTAssertEqual(ended, 0)
    }

    func testListensAgainAtOnceWhenTheReplyIsNotRead() async {
        await listen()
        await say("status?")
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertEqual(mic.startCount, 2)
    }

    func testTheNextMessageGoesOutAndIsFollowedByListeningAgain() async {
        await listen()
        await say("first")
        recorder.turnEnded(failed: false)
        await say("second")
        XCTAssertEqual(messages, ["first", "second"])
        XCTAssertEqual(recorder.state, .listening)
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertEqual(mic.startCount, 3)
    }

    func testEscapeInAnyStateEndsVoiceModeForGood() async {
        recorder.isSpeaking = { true }
        await listen()
        await say("one")
        recorder.turnEnded(failed: false)
        recorder.cancel()
        XCTAssertEqual(recorder.state, .idle)
        recorder.isSpeaking = { false }
        recorder.speechEnded()
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(mic.startCount, 2, "once for the message, once while the turn ran")
        XCTAssertEqual(ended, 1)
        // While transcribing: nothing is sent and nothing resumes.
        recorder.transcribe = { _ in try await Task.sleep(for: .seconds(10)); return "late" }
        await listen()
        await say("two")
        XCTAssertEqual(recorder.state, .transcribing)
        recorder.cancel()
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(messages, ["one"])
    }

    func testAFailedTurnEndsVoiceMode() async {
        await listen()
        await say("one")
        recorder.turnEnded(failed: true)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(mic.startCount, 2, "opened once to hear the message and once while the turn ran")
    }

    func testACallStartingDuringTheReplyEndsVoiceMode() async {
        await listen()
        await say("one")
        recorder.quietReason = { "a call" }
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(failures, ["Stopped listening: a call started."])
        XCTAssertEqual(mic.startCount, 2)
    }

    // MARK: Speech while a turn runs

    func testListensAgainRightAfterSendingSoSpeechDuringTheTurnIsSent() async {
        await listen()
        await say("first")
        XCTAssertEqual(recorder.state, .listening, "the turn is still running")
        XCTAssertEqual(mic.startCount, 2)
        await say("second")
        XCTAssertEqual(messages, ["first", "second"], "both go out in the order spoken, before the turn ends")
    }

    func testThreeMessagesDuringOneRunningTurnArriveInOrderAndListeningGoesOn() async {
        await listen()
        for text in ["one", "two", "three"] {
            await say(text)
            XCTAssertEqual(recorder.state, .listening, "still listening after \(text)")
        }
        XCTAssertEqual(messages, ["one", "two", "three"])
        XCTAssertEqual(ended, 0)
        XCTAssertEqual(mic.startCount, 4)
    }

    func testTheMicrophoneStaysOpenWhileThePetReads() async {
        recorder.isSpeaking = { true }
        await listen()
        await say("first")
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertEqual(mic.startCount, 2)
    }

    func testThePetStartingToReadRaisesTheBarWithoutClosingTheMicrophone() async {
        var speaking = false
        recorder.isSpeaking = { speaking }
        await listen()
        await say("first")
        XCTAssertFalse(mic.playback)
        let stopsBefore = mic.stopCount
        speaking = true
        recorder.speechEnded()
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertTrue(mic.playback)
        XCTAssertEqual(mic.stopCount, stopsBefore, "the microphone stays open")
    }

    func testThePetStartingToReadWhileTheUserTalksStopsTheReading() async {
        var speaking = false
        var stops = 0
        recorder.isSpeaking = { speaking }
        recorder.stopSpeech = { stops += 1; speaking = false }
        await listen()
        await say("first")
        mic.startTalking()
        speaking = true
        recorder.speechEnded()
        XCTAssertEqual(stops, 1, "the user has the floor")
        XCTAssertEqual(recorder.state, .listening)
        mic.finishTalking("and also")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["first", "and also"])
    }

    // MARK: Barge-in

    func testTheUserSpeakingOverTheReplyStopsItAndTheirWordsAreTheNextMessage() async {
        var speaking = true
        var stops = 0
        recorder.isSpeaking = { speaking }
        recorder.stopSpeech = { stops += 1; speaking = false }
        await listen()
        mic.startTalking()
        XCTAssertEqual(stops, 1, "playback stops on the first voiced event")
        XCTAssertFalse(mic.playback)
        mic.finishTalking("stop, I meant tomorrow")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["stop, I meant tomorrow"])
    }

    func testBargeInDuringAStreamedReplyStopsOnceAndKeepsListening() async {
        var speaking = true
        var stops = 0
        recorder.isSpeaking = { speaking }
        recorder.stopSpeech = { stops += 1; speaking = false }
        await listen()
        await say("first")
        mic.startTalking()
        XCTAssertEqual(stops, 1)
        mic.finishTalking("never mind")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["first", "never mind"], "queued, in the order spoken, while the first turn runs")
        XCTAssertEqual(stops, 1)
    }

    func testSpeechWithNoReplyPlayingStopsNothing() async {
        var stops = 0
        recorder.stopSpeech = { stops += 1 }
        await listen()
        mic.startTalking()
        XCTAssertEqual(stops, 0)
    }

    func testBargeInThenTurnEndingKeepsTheQueuedMessage() async {
        var speaking = true
        recorder.isSpeaking = { speaking }
        recorder.stopSpeech = { speaking = false }
        await listen()
        await say("first")
        mic.startTalking()
        recorder.turnEnded(failed: false)
        mic.finishTalking("second")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, ["first", "second"], "speech during the running turn is not lost")
    }

    func testTheTurnEndingWhileListeningKeepsListening() async {
        await listen()
        await say("first")
        let opened = mic.startCount
        recorder.turnEnded(failed: false)
        XCTAssertEqual(recorder.state, .listening)
        XCTAssertEqual(mic.startCount, opened, "the microphone is not opened a second time")
    }

    func testAReplyWithNoSpokenMessageDoesNotStartListening() async {
        recorder.turnEnded(failed: false)
        recorder.speechEnded()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(mic.startCount, 0)
    }

    func testPressWhileThePetReadsWithNothingSaidEndsVoiceMode() async {
        recorder.isSpeaking = { true }
        await listen()
        await say("one")
        recorder.press()
        XCTAssertEqual(recorder.state, .idle, "the controller cuts the reading first, so a press that reaches the recorder is a plain stop")
    }

    func testADiscardedBlipKeepsListening() async {
        await listen()
        mic.startTalking()
        mic.onEvent?(.discarded)
        await settle()
        XCTAssertEqual(recorder.state, .listening)
    }

    func testDuringACallItDoesNotListen() async {
        recorder.quietReason = { "a call" }
        await listen()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertFalse(mic.started)
        XCTAssertEqual(failures, ["Voice doesn't listen during a call."])
    }

    func testNoMicrophoneAccessIsReported() async {
        recorder.microphoneAllowed = { false }
        await listen()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertTrue(failures.first?.contains("Microphone") == true)
    }

    func testFailedTranscriptionIsReportedAndSendsNothing() async {
        struct Down: LocalizedError { var errorDescription: String? { "server down" } }
        recorder.transcribe = { _ in throw Down() }
        await listen()
        mic.startTalking()
        mic.finishTalking("hello")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, [])
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertTrue(failures.first?.contains("server down") == true)
    }

    func testAnEmptyTranscriptSendsNothing() async {
        recorder.transcribe = { _ in "  " }
        await listen()
        mic.startTalking()
        mic.finishTalking("hello")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(messages, [])
        XCTAssertEqual(failures, ["I didn't catch that."])
    }

    func testPressWhileTranscribingDoesNothing() async {
        recorder.transcribe = { _ in try await Task.sleep(for: .seconds(10)); return "late" }
        await listen()
        mic.startTalking()
        mic.finishTalking("hello")
        await settle()
        elapse?()
        await settle()
        XCTAssertEqual(recorder.state, .transcribing)
        recorder.press()
        XCTAssertEqual(recorder.state, .transcribing)
        recorder.cancel()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(messages, [])
    }

    func testTheMicrophoneFailingEndsListening() async {
        await listen()
        mic.onEvent?(.failed("The microphone stopped."))
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(failures, ["The microphone stopped."])
    }

    func testTheShortcutIsRegisteredOnlyWithVoiceNotesOn() {
        var config = Config()
        XCTAssertNil(SpokenMessageController.hotkey(in: config))
        config.voice.enabled = true
        XCTAssertEqual(SpokenMessageController.hotkey(in: config), "ctrl+shift+v")
        config.hotkeys.voiceMode = ""
        XCTAssertNil(SpokenMessageController.hotkey(in: config), "an empty shortcut turns it off")
    }

    func testJobUpdateWording() {
        var job = Job(id: "j1", title: "Fix the test", prompt: "p", folder: "/tmp", agent: "claude", model: nil, created: Date())
        job.state = .done
        job.summary = "Two files changed."
        XCTAssertEqual(SpokenMessageController.update(for: job), "Fix the test is done. Two files changed.")
        job.state = .running
        XCTAssertNil(SpokenMessageController.update(for: job))
    }
}
