import AVFoundation
import CallKit
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A call the test drives: it activates at once, or when the test says, and the system can end or mute it.
@MainActor
final class FakeVoiceCall: VoiceCallControlling {
    private(set) var startRequests = 0
    private(set) var endRequests = 0
    private(set) var isActive = false
    /// When true, `start()` waits for `activate()`.
    var manualActivation = false
    /// The error `start()` throws, to model iOS refusing the call.
    var refusal: String?
    var onEndedBySystem: (() -> Void)?
    var onMuteChanged: ((Bool) -> Void)?
    private var waiting: CheckedContinuation<Void, Never>?
    /// The hold bookkeeping of the real call. Nil for a test that does not look at the hold.
    private let lifecycle: CallHoldLifecycle?
    /// False models a call whose session the system never deactivates.
    var deactivates = true
    /// Called when a start is requested, so a test can record the order against other events.
    var onStartRequest: (() -> Void)?

    init(lifecycle: CallHoldLifecycle? = nil) { self.lifecycle = lifecycle }

    func start() async throws {
        startRequests += 1
        onStartRequest?()
        lifecycle?.requested()
        if let refusal {
            lifecycle?.endedByApp()
            throw VoiceCallError(reason: refusal)
        }
        isActive = true
        if manualActivation { await withCheckedContinuation { waiting = $0 } } else { lifecycle?.activated() }
    }

    func activate() {
        lifecycle?.activated()
        waiting?.resume()
        waiting = nil
    }

    func end() {
        endRequests += 1
        isActive = false
        lifecycle?.endedByApp()
        if deactivates { lifecycle?.deactivated() }
    }

    func systemEnds() {
        isActive = false
        lifecycle?.endedBySystem()
        if deactivates { lifecycle?.deactivated() }
        onEndedBySystem?()
    }

    /// The system gives the call's audio session back.
    func systemDeactivates() { lifecycle?.deactivated() }

    func systemMutes(_ muted: Bool) { onMuteChanged?(muted) }
}

private final class CallChannel: VoiceChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var binaries = 0
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation

    init() { (stream, continuation) = AsyncThrowingStream.makeStream() }

    var messages: [VoiceClientMessage] { lock.withLock { texts.compactMap(VoiceClientMessage.parse) } }
    var frames: Int { lock.withLock { binaries } }
    var cancels: Int { messages.filter { if case .cancel = $0 { true } else { false } }.count }
    var ends: Int { messages.filter { if case .end = $0 { true } else { false } }.count }
    var ttsDisabled: Int { messages.filter { if case .ttsEnable(false) = $0 { true } else { false } }.count }

    func send(text: String) async throws { lock.withLock { texts.append(text) } }
    func send(binary: Data) async throws { lock.withLock { binaries += 1 } }
    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }
    func close() { continuation.finish() }
}

@MainActor
private final class QuietEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

private final class CallIdle: IdleTimerControl {
    var isIdleTimerDisabled = false
}

private final class CallMic: MicSource, @unchecked Sendable {
    private var continuation: AsyncStream<Data>.Continuation?
    private(set) var started = false
    private(set) var stopped = false
    private(set) var startAttempts = 0
    /// What `start()` throws, to model a microphone that does not start.
    var startError: Error?
    var onFailure: (@Sendable (String) -> Void)?

    func start() async throws -> AsyncStream<Data> {
        startAttempts += 1
        if let startError { throw startError }
        started = true
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() {
        stopped = true
        continuation?.finish()
    }

    func feed(loud: Bool, seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            var pcm = Data()
            for _ in 0..<1_600 { withUnsafeBytes(of: Int16(loud ? 16_000 : 0).littleEndian) { pcm.append(contentsOf: $0) } }
            continuation?.yield(pcm)
        }
    }
}

private final class RecordingDriver: SessionDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    func activate(voiceProcessing: Bool) throws { lock.withLock { log.append("activate") } }
    func deactivate() { lock.withLock { log.append("deactivate") } }
    func configureForCall(voiceProcessing: Bool) throws { lock.withLock { log.append("configureForCall") } }
}

/// Hands out a new microphone per start, as `EngineMicSource` does, so a stopped microphone's stream never ends the next turn.
private final class MicFactory {
    private(set) var mics: [CallMic] = []
    /// The next starts throw these, in order, one per microphone made.
    var failures: [Error] = []

    func make() -> CallMic {
        let mic = CallMic()
        if !failures.isEmpty { mic.startError = failures.removeFirst() }
        mics.append(mic)
        return mic
    }
}

/// A clip engine that plays until the test says the clip ended.
@MainActor
private final class HeldClipEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    private var finish: (@MainActor () -> Void)?
    private(set) var plays = 0
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {
        plays += 1
        finish = onFinish
    }
    func stop() { finish = nil }
    func finishClip() {
        let done = finish
        finish = nil
        done?()
    }
}

/// A microphone that activates the audio session the way `EngineMicSource` does, and does nothing else.
private final class SessionMic: MicSource, @unchecked Sendable {
    private let session: SystemMicSession
    private var continuation: AsyncStream<Data>.Continuation?
    var onFailure: (@Sendable (String) -> Void)?

    init(session: SystemMicSession) { self.session = session }

    func start() async throws -> AsyncStream<Data> {
        try await session.activate(voiceProcessing: true)
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() {
        continuation?.finish()
        session.release()
    }
}

/// A muted engine that records the order of its starts and stops.
private final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

private final class RecordingWarmEngine: WarmAudioEngine, @unchecked Sendable {
    let log: OrderLog
    /// Set when the engine asks for the audio session the way `MutedAudioEngine` does.
    let hold: CallHold?
    init(log: OrderLog, hold: CallHold? = nil) { self.log = log; self.hold = hold }
    func start() async throws {
        if let hold { try await SystemMicSession.activateForWarmEngine(callHold: hold) }
        log.add("engine.start")
    }
    func stop(endSession: Bool) async { log.add("engine.stop(\(endSession))") }
}

private final class Engines: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [CallEngine] = []
    func make() -> CallEngine {
        let engine = CallEngine()
        lock.withLock { made.append(engine) }
        return engine
    }
    var all: [CallEngine] { lock.withLock { made } }
}

/// An engine that starts at once and delivers nothing.
private final class CallEngine: MicEngine, @unchecked Sendable {
    var configurationChangeSource: AnyObject? { self }
    private(set) var starts = 0
    func prepareInput(voiceProcessing: Bool) throws -> AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)! }
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws { starts += 1 }
    func stop() {}
}

@MainActor
final class VoiceCallTests: XCTestCase {
    private final class Phases { var values: [VoicePhase] = [] }

    private func rig(call: FakeVoiceCall?) -> (voice: VoiceModel, mic: CallMic, channel: CallChannel, phases: Phases) {
        let channel = CallChannel()
        let mic = CallMic()
        let voice = VoiceModel(player: ReplyPlayer(engine: QuietEngine()), defaults: UserDefaults(suiteName: "voice-call-\(UUID().uuidString)")!,
                               openChannel: { channel }, makeMic: { mic }, idleTimer: CallIdle(), call: call)
        let phases = Phases()
        voice.onActivity = { phases.values.append($0.phase) }
        return (voice, mic, channel, phases)
    }

    private func poll(_ timeout: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // S1
    func testStartingVoiceModeRequestsACallAndTheMicOpensAfterTheSystemActivatesIt() async {
        let call = FakeVoiceCall()
        call.manualActivation = true
        let (voice, mic, _, _) = rig(call: call)
        let start = Task { await voice.voiceModeTapped() }
        await poll { call.startRequests == 1 }
        XCTAssertEqual(call.startRequests, 1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(mic.started, "the microphone waits for the call's audio session")
        XCTAssertFalse(voice.voiceModeOn)
        call.activate()
        await start.value
        XCTAssertTrue(mic.started)
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(call.startRequests, 1)
    }

    // S1
    func testTheTurnsAfterTheFirstReuseTheCall() async throws {
        let call = FakeVoiceCall()
        let (voice, mic, channel, _) = rig(call: call)
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
        var id: String?
        for case .start(let found, _) in channel.messages { id = found }
        voice.handle(.text(VoiceServerMessage.transcript(id: try XCTUnwrap(id), text: "hi").json))
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(call.startRequests, 1)
        XCTAssertEqual(call.endRequests, 0)
    }

    private func keepAliveRig(call: FakeVoiceCall?) -> (voice: VoiceModel, factory: MicFactory, channel: CallChannel) {
        let channel = CallChannel()
        let factory = MicFactory()
        let voice = VoiceModel(player: ReplyPlayer(engine: QuietEngine()), defaults: UserDefaults(suiteName: "voice-call-\(UUID().uuidString)")!,
                               openChannel: { channel }, makeMic: { factory.make() }, idleTimer: CallIdle(), call: call)
        return (voice, factory, channel)
    }

    /// Speaks one message and waits until its recording is over and the phone waits for the transcript.
    private func finishAMessage(_ factory: MicFactory, _ channel: CallChannel) async {
        factory.mics[0].feed(loud: true, seconds: 1)
        factory.mics[0].feed(loud: false, seconds: 3)
        await poll { channel.ends == 1 }
    }

    // S1 of #1093
    func testAudioInputRunsBetweenTurnsOfACallDropsEveryBufferAndStopsWhenTheNextTurnListens() async throws {
        let (voice, factory, channel) = keepAliveRig(call: FakeVoiceCall())
        await voice.voiceModeTapped()
        await finishAMessage(factory, channel)
        await poll { factory.mics.count == 2 && factory.mics[1].started }
        XCTAssertEqual(factory.mics.count, 2, "a second input starts when the recording ends")
        let keep = factory.mics[1]
        XCTAssertTrue(factory.mics[0].stopped)
        XCTAssertTrue(keep.started)
        XCTAssertFalse(keep.stopped, "the input runs while the phone waits")
        let frames = channel.frames
        keep.feed(loud: true, seconds: 1)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(channel.frames, frames, "no frame goes to the Mac between turns")
        XCTAssertEqual(factory.mics.count, 2)

        // The reply starts, so the mic listens under it: the input of the wait stops and the turn's input starts.
        var id = ""
        for case .start(let found, _) in channel.messages { id = found }
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "hi").json))
        voice.handle(.text(VoiceServerMessage.ttsChunk(reply: "r1", index: 0, last: true).json))
        voice.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2]))))
        await poll { factory.mics.count == 3 && factory.mics[2].started }
        XCTAssertEqual(factory.mics.count, 3)
        XCTAssertTrue(keep.stopped)
        XCTAssertFalse(factory.mics[2].stopped)
        voice.stop()
        XCTAssertTrue(factory.mics[2].stopped)
    }

    // S1 of #1093
    func testTheInputOfTheWaitStopsWhenVoiceModeEnds() async {
        let (voice, factory, channel) = keepAliveRig(call: FakeVoiceCall())
        await voice.voiceModeTapped()
        await finishAMessage(factory, channel)
        await poll { factory.mics.count == 2 && factory.mics[1].started }
        await voice.voiceModeTapped()
        await poll { factory.mics[1].stopped }
        XCTAssertTrue(factory.mics[1].stopped)
        XCTAssertFalse(voice.voiceModeOn)
    }

    // S1 of #1093
    func testWithoutACallNoInputRunsBetweenTurns() async {
        let (voice, factory, channel) = keepAliveRig(call: nil)
        await voice.voiceModeTapped()
        await finishAMessage(factory, channel)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.mics.count, 1)
        voice.stop()
    }

    // S2
    func testTheWaveformButtonAndAStopEachSendOneEndRequest() async {
        var call = FakeVoiceCall()
        var made = rig(call: call)
        await made.voice.voiceModeTapped()
        await made.voice.voiceModeTapped()
        XCTAssertFalse(made.voice.voiceModeOn)
        XCTAssertEqual(call.endRequests, 1)

        call = FakeVoiceCall()
        made = rig(call: call)
        await made.voice.voiceModeTapped()
        made.voice.stop()
        XCTAssertEqual(call.endRequests, 1)
        made.voice.stop()
        XCTAssertEqual(call.endRequests, 1, "a second stop does not end a call that is gone")
    }

    // S2
    func testAFailureThatEndsVoiceModeEndsTheCall() async {
        let call = FakeVoiceCall()
        let (voice, mic, _, _) = rig(call: call)
        await voice.voiceModeTapped()
        mic.onFailure?("The microphone stopped.")
        await poll { !voice.voiceModeOn }
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertEqual(call.endRequests, 1)
    }

    // S3
    func testTheSystemEndingTheCallEndsVoiceModeWithNothingPartialSent() async {
        let call = FakeVoiceCall()
        let (voice, mic, channel, _) = rig(call: call)
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 1)
        try? await Task.sleep(for: .milliseconds(100))
        call.systemEnds()
        await poll { !voice.voiceModeOn && channel.ttsDisabled > 0 && channel.cancels > 0 }
        XCTAssertFalse(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .idle)
        XCTAssertEqual(channel.cancels, 1, "the open stream is cancelled")
        XCTAssertEqual(channel.ends, 0, "nothing partial is sent")
        XCTAssertGreaterThan(channel.ttsDisabled, 0, "the Mac stops making the reply")
        XCTAssertTrue(mic.stopped)
        XCTAssertEqual(call.endRequests, 0, "the system ended it already")
    }

    // S4
    func testMutingStopsTheFramesAndTheDetectorAndTheActivityAndBarSayMuted() async {
        let call = FakeVoiceCall()
        let (voice, mic, channel, phases) = rig(call: call)
        await voice.voiceModeTapped()
        mic.feed(loud: true, seconds: 0.5)
        await poll { channel.frames > 0 }
        call.systemMutes(true)
        await poll { voice.muted }
        XCTAssertTrue(voice.muted)
        XCTAssertEqual(phases.values.last, .muted)
        try? await Task.sleep(for: .milliseconds(100))
        let before = channel.frames
        mic.feed(loud: true, seconds: 0.5)
        // Silence longer than the pause would end the message if the detector heard it.
        mic.feed(loud: false, seconds: 5)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(channel.frames, before, "no audio is sent while muted")
        XCTAssertEqual(channel.ends, 0, "the detector does not run while muted")
        call.systemMutes(false)
        await poll { !voice.muted }
        XCTAssertFalse(voice.muted)
        XCTAssertNotEqual(phases.values.last, .muted)
        mic.feed(loud: true, seconds: 0.5)
        await poll { channel.frames > before }
        XCTAssertGreaterThan(channel.frames, before, "listening resumes")
    }

    // S7
    func testARefusedCallLeavesVoiceModeListeningWithoutOne() async {
        let call = FakeVoiceCall()
        call.refusal = "the app is in the background"
        let (voice, mic, _, _) = rig(call: call)
        await voice.voiceModeTapped()
        XCTAssertEqual(call.startRequests, 1)
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertTrue(mic.started)
        XCTAssertEqual(voice.state, .recording)
        await voice.voiceModeTapped()
        XCTAssertFalse(voice.voiceModeOn)
    }

    // S7
    func testACallThatNeverActivatesFallsBackAfterTheTimeout() async {
        let call = FakeVoiceCall()
        call.manualActivation = true
        let saved = VoiceModel.callTimeout
        VoiceModel.callTimeout = .milliseconds(100)
        defer { VoiceModel.callTimeout = saved }
        let (voice, mic, _, _) = rig(call: call)
        await voice.voiceModeTapped()
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertTrue(mic.started)
        XCTAssertEqual(call.endRequests, 1, "the call that never activated is dropped")
        call.activate()
    }

    // S8
    func testMainlandChinaGetsNoCall() {
        XCTAssertFalse(VoiceCall.isAvailable(region: .chinaMainland))
        XCTAssertNil(VoiceCall.controller(region: .chinaMainland))
        XCTAssertTrue(VoiceCall.isAvailable(region: .unitedStates))
        XCTAssertTrue(VoiceCall.isAvailable(region: nil))
    }

    // S9
    func testTheSessionIsNeverDeactivatedOrActivatedAgainWhileTheCallHoldsIt() async throws {
        let driver = RecordingDriver()
        let hold = CallHold()
        let session = SystemMicSession(driver: driver, epoch: ActivationEpoch(), callHold: hold)
        hold.set(true)
        try await session.activate(voiceProcessing: true)
        session.release()
        await session.deactivate()
        try await session.activate(voiceProcessing: true)
        session.release()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(driver.calls, ["configureForCall", "configureForCall"])
        hold.set(false)
        try await session.activate(voiceProcessing: true)
        await session.deactivate()
        XCTAssertEqual(Array(driver.calls.suffix(2)), ["activate", "deactivate"], "without a call the session is handled as before")
    }

    // S10
    func testTheCallIsNotInRecents() {
        let configuration = VoiceCall.providerConfiguration()
        XCTAssertFalse(configuration.includesCallsInRecents)
        XCTAssertFalse(configuration.supportsVideo)
        XCTAssertEqual(configuration.maximumCallsPerCallGroup, 1)
    }

    // S11
    func testAModelWithoutACallControllerRequestsNoCall() async {
        let (voice, mic, _, _) = rig(call: nil)
        await voice.voiceModeTapped()
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertTrue(mic.started)
    }

    // MARK: Listening again after a reply (#1080)

    private struct ReplyRig {
        let voice: VoiceModel
        let channel: CallChannel
        let mics: MicFactory
        let engine: HeldClipEngine
    }

    private func replyRig(call: FakeVoiceCall?, keepReady: VoiceKeepAlive? = nil, makeMic: ((MicFactory) -> any MicSource)? = nil) -> ReplyRig {
        let channel = CallChannel()
        let mics = MicFactory()
        let engine = HeldClipEngine()
        let voice = VoiceModel(player: ReplyPlayer(engine: engine), defaults: UserDefaults(suiteName: "voice-call-\(UUID().uuidString)")!,
                               openChannel: { channel }, makeMic: { makeMic?(mics) ?? mics.make() }, idleTimer: CallIdle(), call: call)
        voice.keepReady = keepReady
        voice.keepReadySetting = { .tenMinutes }
        return ReplyRig(voice: voice, channel: channel, mics: mics, engine: engine)
    }

    /// Voice mode listens, a message is sent and answered, and its reply starts to play. The microphone that listens under the reply is
    /// the third one made: the one of the first turn, the one that runs while the phone waits, and this one.
    private func sendAMessageAndStartTheReply(_ rig: ReplyRig, failNextMic: Error? = nil) async throws {
        await rig.voice.voiceModeTapped()
        let first = try XCTUnwrap(rig.mics.mics.first)
        first.feed(loud: true, seconds: 1)
        first.feed(loud: false, seconds: 3)
        await poll { rig.channel.ends == 1 }
        var id: String?
        for case .start(let found, _) in rig.channel.messages { id = found }
        rig.voice.handle(.text(VoiceServerMessage.transcript(id: try XCTUnwrap(id), text: "hi").json))
        if let failNextMic { rig.mics.failures = [failNextMic] }
        rig.voice.handle(.text(VoiceServerMessage.ttsChunk(reply: "r1", index: 0, last: true).json))
        rig.voice.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2, 3]))))
        await poll { rig.mics.mics.count == 3 && rig.mics.mics[2].startAttempts == 1 }
    }

    private func endTheReply(_ rig: ReplyRig) {
        rig.voice.handle(.text(VoiceServerMessage.ttsEnd(reply: "r1").json))
        rig.engine.finishClip()
    }

    // S1 (#1080)
    func testAfterAReplyEndsARecordingRunsAgainWithoutATapAndTheCallStays() async throws {
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        try await sendAMessageAndStartTheReply(rig)
        XCTAssertTrue(rig.voice.speaking)
        endTheReply(rig)
        await poll { !rig.voice.speaking && rig.voice.state == .recording }
        XCTAssertFalse(rig.voice.speaking)
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertTrue(rig.voice.voiceModeOn)
        XCTAssertEqual(call.startRequests, 1)
        XCTAssertEqual(call.endRequests, 0)
    }

    // S2 (#1080)
    func testAMicThatFailsUnderAReplyIsDroppedAndTheReplyAndTheCallStay() async throws {
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        try await sendAMessageAndStartTheReply(rig)
        await poll { rig.voice.state == .recording }
        let cancelsBefore = rig.channel.cancels
        rig.mics.mics[2].onFailure?("The microphone is not available: the audio system stopped")
        await poll { rig.voice.state == .idle }
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertTrue(rig.voice.voiceModeOn, "voice mode stays on")
        XCTAssertTrue(rig.voice.speaking, "the reply keeps playing")
        XCTAssertEqual(call.endRequests, 0, "the call is not ended")
        await poll { rig.channel.cancels > cancelsBefore }
        XCTAssertEqual(rig.channel.cancels, cancelsBefore + 1, "the dropped stream is cancelled on the Mac")
        endTheReply(rig)
        await poll { rig.voice.state == .recording }
        XCTAssertEqual(rig.voice.state, .recording, "the turn after the reply listens again")
        XCTAssertEqual(rig.mics.mics.count, 4)
        XCTAssertEqual(call.endRequests, 0)
        XCTAssertEqual(call.startRequests, 1)
    }

    // S2 (#1080)
    func testAMicThatDoesNotStartUnderAReplyLeavesTheReplyAndTheCallAlone() async throws {
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        try await sendAMessageAndStartTheReply(rig, failNextMic: MicError.interrupted)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertTrue(rig.voice.voiceModeOn)
        XCTAssertTrue(rig.voice.speaking)
        XCTAssertEqual(call.endRequests, 0)
        XCTAssertNil(rig.voice.startFailure, "the user is not told about a microphone that was only listening under a reply")
        endTheReply(rig)
        await poll { rig.voice.state == .recording }
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertEqual(rig.mics.mics.count, 4)
        XCTAssertEqual(call.endRequests, 0)
    }

    // S2 (#1080)
    func testAReplyThatEndedWhileTheMicUnderItFailedToStartStillGetsANextTurn() async throws {
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        try await sendAMessageAndStartTheReply(rig, failNextMic: MicError.interrupted)
        endTheReply(rig)
        await poll { rig.mics.mics.count == 4 && rig.voice.state == .recording }
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertTrue(rig.voice.voiceModeOn)
    }

    // #1080
    func testALaterTurnOfACallTriesAMicThatDidNotStartOnceMoreBeforeVoiceModeEnds() async throws {
        let saved = VoiceModel.micRetryDelay
        VoiceModel.micRetryDelay = .milliseconds(10)
        defer { VoiceModel.micRetryDelay = saved }
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        await rig.voice.voiceModeTapped()
        let first = try XCTUnwrap(rig.mics.mics.first)
        first.feed(loud: true, seconds: 1)
        first.feed(loud: false, seconds: 3)
        await poll { rig.channel.ends == 1 }
        var id: String?
        for case .start(let found, _) in rig.channel.messages { id = found }
        rig.mics.failures = [MicError.interrupted]
        // An empty text has no reply to wait for, so the next turn starts at once.
        rig.voice.handle(.text(VoiceServerMessage.transcript(id: try XCTUnwrap(id), text: "").json))
        await poll { rig.voice.state == .recording }
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertTrue(rig.voice.voiceModeOn)
        XCTAssertEqual(call.endRequests, 0)
        XCTAssertEqual(rig.mics.mics.count, 4, "the first microphone, the one that waits, the one that failed and the retry")
    }

    // #1080
    func testALaterTurnThatFailsTwiceEndsVoiceModeAndTheCallWithTheReason() async throws {
        let saved = VoiceModel.micRetryDelay
        VoiceModel.micRetryDelay = .milliseconds(10)
        defer { VoiceModel.micRetryDelay = saved }
        let call = FakeVoiceCall()
        let rig = replyRig(call: call)
        await rig.voice.voiceModeTapped()
        let first = try XCTUnwrap(rig.mics.mics.first)
        first.feed(loud: true, seconds: 1)
        first.feed(loud: false, seconds: 3)
        await poll { rig.channel.ends == 1 }
        var id: String?
        for case .start(let found, _) in rig.channel.messages { id = found }
        rig.mics.failures = [MicError.interrupted, MicError.interrupted]
        rig.voice.handle(.text(VoiceServerMessage.transcript(id: try XCTUnwrap(id), text: "").json))
        await poll { !rig.voice.voiceModeOn }
        XCTAssertFalse(rig.voice.voiceModeOn)
        XCTAssertEqual(call.endRequests, 1)
        XCTAssertEqual(rig.voice.startFailure, .microphoneInterrupted)
    }

    // MARK: The hold

    private func holdRig(grace: Duration, deactivates: Bool, hold: CallHold, driver: RecordingDriver) -> (ReplyRig, FakeVoiceCall) {
        let call = FakeVoiceCall(lifecycle: CallHoldLifecycle(hold: hold, grace: grace))
        call.deactivates = deactivates
        let session = SystemMicSession(driver: driver, epoch: ActivationEpoch(), callHold: hold)
        return (replyRig(call: call, makeMic: { _ in SessionMic(session: session) }), call)
    }

    // S3 (#1080)
    func testAfterVoiceModeStopsTheHoldIsFreeOnceTheSystemDeactivatesAndTheNextStartActivatesTheSession() async throws {
        let hold = CallHold(), driver = RecordingDriver()
        let (rig, call) = holdRig(grace: .seconds(30), deactivates: true, hold: hold, driver: driver)
        await rig.voice.voiceModeTapped()
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(driver.calls, ["configureForCall"], "the call owns the session, so the mic only sets its category")
        await rig.voice.voiceModeTapped()
        XCTAssertFalse(rig.voice.voiceModeOn)
        XCTAssertFalse(hold.isHeld, "the fake reported the deactivation, so the hold is free")

        call.refusal = "iOS refused the call"
        await rig.voice.voiceModeTapped()
        XCTAssertTrue(rig.voice.voiceModeOn)
        XCTAssertEqual(driver.calls.last, "activate")
        XCTAssertNil(rig.voice.startFailure)
        XCTAssertEqual(rig.voice.state, .recording)
    }

    // S3 (#1080)
    func testAfterVoiceModeStopsWithNoDeactivationTheHoldIsFreeAfterTheGraceAndTheNextStartWorks() async throws {
        let hold = CallHold(), driver = RecordingDriver()
        let (rig, call) = holdRig(grace: .milliseconds(50), deactivates: false, hold: hold, driver: driver)
        await rig.voice.voiceModeTapped()
        await rig.voice.voiceModeTapped()
        XCTAssertEqual(call.endRequests, 1)
        XCTAssertTrue(hold.isHeld, "the call went active, so the hold waits for the system")
        await poll { !hold.isHeld }
        XCTAssertFalse(hold.isHeld, "no deactivation came, so the grace frees the hold")

        call.refusal = "iOS refused the call"
        await rig.voice.voiceModeTapped()
        XCTAssertEqual(driver.calls.last, "activate", "the session is activated with setActive, not configured for a call")
        XCTAssertNil(rig.voice.startFailure)
        XCTAssertEqual(rig.voice.state, .recording)
    }

    // S7 (#1080)
    func testAfterSiriTookTheMicDuringACallTheNextStartStillStarts() async throws {
        let hold = CallHold(), driver = RecordingDriver(), center = NotificationCenter()
        let lifecycle = CallHoldLifecycle(hold: hold, grace: .milliseconds(50))
        let call = FakeVoiceCall(lifecycle: lifecycle)
        call.deactivates = false
        let session = SystemMicSession(driver: driver, epoch: ActivationEpoch(), callHold: hold)
        let engines = Engines()
        let rig = replyRig(call: call, makeMic: { _ in
            EngineMicSource(voiceProcessing: true, session: session, makeEngine: { engines.make() }, requestPermission: { true }, center: center,
                            callHold: hold, rebuildDelay: .milliseconds(10))
        })
        await rig.voice.voiceModeTapped()
        XCTAssertEqual(rig.voice.state, .recording)
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        await poll { engines.all.count == 2 }
        XCTAssertEqual(engines.all.count, 2, "the call hands the microphone back, so the mic rebuilds")
        XCTAssertTrue(rig.voice.voiceModeOn)
        XCTAssertEqual(rig.voice.state, .recording)

        await rig.voice.voiceModeTapped()
        await poll { !hold.isHeld }
        XCTAssertFalse(hold.isHeld)
        call.refusal = "iOS refused the call"
        await rig.voice.voiceModeTapped()
        XCTAssertNil(rig.voice.startFailure)
        XCTAssertEqual(rig.voice.state, .recording)
        XCTAssertEqual(driver.calls.last, "activate")
    }

    // S4 (#1080)
    func testACallThatWentActiveKeepsTheHoldUntilTheSystemDeactivatesOrTheGraceRunsOut() async {
        for byApp in [true, false] {
            let hold = CallHold()
            let lifecycle = CallHoldLifecycle(hold: hold, grace: .milliseconds(50))
            lifecycle.requested()
            lifecycle.activated()
            if byApp { lifecycle.endedByApp() } else { lifecycle.endedBySystem() }
            XCTAssertTrue(hold.isHeld, "deactivating before the system does breaks the call's audio")
            await poll { !hold.isHeld }
            XCTAssertFalse(hold.isHeld, "grace for \(byApp ? "an end by the app" : "an end by the system")")
            XCTAssertEqual(lifecycle.phase, .idle)
        }
    }

    // S4 (#1080)
    func testAResetFreesTheHoldAtOnceAndACallThatNeverActivatedFreesItWhenItEnds() {
        let hold = CallHold()
        let lifecycle = CallHoldLifecycle(hold: hold, grace: .seconds(30))
        lifecycle.requested()
        lifecycle.activated()
        lifecycle.reset()
        XCTAssertFalse(hold.isHeld)

        lifecycle.requested()
        lifecycle.endedByApp()
        XCTAssertFalse(hold.isHeld, "nothing activated, so nothing to wait for")

        lifecycle.requested()
        lifecycle.activated()
        lifecycle.endedBySystem()
        XCTAssertTrue(hold.isHeld)
        lifecycle.deactivated()
        XCTAssertFalse(hold.isHeld)

        lifecycle.requested()
        lifecycle.activated()
        lifecycle.endedByApp()
        lifecycle.endRequestFailed()
        XCTAssertFalse(hold.isHeld, "a refused end request has no deactivation to wait for")
    }

    // S4 (#1080)
    func testANewerCallCancelsTheReleaseOfTheOlderOneAndALateActivationOfADroppedCallSetsNothing() async {
        let hold = CallHold()
        let lifecycle = CallHoldLifecycle(hold: hold, grace: .milliseconds(30))
        lifecycle.requested()
        lifecycle.activated()
        lifecycle.endedByApp()
        lifecycle.requested()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(hold.isHeld, "the grace of the older call must not free the hold of the newer one")
        lifecycle.deactivated()
        XCTAssertTrue(hold.isHeld, "the older call's deactivation does not end the newer call")

        lifecycle.endedByApp()
        XCTAssertFalse(hold.isHeld)
        lifecycle.activated()
        XCTAssertEqual(lifecycle.phase, .idle, "an activation after the call was dropped is ignored")
        XCTAssertFalse(hold.isHeld)
    }

    // S5 (#1080)
    func testTheMutedEngineDoesNotStartWhileACallHoldsTheSession() async {
        let hold = CallHold()
        hold.set(true)
        let log = OrderLog()
        let keep = VoiceKeepAlive(engine: RecordingWarmEngine(log: log, hold: hold), release: {}, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        await keep.voiceActivityEnded(keep: .tenMinutes)
        XCTAssertEqual(log.all, ["engine.stop(true)"], "the engine never started while the hold was set")
    }

    // S5 (#1080)
    func testTheMutedEngineStopsBeforeTheCallIsRequested() async {
        let log = OrderLog()
        let keep = VoiceKeepAlive(engine: RecordingWarmEngine(log: log), release: {}, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        await keep.voiceActivityEnded(keep: .tenMinutes)
        XCTAssertEqual(log.all, ["engine.start"])
        let call = FakeVoiceCall()
        call.onStartRequest = { log.add("call.start") }
        let rig = replyRig(call: call, keepReady: keep)
        await rig.voice.voiceModeTapped()
        let stop = log.all.firstIndex(of: "engine.stop(false)")
        let request = log.all.firstIndex(of: "call.start")
        XCTAssertNotNil(stop)
        XCTAssertNotNil(request)
        XCTAssertLessThan(stop ?? .max, request ?? 0, "order: \(log.all)")
        XCTAssertEqual(call.startRequests, 1)
    }
}
