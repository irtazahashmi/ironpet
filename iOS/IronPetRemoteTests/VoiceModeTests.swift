import XCTest
import IronPetKit
@testable import IronPetRemote

private final class Channel: VoiceChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }

    var messages: [VoiceClientMessage] { lock.withLock { texts.compactMap(VoiceClientMessage.parse) } }
    var ends: Int { messages.filter { if case .end = $0 { true } else { false } }.count }
    var cancels: Int { messages.filter { if case .cancel = $0 { true } else { false } }.count }

    func send(text: String) async throws { lock.withLock { texts.append(text) } }
    func send(binary: Data) async throws {}
    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }
    func close() { continuation.finish() }
}

@MainActor
private final class SilentEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

private final class Idle: IdleTimerControl {
    var isIdleTimerDisabled = false
}

/// A mic the test feeds by hand, so time is the length of the audio and not the wall clock.
private final class FakeMic: MicSource, @unchecked Sendable {
    private var continuation: AsyncStream<Data>.Continuation?
    private(set) var stopped = false
    var onFailure: (@Sendable (String) -> Void)?

    func start() async throws -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() {
        stopped = true
        continuation?.finish()
    }

    /// `seconds` of a loud tone (`loud`) or silence, in 100 ms chunks.
    func feed(loud: Bool, seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            var pcm = Data()
            for _ in 0..<1_600 { withUnsafeBytes(of: Int16(loud ? 16_000 : 0).littleEndian) { pcm.append(contentsOf: $0) } }
            continuation?.yield(pcm)
        }
    }
}

/// Voice mode: one tap listens, the phone ends the message after a pause, and nothing partial is ever sent.
@MainActor
class VoiceModeTests: XCTestCase {
    /// The call voice mode runs in. A subclass returns a fake one, so every test of this class runs again with a call active.
    func makeCall() -> (any VoiceCallControlling)? { nil }

    private func rig() -> (voice: VoiceModel, mic: FakeMic, channel: Channel, events: () -> [VoiceModel.SendEvent]) {
        let channel = Channel()
        let mic = FakeMic()
        let voice = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "voice-mode-\(UUID().uuidString)")!,
                               openChannel: { channel }, makeMic: { mic }, idleTimer: Idle(), call: makeCall())
        var events: [VoiceModel.SendEvent] = []
        voice.onSend = { events.append($0) }
        return (voice, mic, channel, { events })
    }

    private func poll(_ timeout: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func streamID(_ channel: Channel) -> String? {
        for case .start(let id, _) in channel.messages { return id }
        return nil
    }

    // S1
    func testStartVoiceModeForTheActionButtonListensAndIgnoresASecondPress() async {
        let (voice, _, channel, _) = rig()
        let first = await voice.startVoiceMode()
        XCTAssertTrue(first)
        XCTAssertEqual(voice.state, .recording)
        let second = await voice.startVoiceMode()
        XCTAssertTrue(second)
        XCTAssertEqual(channel.cancels, 0)
        XCTAssertEqual(channel.messages.filter { if case .start = $0 { true } else { false } }.count, 1)
    }

    // S1
    func testThePhoneEndsTheStreamAfterThePauseAndSendsTheTranscript() async throws {
        let (voice, mic, channel, events) = rig()
        await voice.voiceModeTapped()
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .recording)
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 2.0)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(channel.ends, 0, "the pause is shorter than 2.5 s")
        mic.feed(loud: false, seconds: 0.7)
        await poll { channel.ends == 1 }
        XCTAssertEqual(channel.ends, 1)
        XCTAssertTrue(mic.stopped)
        XCTAssertEqual(voice.state, .transcribing)
        XCTAssertTrue(voice.voiceModeOn)
        let id = try XCTUnwrap(streamID(channel))
        guard case .start(_, let mode)? = channel.messages.first(where: { if case .start = $0 { true } else { false } }) else { return XCTFail("no voice.start") }
        XCTAssertEqual(mode, .send)
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "run the tests").json))
        XCTAssertTrue(events().contains(.transcribed(id: id, text: "run the tests")))
        XCTAssertEqual(voice.state, .idle)
    }

    // S2
    func testAShortPauseInTheMiddleOfASentenceDoesNotEndTheStream() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 1)
        mic.feed(loud: true, seconds: 1)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(channel.ends, 0)
        XCTAssertEqual(voice.state, .recording)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(channel.ends, 1)
        XCTAssertEqual(channel.messages.filter { if case .start = $0 { true } else { false } }.count, 1)
    }

    // S3
    func testSilenceEndsTheTurnButVoiceModeKeepsListening() async throws {
        let (voice, mic, channel, events) = rig()
        voice.silence = 5
        await voice.voiceModeTapped()
        mic.feed(loud: false, seconds: 5.5)
        await poll { channel.cancels == 1 }
        await poll { channel.messages.filter { if case .start = $0 { true } else { false } }.count == 2 }
        XCTAssertEqual(channel.cancels, 1)
        XCTAssertEqual(channel.messages.filter { if case .start = $0 { true } else { false } }.count, 2, "a new turn started")
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .recording)
        XCTAssertEqual(channel.ends, 0)
        XCTAssertTrue(events().isEmpty)
    }

    func testAnEmptyTranscriptStartsTheNextTurn() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "").json))
        await poll { voice.state == .recording }
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .recording)
    }

    func testTheControlEndsVoiceModeWhileTheMessageUploads() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        await voice.voiceModeTapped()
        XCTAssertFalse(voice.voiceModeOn)
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hello").json))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.state, .idle)
    }

    // S4
    func testTappingTheControlEndsVoiceModeWithoutSendingAnything() async throws {
        let (voice, mic, channel, events) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        await voice.voiceModeTapped()
        XCTAssertEqual(voice.state, .idle)
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertTrue(mic.stopped)
        XCTAssertEqual(channel.ends, 0)
        XCTAssertEqual(channel.cancels, 1)
        XCTAssertTrue(events().isEmpty)
    }

    private func replyEnables(_ channel: Channel) -> [Bool] {
        channel.messages.compactMap { if case .ttsEnable(let on) = $0 { on } else { nil } }
    }

    private func enableComesBeforeStart(_ channel: Channel, expecting on: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let kinds = channel.messages.map { message -> String in
            switch message {
            case .ttsEnable(let value): return "enable \(value)"
            case .start: return "start"
            default: return "other"
            }
        }
        XCTAssertEqual(kinds.filter { $0 != "other" }.prefix(2), ["enable \(on)", "start"], file: file, line: line)
    }

    // Spoken replies belong to voice mode: the Mac is told so before the message starts.
    func testTheInAppVoiceModeTapAsksTheMacForSpokenReplies() async {
        let (voice, _, channel, _) = rig()
        await voice.voiceModeTapped()
        enableComesBeforeStart(channel, expecting: true)
    }

    func testTheActionButtonAndShortcutEntryAsksTheMacForSpokenReplies() async {
        let (voice, _, channel, _) = rig()
        let listening = await voice.startVoiceMode()
        XCTAssertTrue(listening)
        enableComesBeforeStart(channel, expecting: true)
    }

    func testAPlainDictationAsksForNoSpokenReply() async {
        let (voice, _, channel, _) = rig()
        await voice.micTapped()
        enableComesBeforeStart(channel, expecting: false)
    }

    func testADictationSentAtOnceAsksForNoSpokenReply() async {
        let (voice, _, channel, _) = rig()
        voice.sendAtOnce = true
        await voice.micTapped()
        enableComesBeforeStart(channel, expecting: false)
    }

    func testAStoredSpokenRepliesKeyFromAnOlderVersionIsIgnored() async {
        let defaults = UserDefaults(suiteName: "voice-mode-\(UUID().uuidString)")!
        defaults.set(true, forKey: "voice.spokenReplies")
        let channel = Channel()
        let voice = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: defaults, openChannel: { channel }, makeMic: { FakeMic() }, idleTimer: Idle())
        await voice.micTapped()
        XCTAssertEqual(replyEnables(channel), [false])
    }

    func testTurningVoiceModeOffWhileTheMessageUploadsTellsTheMacToStopSpeaking() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        XCTAssertEqual(voice.state, .transcribing)
        await voice.voiceModeTapped()
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertEqual(replyEnables(channel).last, false)
    }

    func testTheMicTapStopsThePlayingReplyOfVoiceMode() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hello").json))
        voice.handle(.text(VoiceServerMessage.ttsChunk(reply: "r1", index: 0, last: false).json))
        voice.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2, 3]))))
        XCTAssertTrue(voice.speaking)
        await voice.micTapped()
        XCTAssertFalse(voice.speaking)
        XCTAssertTrue(channel.messages.contains(.ttsStop))
    }

    // S5
    func testTheMicButtonStillRecordsUntilTheSecondTapWithoutEndingByItself() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.micTapped()
        XCTAssertFalse(voice.voiceModeOn)
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 5)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.state, .recording)
        XCTAssertEqual(channel.ends, 0)
        await voice.micTapped()
        XCTAssertEqual(channel.ends, 1)
    }

    // Voice mode: the phone waits for the reply, and a reply with no audio ends the wait so it listens again.
    func testAfterAVoiceModeMessageThePhoneWaitsAndThenListensWhenTheReplyEndsWithoutAudio() async throws {
        let (voice, mic, channel, _) = rig()
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hello").json))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.state, .idle, "the reply has not come yet, so the mic stays closed")
        XCTAssertTrue(voice.voiceModeOn)
        voice.handle(.text(VoiceServerMessage.ttsEnd(reply: "r1").json))
        await poll { voice.state == .recording }
        XCTAssertEqual(voice.state, .recording)
    }

    /// A voice mode message is sent and a one clip reply plays. Returns the stream id of the next message once the mic holds it.
    private func replyPlaying(_ voice: VoiceModel, _ mic: FakeMic, _ channel: Channel) async throws {
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hello").json))
        voice.handle(.text(VoiceServerMessage.ttsChunk(reply: "r1", index: 0, last: true).json))
        voice.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2, 3]))))
        await poll { voice.speaking && voice.state == .recording }
    }

    private func starts(_ channel: Channel) -> Int {
        channel.messages.filter { if case .start = $0 { true } else { false } }.count
    }

    private func stops(_ channel: Channel) -> Int {
        channel.messages.filter { if case .ttsStop = $0 { true } else { false } }.count
    }

    func testTheMicListensUnderAReplyThatPlays() async throws {
        let (voice, mic, channel, _) = rig()
        try await replyPlaying(voice, mic, channel)
        XCTAssertTrue(voice.speaking)
        XCTAssertEqual(voice.state, .recording, "the mic is open while the reply plays")
        XCTAssertEqual(stops(channel), 0, "the reply plays on")
    }

    func testTheRepliesOwnEchoIsNotSentToTheMacAndNeverStopsIt() async throws {
        let (voice, mic, channel, _) = rig()
        try await replyPlaying(voice, mic, channel)
        mic.feed(loud: false, seconds: 30)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(voice.speaking)
        XCTAssertEqual(stops(channel), 0)
        XCTAssertEqual(voice.state, .recording, "20 s of quiet under a reply do not end the turn")
        XCTAssertEqual(channel.cancels, 0)
    }

    func testACoughShorterThanTheHoldDoesNotStopTheReply() async throws {
        let (voice, mic, channel, _) = rig()
        try await replyPlaying(voice, mic, channel)
        for _ in 0..<4 {
            mic.feed(loud: true, seconds: 0.2)
            mic.feed(loud: false, seconds: 0.3)
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(voice.speaking)
        XCTAssertEqual(stops(channel), 0)
    }

    func testSpeakingOverTheReplyStopsItAndSendsTheMessage() async throws {
        let (voice, mic, channel, _) = rig()
        try await replyPlaying(voice, mic, channel)
        let before = starts(channel)
        mic.feed(loud: true, seconds: 0.5)
        await poll { !voice.speaking }
        XCTAssertFalse(voice.speaking, "the reply stopped on the phone")
        await poll { stops(channel) == 1 }
        XCTAssertEqual(stops(channel), 1, "and the Mac drops the rest of it")
        XCTAssertEqual(voice.state, .recording)
        XCTAssertEqual(starts(channel), before, "the stream that was opened under the reply carries the message")
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 2 }
        XCTAssertEqual(channel.ends, 2, "the message ends after the pause and goes to the Mac")
    }

    func testTheReplyEndingWithNobodyCuttingInStartsTheNextMessageNormally() async throws {
        let (voice, mic, channel, _) = rig()
        try await replyPlaying(voice, mic, channel)
        voice.player.stop()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(voice.state, .recording)
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 2 }
        XCTAssertEqual(channel.ends, 2)
    }

    // S3
    func testVoiceModeKeepsListeningThroughRepeatedSilenceAndTurningItOffClosesTheMic() async throws {
        let (voice, mic, channel, _) = rig()
        voice.silence = 5
        await voice.voiceModeTapped()
        for round in 1...3 {
            mic.feed(loud: false, seconds: 5.5)
            await poll { channel.cancels == round }
        }
        await poll { voice.state == .recording }
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .recording)
        await voice.voiceModeTapped()
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .idle)
    }

    // S5
    func testTheSocketClosingWhileTheReplyIsPendingKeepsVoiceModeOnAndListening() async throws {
        let (voice, mic, channel, _) = rig()
        var ended = 0
        voice.onVoiceModeChange = { if !$0 { ended += 1 } }
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        let id = try XCTUnwrap(streamID(channel))
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hello").json))
        XCTAssertEqual(voice.state, .idle)
        XCTAssertTrue(voice.voiceModeOn, "waiting for the reply")
        channel.close()
        await poll { voice.state == .recording }
        XCTAssertTrue(voice.voiceModeOn, "only the user ends voice mode")
        XCTAssertEqual(voice.state, .recording)
        XCTAssertEqual(ended, 0, "the Live Activity stays on")
    }

    // S1, S2
    func testAMicThatDiesUnderACallResetsEverythingAndTheNextPressListens() async {
        let channel = Channel(), mic = FakeMic(), idle = Idle()
        let voice = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "voice-mode-\(UUID().uuidString)")!,
                               openChannel: { channel }, makeMic: { mic }, idleTimer: idle)
        var changes: [Bool] = []
        voice.onVoiceModeChange = { changes.append($0) }
        let started = await voice.startVoiceMode()
        XCTAssertTrue(started)
        XCTAssertTrue(idle.isIdleTimerDisabled)
        mic.onFailure?("The microphone was interrupted by the system, for example by a call or Siri. Try again.")
        await poll { voice.state == .idle }
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertFalse(idle.isIdleTimerDisabled, "the screen may sleep again")
        XCTAssertEqual(changes, [true, false])
        let again = await voice.startVoiceMode()
        XCTAssertTrue(again)
        XCTAssertEqual(voice.state, .recording)
        XCTAssertNil(voice.startFailure)
    }
}

/// The same cases with the voice mode running as a call (S12 of the CallKit task): the reply stops at once when the user talks over
/// it, and a cough shorter than the hold does not stop it.
@MainActor
final class VoiceModeInCallTests: VoiceModeTests {
    override func makeCall() -> (any VoiceCallControlling)? { FakeVoiceCall() }
}
