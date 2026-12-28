import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
import IronPetMacServer

/// A microphone whose `start` blocks until the test lets it return, like AVAudioEngine on a Bluetooth headset.
private final class SlowSource: AudioSource, @unchecked Sendable {
    var onFailure: (@Sendable (String) -> Void)?
    var onSamples: (@Sendable ([Int16]) -> Void)?
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _startCalls = 0
    private var _returned = false
    private var _cancels = 0
    var startError: Error?
    var onStartCalled: (() -> Void)?

    var startCalls: Int { lock.lock(); defer { lock.unlock() }; return _startCalls }
    var startReturned: Bool { lock.lock(); defer { lock.unlock() }; return _returned }
    var cancels: Int { lock.lock(); defer { lock.unlock() }; return _cancels }

    func start(level: @escaping @Sendable (Float) -> Void) throws {
        lock.lock(); _startCalls += 1; lock.unlock()
        onStartCalled?()
        gate.wait()
        lock.lock(); _returned = true; lock.unlock()
        if let startError { throw startError }
    }

    func release() { gate.signal() }
    func finish() -> Data { WAV.encode([Int16](repeating: 100, count: 16_000)) }
    func cancel() { lock.lock(); _cancels += 1; lock.unlock() }
    func deliver() { onSamples?([Int16](repeating: 100, count: 1_600)) }
}

@MainActor
final class VoiceOpeningTests: XCTestCase {
    private var voice: VoiceController!
    private var sources: [SlowSource] = []
    private var transcriptions = 0
    private var failures: [String] = []
    private var events: [String] = []

    override func setUp() async throws {
        sources = []
        transcriptions = 0
        failures = []
        events = []
        voice = VoiceController()
        voice.isEnabled = { true }
        voice.microphoneAllowed = { true }
        voice.makeMicrophone = { [unowned self] in
            let source = SlowSource()
            source.onStartCalled = { DispatchQueue.main.async { self.events.append("start") } }
            sources.append(source)
            return source
        }
        voice.makeTranscriber = { [unowned self] in
            transcriptions += 1
            return Transcriber(baseURL: "http://127.0.0.1:9/v1", model: "none", apiKey: nil, timeout: 1)
        }
        voice.onFailure = { [unowned self] message, _ in failures.append(message) }
        voice.willOpenMicrophone = { [unowned self] in events.append("will") }
        voice.didReleaseMicrophone = { [unowned self] in events.append("released") }
    }

    override func tearDown() async throws {
        for source in sources { source.release() }
        voice.cancel()
    }

    private func eventually(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    private func open() async -> SlowSource {
        let count = sources.count
        voice.start(.microphone)
        await eventually("source made") { self.sources.count == count + 1 }
        let source = sources[count]
        await eventually("start called") { source.startCalls == 1 }
        return source
    }

    // S2
    func testStartReturnsAtOnceAndTheMainActorKeepsRunningWhileTheSourceOpens() async {
        let source = await open()
        XCTAssertEqual(voice.phase, .opening)
        XCTAssertTrue(voice.isBusy)
        // A main-actor task scheduled now runs although the source's start has not returned.
        await Task { @MainActor in }.value
        XCTAssertFalse(source.startReturned)
        XCTAssertEqual(voice.phase, .opening)
        source.release()
    }

    // S3
    func testTheRecordingStartsAtTheFirstSamplesNotAtThePress() async {
        let source = await open()
        XCTAssertNil(voice.startedAt)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(voice.phase, .opening)
        let before = Date()
        source.deliver()
        await eventually("recording") { self.voice.phase == .recording }
        let startedAt = try? XCTUnwrap(voice.startedAt)
        XCTAssertGreaterThanOrEqual(startedAt ?? .distantPast, before)
        XCTAssertLessThan(startedAt ?? .distantFuture, Date().addingTimeInterval(0.01))
        source.release()
    }

    // S3
    func testTheBarAndThePillSayOpeningUntilSoundArrives() {
        XCTAssertEqual(VoiceStatus.caption(opening: true, transcribing: false), "Opening microphone…")
        XCTAssertNil(VoiceStatus.caption(opening: false, transcribing: false))
        XCTAssertEqual(VoiceStatus.caption(opening: false, transcribing: true), "Transcribing…")
        XCTAssertEqual(VoiceStatus.accessibilityLabel(opening: true, transcribing: false, label: "dictation"), "Opening the microphone")
        XCTAssertEqual(VoiceStatus.accessibilityLabel(opening: false, transcribing: false, label: "dictation"), "Recording dictation")
    }

    // S3: minDuration counts from the first sample
    func testASlowOpenDoesNotMakeAQuickTapCountAsARecording() async {
        let source = await open()
        try? await Task.sleep(for: .milliseconds(400))
        source.deliver()
        await eventually("recording") { self.voice.phase == .recording }
        voice.stop()
        XCTAssertEqual(voice.phase, .idle)
        XCTAssertEqual(transcriptions, 0)
        source.release()
    }

    // S4
    func testStopCancelAndReleaseBeforeStartReturnsDiscardTheAttempt() async {
        for end in [{ self.voice.stop() }, { self.voice.cancel() }, { self.voice.shortcutReleased(holdToTalk: true) }, { self.voice.shortcutPressed() }] {
            let source = await open()
            end()
            XCTAssertEqual(voice.phase, .idle)
            XCTAssertFalse(source.startReturned)
            source.release()
            await eventually("source cancelled") { source.cancels == 1 }
            XCTAssertEqual(voice.phase, .idle)
            XCTAssertEqual(transcriptions, 0)
        }
    }

    // S4
    func testANewStartAfterACancelIsNotAffectedByTheLateCompletionOfTheOldOne() async {
        let old = await open()
        voice.cancel()
        let new = await open()
        XCTAssertEqual(voice.phase, .opening)
        old.release()
        await eventually("old cancelled") { old.cancels == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(voice.phase, .opening)
        XCTAssertEqual(new.cancels, 0)
        new.deliver()
        await eventually("recording") { self.voice.phase == .recording }
        // Samples the old source delivers late are ignored.
        old.deliver()
        XCTAssertEqual(voice.phase, .recording)
        new.release()
    }

    func testAFailureToOpenEndsTheAttemptAndSaysSo() async {
        let source = await open()
        source.startError = VoiceError.noInput
        source.release()
        await eventually("idle with a message") { self.voice.phase == .idle && !self.failures.isEmpty }
        XCTAssertTrue(failures[0].hasPrefix("Could not start recording:"))
        XCTAssertEqual(events.last, "released")
    }

    func testAFailureWhileOpeningEndsTheAttempt() async {
        let source = await open()
        source.onFailure?("gave up")
        await eventually("idle") { self.voice.phase == .idle }
        XCTAssertEqual(failures, ["gave up"])
        source.release()
    }

    // S5: the hand-over hooks
    func testTheWakeMicrophoneClosesBeforeTheSourceOpensAndIsReleasedAfterEveryEnd() async {
        let first = await open()
        await eventually("events") { self.events.count >= 2 }
        XCTAssertEqual(Array(events.prefix(2)), ["will", "start"])
        first.release()
        first.deliver()
        await eventually("recording") { self.voice.phase == .recording }
        voice.stop() // too short
        await eventually("released") { self.events.last == "released" }
        XCTAssertEqual(events.filter { $0 == "released" }.count, 1)
        XCTAssertFalse(voice.isUsingMicrophone)

        let second = await open()
        second.release()
        second.deliver()
        await eventually("recording") { self.voice.phase == .recording }
        voice.cancel()
        await eventually("released twice") { self.events.filter { $0 == "released" }.count == 2 }
    }

    func testTheMicrophoneStaysInUseUntilACancelledOpeningHasClosedIt() async {
        let source = await open()
        voice.cancel()
        XCTAssertTrue(voice.isUsingMicrophone)
        XCTAssertFalse(events.contains("released"))
        source.release()
        await eventually("released") { self.events.contains("released") }
        XCTAssertFalse(voice.isUsingMicrophone)
    }

    func testAStartThatLosesItsPermissionNeverOpensTheMicrophone() async {
        voice.microphoneAllowed = { false }
        voice.start(.microphone)
        await eventually("failure") { !self.failures.isEmpty }
        XCTAssertTrue(sources.isEmpty)
        XCTAssertFalse(events.contains("will"))
        XCTAssertEqual(voice.phase, .idle)
    }
}

// MARK: Wake phrase hand-over

@MainActor
private final class ListenerMic: ConversationListening {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    private(set) var isOpen = false
    func start() async throws { isOpen = true }
    func stop() { isOpen = false }
    func cutNow() {}
}

/// The listener and two voice controllers wired as `WakeWordController` wires them.
@MainActor
final class VoiceWakeHandOverTests: XCTestCase {
    private var listener: WakeWordListener!
    private var mics: [ListenerMic] = []
    private var chat: VoiceController!
    private var dictation: VoiceController!
    private var sources: [SlowSource] = []
    private var quiet: String?

    override func setUp() async throws {
        mics = []
        sources = []
        quiet = nil
        listener = WakeWordListener()
        listener.petName = { "Ghost" }
        listener.microphoneAllowed = { true }
        listener.quietReason = { [unowned self] in quiet }
        listener.quietCheckInterval = 0.01
        listener.makeMic = { [unowned self] in
            let mic = ListenerMic()
            mics.append(mic)
            return mic
        }
        chat = makeVoice()
        dictation = makeVoice()
        listener.conversationActive = { [unowned self] in chat.isUsingMicrophone || dictation.isUsingMicrophone }
        listener.setEnabled(true)
        await eventually("waiting") { self.listener.status == .waiting }
    }

    override func tearDown() async throws {
        for source in sources { source.release() }
        chat.cancel()
        dictation.cancel()
        listener.setEnabled(false)
    }

    private func makeVoice() -> VoiceController {
        let voice = VoiceController()
        voice.isEnabled = { true }
        voice.microphoneAllowed = { true }
        voice.makeMicrophone = { [unowned self] in
            let source = SlowSource()
            sources.append(source)
            return source
        }
        voice.makeTranscriber = { Transcriber(baseURL: "http://127.0.0.1:9/v1", model: "none", apiKey: nil, timeout: 1) }
        voice.onFailure = { _, _ in }
        voice.willOpenMicrophone = { [unowned self] in listener.conversationStarted() }
        voice.didReleaseMicrophone = { [unowned self] in
            guard !chat.isUsingMicrophone, !dictation.isUsingMicrophone else { return }
            listener.conversationEnded()
        }
        return voice
    }

    private func eventually(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    // S5
    func testTheWakeMicrophoneIsClosedBeforeTheSourceStartsAndStaysClosedWhileRecording() async {
        let wake = mics[0]
        XCTAssertTrue(wake.isOpen)
        chat.start(.microphone)
        await eventually("source started") { self.sources.first?.startCalls == 1 }
        XCTAssertFalse(wake.isOpen, "the wake microphone closes before the voice note's start is called")
        XCTAssertEqual(listener.status, .inConversation)
        sources[0].release()
        sources[0].deliver()
        await eventually("recording") { self.chat.phase == .recording }
        // The quiet check runs many times meanwhile and must not reopen anything.
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(mics.count, 1)
        XCTAssertEqual(listener.status, .inConversation)
    }

    // S5
    func testTheListenerWaitsAgainWithANewMicrophoneAfterEveryWayARecordingEnds() async {
        for end in [{ self.chat.cancel() }, { self.chat.stop() }] {
            let opened = mics.count
            chat.start(.microphone)
            await eventually("source started") { self.sources.last?.startCalls == 1 && self.chat.phase == .opening }
            let source = sources.last!
            source.release()
            source.deliver()
            await eventually("recording") { self.chat.phase == .recording }
            end()
            await eventually("waiting again") { self.listener.status == .waiting && self.mics.count == opened + 1 }
            XCTAssertTrue(mics.last!.isOpen)
        }
    }

    // S5
    func testAFailedOpenListensAgain() async {
        chat.start(.microphone)
        await eventually("opening") { self.sources.first?.startCalls == 1 }
        sources[0].startError = VoiceError.noInput
        sources[0].release()
        await eventually("waiting again") { self.listener.status == .waiting && self.mics.count == 2 }
    }

    // The chat and the dictation share the listener: it reopens only when both have let go.
    func testTheListenerReopensOnlyWhenBothVoiceControllersHaveLetGo() async {
        chat.start(.microphone)
        await eventually("chat opening") { self.sources.count == 1 && self.sources[0].startCalls == 1 }
        dictation.start(.microphone)
        await eventually("dictation opening") { self.sources.count == 2 && self.sources[1].startCalls == 1 }
        chat.cancel()
        sources[0].release()
        await eventually("chat released") { !self.chat.isUsingMicrophone }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(listener.status, .inConversation)
        XCTAssertEqual(mics.count, 1)
        dictation.cancel()
        sources[1].release()
        await eventually("waiting again") { self.listener.status == .waiting && self.mics.count == 2 }
    }

    // S7
    func testAMeetingStartClosesTheWakeMicrophoneThroughTheQuietCheck() async {
        quiet = "a meeting recording"
        listener.checkQuietNow()
        XCTAssertEqual(listener.status, .paused("a meeting recording"))
        XCTAssertFalse(mics[0].isOpen)
        quiet = nil
        await eventually("listening again") { self.listener.status == .waiting && self.mics.count == 2 }
    }
}

@MainActor
private final class RecorderMic: ConversationListening {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    var onStart: () -> Void = {}
    func start() async throws { onStart() }
    func stop() {}
    func cutNow() {}
}

@MainActor
final class SpokenMessageRecorderHookTests: XCTestCase {
    // S7
    func testVoiceModeTellsTheWakePhraseBeforeItOpensItsMicrophone() async {
        var order: [String] = []
        let mic = RecorderMic()
        mic.onStart = { order.append("start") }
        let recorder = SpokenMessageRecorder()
        recorder.echo = DesktopEchoGuard()
        recorder.microphoneAllowed = { true }
        recorder.quietCheckInterval = 3600
        recorder.willOpenMic = { order.append("will") }
        recorder.makeMic = { order.append("make"); return mic }
        recorder.press()
        for _ in 0..<40 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(order, ["will", "make", "start"])
        recorder.cancel()
    }
}
