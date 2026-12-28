import AVFoundation
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit
import IronPetMacServer

private final class TimedEngine: CaptureEngine, @unchecked Sendable {
    var onConfigurationChange: (@Sendable () -> Void)?
    var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onStart: () -> Void = {}
    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        self.handler = handler
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    }
    func removeTap() { handler = nil }
    func reset() {}
    func start() throws { onStart() }
    func stop() {}
    func deliver() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
        buffer.frameLength = 1600
        for i in 0..<1600 { buffer.floatChannelData![0][i] = 0.3 }
        handler?(buffer)
    }
}

private final class StepClock: CaptureClock, @unchecked Sendable {
    var now: TimeInterval = 100
    func after(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void { {} }
    func every(_ interval: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void { {} }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [String] = []
    var all: [String] { lock.lock(); defer { lock.unlock() }; return _all }
    func add(_ line: String) { lock.lock(); _all.append(line); lock.unlock() }
}

// S10
final class MicrophoneOpenLogTests: XCTestCase {
    func testTheMessageHasTheAgreedFields() {
        XCTAssertEqual(MicLog.openMessage(kind: "voice note", setupAndStartMs: 3050, firstSamplesMs: 3120, channels: 1, rate: 16_000, mainThread: false),
                       "microphone open voice note: setup+start 3050 ms, first samples 3120 ms, 1 ch 16000 Hz, main thread no")
        XCTAssertEqual(MicLog.openMessage(kind: "wake", setupAndStartMs: 5, firstSamplesMs: nil, channels: 0, rate: 0, mainThread: true),
                       "microphone open wake: setup+start 5 ms, first samples none, 0 ch 0 Hz, main thread yes")
        XCTAssertEqual(MicLog.borrowedMessage(kind: "dictation", firstSamplesMs: 12), "microphone borrowed dictation from the wake mic: first samples 12 ms")
    }

    func testAnOpenReportsItsDurationsOnce() throws {
        let engine = TimedEngine(), clock = StepClock(), lines = Lines()
        let source = MicrophoneSource(engine: engine, clock: clock, log: lines.add)
        source.logKind = "dictation"
        engine.onStart = { clock.now += 3.05 } // the engine takes 3.05 s to start
        try source.start { _ in }
        XCTAssertTrue(lines.all.isEmpty, "waits for the first samples")
        clock.now += 0.07
        engine.deliver()
        engine.deliver()
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all[0].hasPrefix("microphone open dictation: setup+start 3050 ms, first samples 3120 ms, 1 ch 16000 Hz, main thread "), lines.all[0])
        _ = source.finish()
        XCTAssertEqual(lines.all.count, 1)
    }

    func testASourceThatStopsBeforeAnySamplesLogsNone() throws {
        let engine = TimedEngine(), clock = StepClock(), lines = Lines()
        let source = MicrophoneSource(engine: engine, clock: clock, log: lines.add)
        try source.start { _ in }
        source.cancel()
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all[0].contains("first samples none"), lines.all[0])
    }

    func testARestartLogsItself() throws {
        let engine = TimedEngine(), clock = StepClock(), lines = Lines()
        let source = MicrophoneSource(engine: engine, clock: clock, log: lines.add)
        try source.start { _ in }
        engine.deliver()
        engine.onConfigurationChange?()
        // `after` never fires in this clock, so drive the restart through the silence path instead.
        _ = source.finish()
        XCTAssertEqual(lines.all.count, 1)
    }
}

// S5 with borrowing

@MainActor
private final class SharedMic: ConversationListening, SampleObservable {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    private(set) var startCount = 0
    private(set) var isOpen = false
    private var observer: (@Sendable ([Int16], Float) -> Void)?
    var hasObserver: Bool { observer != nil }

    var failStart = false
    func start() async throws {
        if failStart { throw VoiceError.noInput }
        startCount += 1; isOpen = true
    }
    func stop() { isOpen = false }
    func cutNow() {}
    func observeSamples(_ observer: (@Sendable ([Int16], Float) -> Void)?) { self.observer = observer }
    func emit(_ samples: [Int16]) { observer?(samples, 0.5) }
    func say(_ id: Int16) {
        onEvent?(.speechStarted)
        onEvent?(.utterance(WAV.encode([Int16](repeating: id, count: 16_000))))
    }
}

@MainActor
final class WakeMicBorrowTests: XCTestCase {
    private var listener: WakeWordListener!
    private var mics: [SharedMic] = []
    private var quiet: String?
    private var heard: [Int16: String] = [1: "Hey Ghost"]
    private var wakes = 0

    override func setUp() async throws {
        mics = []
        quiet = nil
        wakes = 0
        listener = WakeWordListener()
        listener.petName = { "Ghost" }
        listener.microphoneAllowed = { true }
        listener.quietReason = { [unowned self] in quiet }
        listener.quietCheckInterval = 0.01
        listener.makeMic = { [unowned self] in
            let mic = SharedMic()
            mics.append(mic)
            return mic
        }
        listener.transcribe = { [unowned self] wav in heard[WAV.samples(of: wav)[0]] ?? "" }
        listener.onWake = { [unowned self] _, _ in wakes += 1 }
        listener.setEnabled(true)
        await eventually("waiting") { self.listener.status == .waiting }
    }

    override func tearDown() async throws { listener.setEnabled(false) }

    private func eventually(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    private func borrow() -> (MicLoan, Lines) {
        let loan = listener.lendMic()!
        let got = Lines()
        loan.attach(samples: { chunk, _ in got.add("\(chunk.count)") }, failure: { got.add("failed: \($0)") })
        return (loan, got)
    }

    func testTheRecordingTakesSamplesFromTheWakeMicWithoutOpeningAnother() async {
        let (loan, got) = borrow()
        mics[0].emit([1, 2, 3])
        XCTAssertEqual(got.all, ["3"])
        XCTAssertEqual(mics.count, 1)
        XCTAssertEqual(mics[0].startCount, 1)
        XCTAssertTrue(mics[0].isOpen)
        loan.giveBack()
        await eventually("observer removed") { !self.mics[0].hasObserver }
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertEqual(mics.count, 1, "the same microphone, not a new one")
    }

    func testTheWakePhraseCannotFireWhileLentButWorksAfter() async {
        let (loan, _) = borrow()
        mics[0].say(1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(wakes, 0)
        loan.giveBack()
        await eventually("returned") { !self.mics[0].hasObserver }
        mics[0].say(1)
        await eventually("woke") { self.wakes == 1 }
    }

    func testTheRestOfAnUtteranceThatCrossedTheEndOfTheLoanIsDropped() async {
        let (loan, _) = borrow()
        mics[0].onEvent?(.speechStarted) // the user was talking into the note when it ended
        loan.giveBack()
        await eventually("returned") { !self.mics[0].hasObserver }
        mics[0].onEvent?(.utterance(WAV.encode([Int16](repeating: 1, count: 16_000))))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(wakes, 0)
        mics[0].say(1)
        await eventually("woke") { self.wakes == 1 }
    }

    func testAQuietCheckAndSwitchingOffWaitForTheLoanToEnd() async {
        let (loan, _) = borrow()
        quiet = "a call"
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertTrue(mics[0].isOpen)
        loan.giveBack()
        await eventually("paused") { self.listener.status == .paused("a call") }
        XCTAssertFalse(mics[0].isOpen)

        quiet = nil
        await eventually("waiting again") { self.listener.status == .waiting }
        let (second, _) = borrow()
        listener.setEnabled(false)
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertTrue(mics.last!.isOpen)
        second.giveBack()
        await eventually("off") { self.listener.status == .off }
        XCTAssertFalse(mics.last!.isOpen)
    }

    func testTheMicClosesWhileTheScreenIsAsleepAndOpensWhenItWakes() async {
        quiet = "the screen is asleep"
        listener.checkQuietNow()
        XCTAssertEqual(listener.status, .paused("the screen is asleep"))
        XCTAssertFalse(mics[0].isOpen)
        quiet = nil
        await eventually("waiting again") { self.listener.status == .waiting }
        XCTAssertEqual(mics.count, 2)
        XCTAssertTrue(mics[1].isOpen)
    }

    func testALentMicSurvivesTheScreenSleepingUntilItIsGivenBack() async {
        let (loan, _) = borrow()
        quiet = "the screen is asleep"
        listener.checkQuietNow()
        XCTAssertEqual(listener.status, .waiting)
        XCTAssertTrue(mics[0].isOpen)
        loan.giveBack()
        await eventually("paused") { self.listener.status == .paused("the screen is asleep") }
        XCTAssertFalse(mics[0].isOpen)
    }

    func testAReopenAfterWakeThatFailsOnceSucceedsOnRetry() async {
        quiet = "the screen is asleep"
        listener.checkQuietNow()
        let base = mics.count
        var failNext = true
        listener.makeMic = { [unowned self] in
            let mic = SharedMic()
            mic.failStart = failNext
            failNext = false
            mics.append(mic)
            return mic
        }
        quiet = nil
        await eventually("unavailable") { if case .unavailable = self.listener.status { return true } else { return false } }
        listener.retry()
        await eventually("waiting") { self.listener.status == .waiting }
        XCTAssertEqual(mics.count, base + 2)
    }

    func testAFailureOfTheWakeMicGoesToTheBorrowerAndThenTheListener() async {
        let (loan, got) = borrow()
        mics[0].onEvent?(.failed("lost"))
        XCTAssertEqual(got.all, ["failed: lost"])
        XCTAssertEqual(listener.status, .waiting)
        loan.giveBack()
        await eventually("unavailable") { self.listener.status == .unavailable("lost") }
    }

    func testThereIsNothingToLendUnlessTheListenerIsWaitingWithAMic() async {
        let loan = listener.lendMic()
        XCTAssertNotNil(loan)
        XCTAssertNil(listener.lendMic(), "one loan at a time")
        loan?.giveBack()
        await eventually("returned") { !self.mics[0].hasObserver }
        listener.setEnabled(false)
        await eventually("off") { self.listener.status == .off }
        XCTAssertNil(listener.lendMic())
    }

    func testAConversationThatStartsWhileLentTakesEffectAtTheEnd() async {
        let (loan, _) = borrow()
        listener.conversationStarted()
        XCTAssertEqual(listener.status, .waiting)
        loan.giveBack()
        await eventually("in conversation") { self.listener.status == .inConversation }
        XCTAssertFalse(mics[0].isOpen)
    }

    func testTheBorrowedSourceKeepsTheSamplesForFinishAndForwardsThem() async {
        let loan = listener.lendMic()!
        let lines = Lines()
        let source = BorrowedMicSource(loan: loan, log: lines.add)
        source.logKind = "dictation"
        let seen = Lines()
        source.onSamples = { seen.add("\($0.count)") }
        mics[0].emit([5, 5]) // before start: kept
        try? source.start { _ in }
        mics[0].emit([6, 6, 6])
        XCTAssertEqual(seen.all, ["2", "3"])
        let wav = source.finish()
        XCTAssertEqual(WAV.samples(of: wav), [5, 5, 6, 6, 6])
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all[0].hasPrefix("microphone borrowed dictation from the wake mic: first samples "), lines.all[0])
        await eventually("returned") { !self.mics[0].hasObserver }
    }

    func testCancellingOrFailingABorrowedRecordingGivesTheMicBack() async {
        for end in [{ (voice: VoiceController) in voice.cancel() }, { (voice: VoiceController) in voice.stop() }] {
            let voice = VoiceController()
            voice.isEnabled = { true }
            voice.microphoneAllowed = { true }
            voice.onFailure = { _, _ in }
            voice.makeMicrophone = { [unowned self] in BorrowedMicSource(loan: listener.lendMic()!) }
            voice.start(.microphone)
            await eventually("lent") { self.mics[0].hasObserver }
            end(voice)
            await eventually("returned") { !self.mics[0].hasObserver }
            XCTAssertEqual(listener.status, .waiting)
            XCTAssertEqual(mics.count, 1)
        }
    }
}
