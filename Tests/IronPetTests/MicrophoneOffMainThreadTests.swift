import AVFoundation
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit
import XCTest
import IronPetMacServer

/// A `ConversationEngine` fake that records which thread each engine method ran on, and can hold `start()` on a semaphore
/// to simulate a Bluetooth headset taking several seconds to switch profiles.
private final class ThreadRecordingConversationEngine: ConversationEngine, @unchecked Sendable {
    var notificationSource: AVAudioEngine? { nil }
    private let lock = NSLock()
    private(set) var calls: [(name: String, mainThread: Bool)] = []
    private(set) var stopped = false
    private(set) var enteredStart = false
    var gate: DispatchSemaphore?
    private var tap: (@Sendable (AVAudioPCMBuffer) -> Void)?

    private func record(_ name: String) {
        lock.lock()
        calls.append((name, Thread.isMainThread))
        lock.unlock()
    }

    func snapshotCalls() -> [(name: String, mainThread: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func hasEnteredStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enteredStart
    }

    func enableVoiceProcessing() throws { record("enableVoiceProcessing") }
    func connectOutputPath() throws { record("connectOutputPath") }

    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        record("installTap")
        lock.lock()
        tap = handler
        lock.unlock()
        return AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    }

    func removeTap() { record("removeTap") }
    func reset() { record("reset") }

    func start() throws {
        record("start")
        lock.lock()
        enteredStart = true
        lock.unlock()
        gate?.wait()
        lock.lock()
        let handler = tap
        lock.unlock()
        if let handler,
           let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
           let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160) {
            buffer.frameLength = 160
            handler(buffer)
        }
    }

    func stop() {
        record("stop")
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func disableVoiceProcessing() { record("disableVoiceProcessing") }
}

private final class ThreadRecordingCaptureEngine: CaptureEngine, @unchecked Sendable {
    var onConfigurationChange: (@Sendable () -> Void)?
    private let lock = NSLock()
    private(set) var mainThreads: [Bool] = []
    private var tap: (@Sendable (AVAudioPCMBuffer) -> Void)?

    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        lock.lock()
        mainThreads.append(Thread.isMainThread)
        tap = handler
        lock.unlock()
        return AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    }

    func removeTap() {}
    func reset() {}

    func start() throws {
        lock.lock()
        mainThreads.append(Thread.isMainThread)
        let handler = tap
        lock.unlock()
        if let handler,
           let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
           let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160) {
            buffer.frameLength = 160
            handler(buffer)
        }
    }

    func stop() {}

    func snapshotMainThreads() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return mainThreads
    }
}

private final class BlockingStreamingSource: StreamingSource, @unchecked Sendable {
    var sink: (@Sendable ([Int16]) -> Void)?
    var onFailure: (@Sendable (String) -> Void)?
    var onSamples: (@Sendable ([Int16]) -> Void)?
    let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var entered = false
    private var wasCancelled = false
    private(set) var startedOnMainThread: Bool?

    func hasEnteredStart() -> Bool { lock.lock(); defer { lock.unlock() }; return entered }
    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return wasCancelled }

    func start(level: @escaping @Sendable (Float) -> Void) throws {
        lock.lock()
        startedOnMainThread = Thread.isMainThread
        entered = true
        lock.unlock()
        gate.wait()
    }

    func finish() -> Data { Data() }
    func cancel() { lock.lock(); wasCancelled = true; lock.unlock() }
}

private final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

@MainActor
private final class SlowConversationMic: ConversationListening {
    var onEvent: ((ConversationMicEvent) -> Void)?
    let levels = LevelBuffer()
    var playback = false
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private var continuation: CheckedContinuation<Void, Error>?

    func start() async throws {
        startCalls += 1
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func finishStart(error: Error? = nil) {
        let pending = continuation
        continuation = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }

    func stop() { stopCalls += 1 }
    func cutNow() {}
}

@MainActor
final class MicrophoneOffMainThreadTests: XCTestCase {
    private func eventually(_ message: String, _ condition: @escaping () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), message)
    }

    // MARK: ConversationMic (wake & voice mode)

    func testConversationMicStartsAndRestartsOffTheMainThread() async throws {
        let engine = ThreadRecordingConversationEngine()
        let logs = LogCollector()
        let mic = ConversationMic(voiceProcessing: false, engine: engine, log: { logs.append($0) })
        try await mic.start()
        await eventually("initial open log emitted") { logs.snapshot().contains { $0.contains("microphone open wake:") } }

        mic.restart()
        await eventually("restart open log emitted") { logs.snapshot().contains { $0.contains("microphone open restart:") } }
        mic.stop()
        await eventually("engine stopped") { engine.isStopped() }

        let calls = engine.snapshotCalls()
        XCTAssertFalse(calls.isEmpty)
        XCTAssertTrue(calls.allSatisfy { !$0.mainThread }, "expected all ConversationEngine calls off main thread, got: \(calls)")
        let lines = logs.snapshot()
        XCTAssertTrue(lines.contains { $0.contains("microphone open wake:") && $0.contains("main thread no") }, "got: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("microphone open restart:") && $0.contains("main thread no") }, "got: \(lines)")
    }

    func testConversationMicStopWhileStartIsBlockedDoesNotBlockTheMainThread() async {
        let engine = ThreadRecordingConversationEngine()
        let gate = DispatchSemaphore(value: 0)
        engine.gate = gate
        let mic = ConversationMic(voiceProcessing: true, engine: engine, log: { _ in })

        let startTask = Task { try? await mic.start() }
        await eventually("engine entered start") { engine.hasEnteredStart() }

        // Stopping on the main actor must return immediately while `engine.start()` is still blocked.
        let began = ProcessInfo.processInfo.systemUptime
        mic.stop()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)

        gate.signal()
        await startTask.value
        await eventually("queued teardown ran after start returned") { engine.isStopped() }
    }

    // MARK: WakeWordListener

    func testWakeWordListenerShowsOpeningWhileMicStartsAndCancelsOnQuiet() async {
        let listener = WakeWordListener()
        let mic = SlowConversationMic()
        var quiet: String?
        listener.microphoneAllowed = { true }
        listener.makeMic = { mic }
        listener.quietReason = { quiet }
        listener.quietCheckInterval = 3600

        listener.setEnabled(true)
        await eventually("mic start called") { mic.startCalls == 1 }
        XCTAssertEqual(listener.status, .starting)
        XCTAssertEqual(listener.status.summary(petName: "Ghost"), "Opening microphone…")

        // A call or recording starts while the wake mic is still opening.
        quiet = "a meeting recording"
        listener.checkQuietNow()
        XCTAssertEqual(listener.status, .paused("a meeting recording"))
        XCTAssertEqual(mic.stopCalls, 1)

        // When the slow open finally returns, the listener stays paused and does not switch to waiting.
        mic.finishStart()
        await Task.yield()
        XCTAssertEqual(listener.status, .paused("a meeting recording"))
        listener.setEnabled(false)
    }

    // MARK: SpokenMessageRecorder (voice mode)

    func testSpokenMessageRecorderShowsOpeningWhileStartingAndCancelsAtOnce() async {
        let recorder = SpokenMessageRecorder()
        let mic = SlowConversationMic()
        var startedCount = 0
        var endedCount = 0
        var failedStartCount = 0
        recorder.echo = DesktopEchoGuard()
        recorder.microphoneAllowed = { true }
        recorder.makeMic = { mic }
        recorder.quietCheckInterval = 3600
        recorder.onStarted = { startedCount += 1 }
        recorder.onEnded = { endedCount += 1 }
        recorder.onStartFailed = { failedStartCount += 1 }

        recorder.press()
        await eventually("recorder enters opening and calls mic.start") { recorder.state == .opening && mic.startCalls == 1 }
        XCTAssertEqual(recorder.state.title, "Opening microphone…")
        XCTAssertEqual(recorder.mood, .working)
        XCTAssertNil(recorder.startedAt)

        // Pressing the shortcut again while opening cancels immediately without waiting for `start()`.
        recorder.press()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(mic.stopCalls, 1)
        XCTAssertEqual(startedCount, 0)
        XCTAssertEqual(endedCount, 0)
        XCTAssertEqual(failedStartCount, 1)

        // Late completion of `start()` is ignored and stopped.
        mic.finishStart()
        await Task.yield()
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(startedCount, 0)
    }

    func testSpokenMessageRecorderTransitionsOpeningToListeningOnResume() async {
        let recorder = SpokenMessageRecorder()
        var mics: [SlowConversationMic] = []
        recorder.echo = DesktopEchoGuard()
        recorder.microphoneAllowed = { true }
        recorder.makeMic = {
            let next = SlowConversationMic()
            mics.append(next)
            return next
        }
        recorder.quietCheckInterval = 3600

        // Starting with a wake-phrase message goes through `waiting` -> `resume()` -> `opening` -> `listening`.
        recorder.start(withMessage: "check the build")
        await eventually("resume opens mic asynchronously") { recorder.state == .opening && mics.count == 1 && mics[0].startCalls == 1 }
        mics[0].finishStart()
        await eventually("recorder reaches listening") { recorder.state == .listening }
        recorder.cancel()
    }

    func testSpokenMessageRecorderTurnFailedWhileOpeningDropsStaleResumeError() async {
        let recorder = SpokenMessageRecorder()
        let mic = SlowConversationMic()
        var failures: [String] = []
        var ended = 0
        recorder.echo = DesktopEchoGuard()
        recorder.microphoneAllowed = { true }
        recorder.makeMic = { mic }
        recorder.quietCheckInterval = 3600
        recorder.onFailure = { failures.append($0) }
        recorder.onEnded = { ended += 1 }

        recorder.start(withMessage: "check the build")
        await eventually("resume opens mic") { recorder.state == .opening && mic.startCalls == 1 }

        recorder.turnEnded(failed: true)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(mic.stopCalls, 1)

        // A late failure from the abandoned open must not emit a failure after the conversation ended.
        mic.finishStart(error: VoiceError.noInput)
        await Task.yield()
        XCTAssertEqual(failures, [])
        XCTAssertEqual(recorder.state, .idle)
    }

    // MARK: Meetings (LocalTrack + MicrophoneSource)

    func testLocalTrackStartsMicrophoneSourceOffTheMainThread() async throws {
        let engine = ThreadRecordingCaptureEngine()
        let logs = LogCollector()
        let source = MicrophoneSource(engine: engine, log: { logs.append($0) })
        source.logKind = "meeting"
        let track = LocalTrack(source)

        try await track.start(level: { _ in }, samples: { _ in })
        await eventually("meeting open log emitted") { logs.snapshot().contains { $0.contains("microphone open meeting:") } }
        track.stop()

        let threads = engine.snapshotMainThreads()
        XCTAssertFalse(threads.isEmpty)
        XCTAssertTrue(threads.allSatisfy { !$0 }, "expected MicrophoneSource.start off main thread")
        let lines = logs.snapshot()
        XCTAssertTrue(lines.contains { $0.contains("microphone open meeting:") && $0.contains("main thread no") }, "got: \(lines)")
    }

    func testLocalTrackStopWhileStartIsBlockedDoesNotBlockTheMainThread() async {
        let source = BlockingStreamingSource()
        let track = LocalTrack(source)

        let startTask = Task { try? await track.start(level: { _ in }, samples: { _ in }) }
        await eventually("source entered start") { source.hasEnteredStart() }
        XCTAssertEqual(source.startedOnMainThread, false)

        let began = ProcessInfo.processInfo.systemUptime
        track.stop()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 0.2)

        source.gate.signal()
        await startTask.value
        await eventually("cancel ran after start returned") { source.isCancelled() }
    }

    // MARK: LiveDesktopMic

    func testLiveDesktopMicStartsAndRestartsOffTheMainThread() async throws {
        let engine = ThreadRecordingConversationEngine()
        let logs = LogCollector()
        let mic = LiveDesktopMic(engine: engine, voiceProcessing: false, log: { logs.append($0) })
        try await mic.start()
        await eventually("desktop open log emitted") { logs.snapshot().contains { $0.contains("microphone open desktop:") } }

        mic.restartNow()
        await eventually("desktop restart log emitted") { logs.snapshot().contains { $0.contains("microphone open restart:") } }
        mic.stop()
        await eventually("desktop engine stopped") { engine.isStopped() }

        let calls = engine.snapshotCalls()
        XCTAssertFalse(calls.isEmpty)
        XCTAssertTrue(calls.allSatisfy { !$0.mainThread }, "expected all LiveDesktopMic engine calls off main thread, got: \(calls)")
        let lines = logs.snapshot()
        XCTAssertTrue(lines.contains { $0.contains("microphone open desktop:") && $0.contains("main thread no") }, "got: \(lines)")
        XCTAssertTrue(lines.contains { $0.contains("microphone open restart:") && $0.contains("main thread no") }, "got: \(lines)")
    }
}
