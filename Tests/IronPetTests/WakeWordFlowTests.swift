import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

@MainActor
private final class WakeMic: ConversationListening {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var isOpen = false

    func start() async throws { startCount += 1; isOpen = true }
    func stop() { stopCount += 1; isOpen = false }
    func cutNow() {}

    /// A clip one second long whose first sample says what the scripted recognizer should hear.
    static func clip(_ id: Int16, seconds: Double = 1) -> Data {
        WAV.encode([Int16](repeating: id, count: Int(seconds * 16_000)))
    }
    func say(_ id: Int16, seconds: Double = 1) {
        onEvent?(.speechStarted)
        onEvent?(.utterance(Self.clip(id, seconds: seconds)))
    }
}

/// The wake phrase, the listener and the spoken conversation wired as the app does, with a scripted recognizer.
@MainActor
final class WakeWordFlowTests: XCTestCase {
    private var listener: WakeWordListener!
    private var recorder: SpokenMessageRecorder!
    private var mics: [WakeMic] = []
    private var conversationMic: WakeMic!
    private var script: [Int16: String] = [:]
    private var recognized = 0
    private var serverCalls = 0
    private var messages: [String] = []
    private var quiet: String?
    private var idleEnded = 0
    private var elapseIdle: (() -> Void)?
    private var petName = "Ghost"
    private var wakes: [String] = []
    private var desktopName: String?
    private var desktopWakes: [String] = []
    private var desktopAccepts = true

    override func setUp() async throws {
        mics = []
        script = [1: "Hey Ghost", 2: "Hey Ghost, what's on my calendar", 3: "ghost", 4: "what's the weather like in the office",
                  5: "Hey Ghost", 6: "turn two", 7: "turn three", 10: "Hey Flame", 11: "Hey Flame, open my calendar",
                  12: "Hey Bunny", 13: "Hey Bonnie", 14: "flame", 15: "the flame is nice", 16: "hey, what's up", 17: "Hey Star"]
        recognized = 0
        serverCalls = 0
        messages = []
        quiet = nil
        idleEnded = 0
        wakes = []
        desktopName = nil
        desktopWakes = []
        desktopAccepts = true
        petName = "Ghost"
        conversationMic = WakeMic()

        listener = WakeWordListener()
        listener.petName = { [unowned self] in petName }
        listener.microphoneAllowed = { true }
        listener.quietReason = { [unowned self] in quiet }
        listener.quietCheckInterval = 0.01
        listener.makeMic = { [unowned self] in
            let mic = WakeMic()
            mics.append(mic)
            return mic
        }
        listener.transcribe = { [unowned self] wav in
            recognized += 1
            return script[WAV.samples(of: wav)[0]] ?? ""
        }

        recorder = SpokenMessageRecorder()
        recorder.microphoneAllowed = { true }
        recorder.makeMic = { [unowned self] in conversationMic }
        // The conversation's own transcription is the server path, which the waiting state must never reach.
        recorder.transcribe = { [unowned self] wav in
            serverCalls += 1
            return script[WAV.samples(of: wav)[0]] ?? ""
        }
        recorder.endPauseSeconds = { 0.01 }
        recorder.silenceSleep = { _ in try await Task.sleep(for: .milliseconds(5)) }
        recorder.quietCheckInterval = 3600
        recorder.onMessage = { [unowned self] in messages.append($0) }
        recorder.idleSleep = { [unowned self] _ in
            try await withCheckedThrowingContinuation { (gate: CheckedContinuation<Void, Error>) in
                elapseIdle = { [unowned self] in elapseIdle = nil; gate.resume() }
            }
        }
        recorder.onIdle = { [unowned self] in idleEnded += 1 }
        recorder.onStarted = { [unowned self] in listener.conversationStarted() }
        recorder.onEnded = { [unowned self] in listener.conversationEnded() }
        recorder.onStartFailed = { [unowned self] in listener.conversationEnded() }
        listener.conversationActive = { [unowned self] in recorder.isActive }
        listener.desktopName = { [unowned self] in desktopName }
        // As `WakeWordController.woke` routes it: a desktop wake that cannot turn the mode on listens again.
        listener.onWake = { [unowned self] target, rest in
            switch target {
            case .voice:
                wakes.append(rest)
                recorder.idleLimit = 20
                recorder.start(withMessage: rest)
            case .desktop:
                desktopWakes.append(rest)
                if desktopAccepts { listener.conversationStarted() } else { listener.conversationEnded() }
            }
        }
    }

    private func settle() async { for _ in 0..<30 { await Task.yield() } }

    private func eventually(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    private func enable() async -> WakeMic {
        listener.setEnabled(true)
        await settle()
        return mics.last!
    }

    // S9
    func testTheMicrophoneStaysClosedUntilSwitchedOnAndClosesWhenSwitchedOff() async {
        await settle()
        XCTAssertTrue(mics.isEmpty)
        XCTAssertEqual(listener.status, .off)
        let mic = await enable()
        XCTAssertTrue(mic.isOpen)
        XCTAssertEqual(listener.status, .waiting)
        listener.setEnabled(false)
        XCTAssertFalse(mic.isOpen)
        XCTAssertEqual(listener.status, .off)
    }

    func testAFreshConfigHasTheWakeWordOff() {
        XCTAssertFalse(Config.VoiceMode().wakeWord)
        XCTAssertFalse(Config().voiceMode.wakeWord)
    }

    // S1
    func testThePhraseStartsAConversationAndHandsOverTheMicrophone() async {
        let mic = await enable()
        mic.say(1)
        await eventually("conversation listens") { self.recorder.state == .listening }
        XCTAssertEqual(wakes, [""])
        XCTAssertFalse(mic.isOpen)
        XCTAssertTrue(conversationMic.isOpen)
        XCTAssertEqual(listener.status, .inConversation)
        XCTAssertTrue(messages.isEmpty)
    }

    // S2
    func testWhatFollowsThePhraseInOneBreathIsTheFirstTurn() async {
        let mic = await enable()
        mic.say(2)
        await eventually("first turn sent") { !self.messages.isEmpty }
        XCTAssertEqual(messages, ["what's on my calendar"])
        XCTAssertEqual(serverCalls, 0, "the first turn comes from the on-device text, not a second transcription")
    }

    // S3
    func testSpeechWithoutThePhraseStartsNothing() async {
        let mic = await enable()
        mic.say(3)
        mic.say(4)
        await eventually("both heard") { self.recognized == 2 }
        await settle()
        XCTAssertTrue(wakes.isEmpty)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertTrue(mic.isOpen)
    }

    // S4
    func testWaitingNeverUsesTheServerPathOrKeepsAudio() async {
        let mic = await enable()
        mic.say(3)
        mic.say(4)
        mic.say(1, seconds: 0.1)
        mic.say(1, seconds: 30)
        await eventually("heard") { self.recognized >= 2 }
        await settle()
        XCTAssertEqual(serverCalls, 0)
        XCTAssertEqual(recognized, 2, "a click and half a minute of room talk are not sent to the recognizer")
    }

    func testAnUtteranceCutIntoPiecesIsHeardAsOne() async {
        let mic = await enable()
        mic.onEvent?(.speechStarted)
        mic.onEvent?(.piece(WakeMic.clip(1, seconds: 1)))
        mic.onEvent?(.utterance(WakeMic.clip(1, seconds: 1)))
        await eventually("heard") { self.recognized == 1 }
        XCTAssertEqual(wakes, [""])
    }

    // S5
    func testNothingWakesDuringACallAndListeningResumesAfterIt() async {
        let mic = await enable()
        quiet = "a call"
        await eventually("paused") { self.listener.status == .paused("a call") }
        XCTAssertFalse(mic.isOpen)
        mic.say(1)
        await settle()
        XCTAssertTrue(wakes.isEmpty)
        quiet = nil
        await eventually("listening again") { self.listener.status == .waiting }
        XCTAssertEqual(mics.count, 2)
        mics.last!.say(1)
        await eventually("woke") { self.wakes.count == 1 }
    }

    func testAPhraseHeardJustAsACallStartsDoesNothing() async {
        let mic = await enable()
        listener.transcribe = { [unowned self] _ in
            quiet = "a call"
            return "Hey Ghost"
        }
        mic.say(1)
        await settle()
        XCTAssertTrue(wakes.isEmpty)
    }

    func testALockedScreenPausesLikeACall() async {
        _ = await enable()
        quiet = "a locked screen"
        await eventually("paused") { self.listener.status == .paused("a locked screen") }
        quiet = nil
        await eventually("resumed") { self.listener.status == .waiting }
    }

    // S6
    func testSeveralTurnsFollowWithoutThePhrase() async {
        let mic = await enable()
        mic.say(2)
        await eventually("first turn") { self.messages.count == 1 }
        recorder.turnEnded(failed: false)
        await eventually("listens") { self.recorder.state == .listening }
        conversationMic.say(6)
        await eventually("second turn") { self.messages.count == 2 }
        recorder.turnEnded(failed: false)
        await eventually("listens again") { self.recorder.state == .listening }
        conversationMic.say(7)
        await eventually("third turn") { self.messages.count == 3 }
        XCTAssertEqual(messages, ["what's on my calendar", "turn two", "turn three"])
        XCTAssertEqual(wakes.count, 1)
    }

    // S7
    func testSilenceEndsTheConversationAndNothingStartsWithoutThePhrase() async {
        let mic = await enable()
        mic.say(1)
        await eventually("listening, timer armed") { self.recorder.state == .listening && self.elapseIdle != nil }
        elapseIdle?()
        await eventually("waiting again") { self.listener.status == .waiting }
        XCTAssertEqual(idleEnded, 1)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertFalse(conversationMic.isOpen)
        let again = mics.last!
        again.say(4)
        await settle()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(wakes.count, 1)
    }

    // S8
    func testThePhraseStartsAConversationAgainAfterSilenceEndedOne() async {
        let mic = await enable()
        mic.say(1)
        await eventually("armed") { self.recorder.state == .listening && self.elapseIdle != nil }
        elapseIdle?()
        await eventually("waiting again") { self.listener.status == .waiting }
        mics.last!.say(5)
        await eventually("second conversation") { self.recorder.state == .listening }
        XCTAssertEqual(wakes.count, 2)
        XCTAssertTrue(conversationMic.isOpen)
    }

    func testSilenceDoesNotEndTheConversationWhileAReplyIsBeingWritten() async {
        let mic = await enable()
        mic.say(2)
        await eventually("first turn") { self.messages.count == 1 }
        await settle()
        XCTAssertNil(elapseIdle, "no idle timer runs while the chat answers")
        recorder.turnEnded(failed: false)
        await eventually("timer after the reply") { self.elapseIdle != nil }
    }

    func testSpeakingResetsTheIdleTimer() async {
        let mic = await enable()
        mic.say(1)
        await eventually("armed") { self.elapseIdle != nil }
        conversationMic.onEvent?(.speechStarted)
        elapseIdle?()
        await settle()
        XCTAssertEqual(idleEnded, 0, "the timer that was running is cancelled")
        XCTAssertEqual(recorder.state, .listening)
    }

    func testAConversationFromTheShortcutDoesNotEndBySilence() async {
        _ = await enable()
        recorder.start()
        await eventually("listening") { self.recorder.state == .listening }
        await settle()
        XCTAssertNil(elapseIdle)
        XCTAssertEqual(listener.status, .inConversation, "the phrase listener gives the microphone to any conversation")
        recorder.cancel()
        await eventually("waiting again") { self.listener.status == .waiting }
    }

    func testARenameAppliesWithoutARestart() async {
        let mic = await enable()
        petName = "Pixel"
        mic.say(1)
        await eventually("heard") { self.recognized == 1 }
        XCTAssertTrue(wakes.isEmpty)
    }

    func testAConversationThatCannotStartReturnsToWaiting() async {
        let mic = await enable()
        recorder.microphoneAllowed = { false }
        listener.onWake = { [unowned self] _, rest in recorder.start(withMessage: rest) }
        mic.say(1)
        await eventually("waiting again") { self.listener.status == .waiting }
    }

    func testAFailedWakeStartDoesNotLeaveItsIdleLimitOnTheNextShortcutConversation() async {
        let mic = await enable()
        recorder.microphoneAllowed = { false }
        mic.say(1)
        // The status is .waiting before the phrase is recognised too, so wait for the wake itself.
        await eventually("woke") { self.wakes.count == 1 }
        await eventually("waiting again") { self.listener.status == .waiting && !self.recorder.isActive }
        XCTAssertNil(recorder.idleLimit)
        recorder.microphoneAllowed = { true }
        recorder.start()
        await eventually("listening") { self.recorder.state == .listening }
        await settle()
        XCTAssertNil(elapseIdle)
    }

    func testAMissingMicrophonePermissionIsReportedNotSwallowed() async {
        listener.microphoneAllowed = { false }
        listener.setEnabled(true)
        await settle()
        guard case .unavailable(let message) = listener.status else { return XCTFail("\(listener.status)") }
        XCTAssertTrue(message.contains("Microphone"))
        XCTAssertTrue(mics.isEmpty)
    }

    func testAMissingSpeechModelKeepsTheMicrophoneClosed() async {
        listener.unavailableReason = { "Download the model." }
        listener.setEnabled(true)
        await settle()
        XCTAssertEqual(listener.status, .unavailable("Download the model."))
        XCTAssertTrue(mics.isEmpty)
        listener.unavailableReason = { nil }
        listener.retry()
        await settle()
        XCTAssertEqual(listener.status, .waiting)
    }

    func testARecognizerFailureIsReported() async {
        let mic = await enable()
        listener.transcribe = { _ in throw OnDeviceSpeechError.notSetUp }
        mic.say(1)
        await eventually("unavailable") { self.listener.status.isUnavailable }
        XCTAssertFalse(mic.isOpen)
    }

    // S4
    func testTheListenerStartsWhenTheSpeechModelArrivesWithoutARestart() async {
        petName = "Bunny"
        var modelReady = false
        listener.unavailableReason = { modelReady ? nil : "Download the model." }
        listener.setEnabled(true)
        await settle()
        XCTAssertEqual(listener.status, .unavailable("Download the model."))
        XCTAssertEqual(listener.status.summary(petName: "Bunny"), "Download the model.")
        modelReady = true
        listener.speechModelReady()
        await settle()
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertEqual(listener.status.summary(petName: "Bunny"), "Listening for \"Hey Bunny\".")
        XCTAssertEqual(mics.count, 1)
    }

    func testTheModelArrivingDoesNothingWhileSwitchedOffOrAlreadyListening() async {
        listener.speechModelReady()
        await settle()
        XCTAssertEqual(listener.status, .off)
        XCTAssertTrue(mics.isEmpty)
        _ = await enable()
        listener.speechModelReady()
        await settle()
        XCTAssertEqual(mics.count, 1)
    }

    // S1: the rest of the sentence is the first message of the conversation.
    func testHeyBonnieStartsVoiceModeWithTheRestAsTheFirstMessage() async {
        petName = "Bunny"
        script[8] = "Hi Bunny what's the weather"
        script[9] = "Hey Bonnie"
        let mic = await enable()
        mic.say(8)
        await eventually("woke") { !self.wakes.isEmpty }
        XCTAssertEqual(wakes, ["what's the weather"])
        await eventually("message") { !self.messages.isEmpty }
        XCTAssertEqual(messages.first, "what's the weather")
    }

    // S5: every utterance and every status change reaches the logging hooks.
    func testEveryUtteranceAndStatusChangeIsReported() async {
        var heard: [(String, Bool)] = []
        var statuses: [WakeWordListener.Status] = []
        listener.onHeard = { heard.append(($0, $1)) }
        listener.onStatusChange = { statuses.append($0) }
        let mic = await enable()
        XCTAssertEqual(statuses, [.starting, .waiting])
        mic.say(4)
        await eventually("heard") { !heard.isEmpty }
        XCTAssertEqual(heard.first?.0, "what's the weather like in the office")
        XCTAssertEqual(heard.first?.1, false)
        XCTAssertEqual(listener.lastHeard, "what's the weather like in the office")
        mic.say(1)
        await eventually("matched") { heard.count == 2 }
        XCTAssertEqual(heard.last?.0, "Hey Ghost")
        XCTAssertEqual(heard.last?.1, true)
        XCTAssertEqual(listener.lastHeard, "Hey Ghost")
    }

    // S4: the phrase after a long stretch of talking is kept, and what came before it is left out.
    func testThePhraseAfterLongTalkingIsStillRecognized() async {
        let mic = await enable()
        mic.onEvent?(.speechStarted)
        mic.onEvent?(.piece(WakeMic.clip(4, seconds: 8)))
        mic.onEvent?(.utterance(WakeMic.clip(1, seconds: 9)))
        await eventually("woke") { !self.wakes.isEmpty }
        XCTAssertEqual(recognized, 1)
    }

    func testTheNewestPartsThatFitAreKept() {
        let parts = [4, 5, 6].map { WakeMic.clip(Int16($0), seconds: 7) }
        let kept = WakeWordListener.newest(parts, within: 15)
        XCTAssertEqual(kept.map { WAV.samples(of: $0)[0] }, [5, 6])
        XCTAssertEqual(WakeWordListener.newest([WakeMic.clip(1, seconds: 20)], within: 15).count, 1, "one part is never dropped")
    }

    // S5: an utterance dropped for its length is logged with its length and levels, and no text.
    func testAnUtteranceDroppedForItsLengthIsLoggedWithoutText() async {
        var lines: [(TimeInterval, Double, Double)] = []
        var heard = 0
        listener.onDroppedForLength = { lines.append(($0, $1, $2)) }
        listener.onHeard = { _, _ in heard += 1 }
        let mic = await enable()
        mic.say(4, seconds: 20)
        await settle()
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?.0 ?? 0, 20, accuracy: 0.01)
        XCTAssertEqual(lines.first?.1 ?? 0, 20 * log10(4.0 / 32768), accuracy: 0.01)
        XCTAssertEqual(recognized, 0)
        XCTAssertEqual(heard, 0)
        mic.say(4, seconds: 0.1)
        await settle()
        XCTAssertEqual(lines.count, 1, "a click is not logged")
    }

    // MARK: Desktop phrase

    func testTheCompanionPhraseTurnsDesktopModeOnAndClosesTheMicrophone() async {
        desktopName = "Flame"
        petName = "Bunny"
        let mic = await enable()
        mic.say(11)
        await eventually("desktop wake") { !self.desktopWakes.isEmpty }
        XCTAssertEqual(desktopWakes, ["open my calendar"])
        XCTAssertTrue(wakes.isEmpty)
        XCTAssertFalse(recorder.isActive, "voice mode did not start")
        XCTAssertEqual(listener.status, .inConversation)
        XCTAssertFalse(mic.isOpen)
    }

    func testEachPhraseStartsOnlyItsOwnMode() async {
        desktopName = "Flame"
        petName = "Bunny"
        var mic = await enable()
        for id: Int16 in [12, 13] {
            wakes = []
            mic.say(id)
            await eventually("voice wake") { !self.wakes.isEmpty }
            XCTAssertTrue(desktopWakes.isEmpty, "Hey Bunny and Hey Bonnie do not start desktop mode")
            recorder.cancel()
            await eventually("waiting") { self.listener.status == .waiting && self.mics.last !== mic }
            mic = mics.last!
        }
        wakes = []
        mic.say(10)
        await eventually("desktop wake") { !self.desktopWakes.isEmpty }
        XCTAssertTrue(wakes.isEmpty)
    }

    func testRoomSpeechWithoutThePhraseKeepsTheMicrophoneOpen() async {
        desktopName = "Flame"
        petName = "Bunny"
        let mic = await enable()
        var heard = 0
        for id: Int16 in [4, 14, 15, 16] {
            mic.say(id)
            heard += 1
            await eventually("heard") { self.recognized == heard }
        }
        XCTAssertTrue(desktopWakes.isEmpty)
        XCTAssertTrue(wakes.isEmpty)
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertTrue(mic.isOpen)
    }

    func testChangingTheCompanionAppliesWithoutARestart() async {
        desktopName = "Flame"
        petName = "Bunny"
        let mic = await enable()
        desktopName = "Star"
        mic.say(10)
        await eventually("heard") { self.recognized == 1 }
        XCTAssertTrue(desktopWakes.isEmpty, "Hey Flame no longer works")
        mic.say(17)
        await eventually("desktop wake") { !self.desktopWakes.isEmpty }
    }

    func testTheDesktopPhraseDoesNothingWhileItIsOff() async {
        desktopName = nil
        petName = "Bunny"
        let mic = await enable()
        mic.say(10)
        await eventually("heard") { self.recognized == 1 }
        XCTAssertTrue(desktopWakes.isEmpty)
        XCTAssertEqual(listener.status, .waiting)
    }

    func testARefusedDesktopModeGoesBackToWaiting() async {
        desktopName = "Flame"
        desktopAccepts = false
        let mic = await enable()
        mic.say(10)
        await eventually("desktop wake") { !self.desktopWakes.isEmpty }
        await eventually("waiting again") { self.listener.status == .waiting && self.mics.count == 2 }
        XCTAssertTrue(mics.last!.isOpen)
    }

    func testTheListenerWaitsAgainWhenDesktopModeEndsAndNotBefore() async {
        desktopName = "Flame"
        let mic = await enable()
        mic.say(10)
        await eventually("desktop wake") { !self.desktopWakes.isEmpty }
        XCTAssertEqual(listener.status, .inConversation)
        listener.conversationStarted()
        XCTAssertEqual(listener.status, .inConversation, "the mode's own start call changes nothing")
        listener.conversationEnded()
        await eventually("waiting again") { self.listener.status == .waiting }
    }

    func testTheStatusLineNamesEachPhraseThatIsOn() {
        XCTAssertEqual(WakeWordListener.Status.waiting.summary(petName: "Bunny", desktopName: "Flame"),
                       "Listening for \"Hey Bunny\" or \"Hey Flame\".")
        XCTAssertEqual(WakeWordListener.Status.waiting.summary(petName: nil, desktopName: "Flame"), "Listening for \"Hey Flame\".")
        XCTAssertEqual(WakeWordListener.Status.inConversation.summary(petName: "Bunny", desktopName: nil),
                       "In a conversation. It listens for \"Hey Bunny\" again when that ends.")
    }
}
