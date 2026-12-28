import AVFoundation
import Foundation
import IronPetCore
import IronPetKit
import IronPetMacServer

/// The microphone for a spoken message. One `AVAudioEngine` with voice processing on, which also removes echo and noise.
/// Engine setup, restarts and teardown run on a serial queue so a Bluetooth headset switching profiles never freezes the main
/// thread. Each buffer goes to a serial queue, where an `UtteranceCutter` finds where the user starts and stops talking; only
/// those moments reach the main actor.
@MainActor
final class ConversationMic: ConversationListening, SampleObservable {
    typealias Event = ConversationMicEvent

    var onEvent: ((Event) -> Void)?
    let levels = LevelBuffer()
    /// Whether the pet's voice plays. Takes effect on the cutter's queue, before the next frame is judged.
    var playback = false {
        didSet { cutting.setPlayback(playback) }
    }

    /// Whether something reads `levels`. The voice conversation's bar does. The wake microphone is read by nobody, so it runs no
    /// 25 Hz timer. Turning it on while the microphone is open starts the timer, and turning it off stops it.
    var levelsWanted: Bool {
        didSet {
            guard levelsWanted != oldValue, running else { return }
            if levelsWanted { startLevelTimer() } else { stopLevelTimer() }
        }
    }
    var levelTimerRunning: Bool { levelTimer != nil }

    private let engine: ConversationEngine
    private let engineQueue: DispatchQueue
    private let runner: EngineRunner
    private let cutting: CuttingState
    /// Called on the cutter's queue when a sound came close to the start threshold but stayed under it.
    var onNearMiss: (@Sendable (VoiceActivity.NearMiss) -> Void)? {
        didSet { cutting.setNearMissHandler(onNearMiss) }
    }
    private var observer: NSObjectProtocol?
    /// A manual switch of the default input (headset to built-in microphone and back) does not always post a configuration change
    /// for this engine, so the mic also follows the system's default input itself.
    private var inputWatcher: DefaultInputWatcher?
    private var levelTimer: Timer?
    private var running = false
    private var opening = false
    private var stopRequested = false
    private let clock: CaptureClock
    private let retry: RestartRetry
    private var cancelRestartStart: (() -> Void)?
    private let sampleObserver = SampleObserverBox()

    /// `clock` defaults to the engine's own serial queue so restarts and retries run off the main thread. Tests pass a
    /// stepping clock to drive retry backoff deterministically.
    init(voiceProcessing: Bool = true, tuning: VoiceActivity.Tuning = VoiceActivity.Tuning(),
         clock: CaptureClock? = nil, engine: ConversationEngine? = nil,
         startEngine: (@Sendable () throws -> Void)? = nil, log: @escaping @Sendable (String) -> Void = { MicLog.logOpen($0) }) {
        let queue = DispatchQueue(label: "ironpet.conversation-mic.engine", qos: .userInitiated)
        let resolvedClock = clock ?? DispatchCaptureClock(queue: queue)
        let resolvedEngine = engine ?? AVConversationEngine(voiceProcessing: voiceProcessing)
        let cutting = CuttingState(tuning: tuning)
        let timing = MicOpenTracking(make: { MicOpenTimer(kind: $0, emit: log) })
        let kind = voiceProcessing ? "voice mode" : "wake"
        self.levelsWanted = voiceProcessing
        self.engineQueue = queue
        self.clock = resolvedClock
        self.engine = resolvedEngine
        self.cutting = cutting
        self.retry = RestartRetry(clock: resolvedClock)
        self.runner = EngineRunner(engine: resolvedEngine, voiceProcessing: voiceProcessing, kind: kind,
                                   timing: timing, cutting: cutting, levels: levels,
                                   sampleObserver: sampleObserver, startEngine: startEngine)
        self.runner.onEvent = { [weak self] event in
            Task { @MainActor in self?.onEvent?(event) }
        }
    }

    func observeSamples(_ observer: (@Sendable ([Int16], Float) -> Void)?) { sampleObserver.set(observer) }

    func start() async throws {
        guard !running, !opening else { return }
        opening = true
        stopRequested = false
        let runner = runner
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                engineQueue.async {
                    do {
                        try runner.start()
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            opening = false
            throw error
        }
        opening = false
        guard !stopRequested else { return }
        running = true
        levels.reset()
        if levelsWanted { startLevelTimer() }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine.notificationSource, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }
        }
        inputWatcher = DefaultInputWatcher { [weak self] in
            // The watcher delivers on the main queue.
            MainActor.assumeIsolated { self?.defaultInputChanged() }
        }
    }

    private func startLevelTimer() {
        guard levelTimer == nil else { return }
        let timer = Timer(timeInterval: LevelBuffer.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.levels.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    /// Channel 0 alone, so the reference channels are not mixed in and do not dilute the level.
    nonisolated static func firstChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        let format = buffer.format
        guard format.channelCount > 1, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let source = buffer.floatChannelData?[0],
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let target = copy.floatChannelData?[0] else { return buffer }
        target.update(from: source, count: Int(buffer.frameLength))
        copy.frameLength = buffer.frameLength
        return copy
    }

    func defaultInputChanged() { restart() }

    /// A device change (headphones plugged in, a Bluetooth headset switching profile) stops the engine. Starts it again on
    /// the new device, dropping the utterance in progress. The new device is often not ready on the first try, so a failed
    /// start is retried for about 30 s before the failure is reported. A change during a cycle replaces that cycle.
    func restart() {
        guard running else { return }
        // After the reset on the cutter's queue, so no event from before the change arrives after it.
        cutting.reset { [weak self] in
            Task { @MainActor in self?.onEvent?(.discarded) }
        }
        cancelRestartStart?()
        retry.cancel()
        let retry = retry
        let runner = runner
        // Dispatched through the clock so the first attempt also runs off the main thread in production, while a test clock
        // drives the whole cycle deterministically.
        cancelRestartStart = clock.after(0) { [weak self] in
            retry.run(attempt: {
                try runner.restartAttempt()
            }, onFailure: { error, attempt in
                MicLog.restartFailed(error, attempt: attempt, reason: "conversation microphone")
            }, onSuccess: { attempt in
                MicLog.restarted(reason: "conversation microphone", attempt: attempt)
            }, onGiveUp: { [weak self] error in
                MicLog.gaveUp(error)
                Task { @MainActor in
                    guard let self, self.running else { return }
                    self.onEvent?(.failed("The microphone stopped and could not be restarted. Check the input device and try again."))
                }
            })
        }
    }

    func stop() {
        guard running || opening else { return }
        running = false
        stopRequested = true
        cancelRestartStart?()
        cancelRestartStart = nil
        retry.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        inputWatcher = nil
        stopLevelTimer()
        cutting.reset()
        // Queued behind any `start()` or `restartAttempt()` in flight so stopping never blocks the main thread on the engine lock.
        let runner = runner
        engineQueue.async { runner.stop() }
    }

    func cutNow() {
        cutting.flush { [weak self] event in
            Task { @MainActor in self?.onEvent?(event) }
        }
    }
}

/// Runs `ConversationEngine` setup, restarts and teardown off the main thread. `engineLock` serialises `start`, `restartAttempt`
/// and `stop` even when a test drives retries through a synchronous clock.
private final class EngineRunner: @unchecked Sendable {
    private let engine: ConversationEngine
    private let voiceProcessing: Bool
    private let kind: String
    private let timing: MicOpenTracking
    private let cutting: CuttingState
    private let levels: LevelBuffer
    private let sampleObserver: SampleObserverBox
    private let startEngine: (@Sendable () throws -> Void)?
    private let engineLock = NSRecursiveLock()
    private var active = false
    /// Set once in `ConversationMic.init` before any method runs.
    var onEvent: (@Sendable (ConversationMicEvent) -> Void)?

    init(engine: ConversationEngine, voiceProcessing: Bool, kind: String, timing: MicOpenTracking,
         cutting: CuttingState, levels: LevelBuffer, sampleObserver: SampleObserverBox,
         startEngine: (@Sendable () throws -> Void)?) {
        self.engine = engine
        self.voiceProcessing = voiceProcessing
        self.kind = kind
        self.timing = timing
        self.cutting = cutting
        self.levels = levels
        self.sampleObserver = sampleObserver
        self.startEngine = startEngine
    }

    func start() throws {
        engineLock.lock()
        defer { engineLock.unlock() }
        timing.begin(kind)
        if voiceProcessing, startEngine == nil { try engine.enableVoiceProcessing() }
        try startOrInstall()
        timing.startReturned()
        active = true
    }

    func restartAttempt() throws {
        engineLock.lock()
        defer { engineLock.unlock() }
        guard active else { return }
        timing.begin("restart")
        engine.removeTap()
        engine.stop()
        // The engine keeps the formats of the device it last ran on, and starting it with them fails with -10868
        // when the new device has another sample rate.
        engine.reset()
        try startOrInstall()
        timing.startReturned()
    }

    func stop() {
        engineLock.lock()
        defer { engineLock.unlock() }
        let wasActive = active
        active = false
        timing.sourceStopped()
        guard wasActive else { return }
        engine.removeTap()
        engine.stop()
        if voiceProcessing { engine.disableVoiceProcessing() }
    }

    private func startOrInstall() throws {
        if let startEngine { try startEngine() } else { try installTapAndStart() }
    }

    /// Reads the input format from the engine each time, so a restart after a device change builds the tap and the converter
    /// for the new device's sample rate and not the previous one's.
    private func installTapAndStart() throws {
        let cutting = cutting
        let levels = levels
        let converter = AdaptiveConverter()
        let timing = timing
        let sampleObserver = sampleObserver
        let emit = onEvent
        try engine.connectOutputPath()
        _ = try engine.installTap { buffer in
            timing.firstBuffer(buffer)
            let floats = converter.convert(ConversationMic.firstChannel(of: buffer))
            guard !floats.isEmpty else { return }
            let level = PCMConverter.level(of: floats[...])
            levels.record(level)
            let samples = PCMConverter.int16(floats)
            sampleObserver.deliver(samples, level)
            cutting.feed(samples, level: level) { event in emit?(event) }
        }
        do {
            try engine.start()
        } catch {
            engine.removeTap()
            throw error
        }
    }
}

/// The one observer of a microphone's samples, set from the main actor and called on the audio thread.
final class SampleObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: (@Sendable ([Int16], Float) -> Void)?

    func set(_ new: (@Sendable ([Int16], Float) -> Void)?) {
        lock.lock(); observer = new; lock.unlock()
    }

    func deliver(_ samples: [Int16], _ level: Float) {
        lock.lock(); let current = observer; lock.unlock()
        current?(samples, level)
    }
}

/// The cutter and its playback flag, used only on their own serial queue.
private final class CuttingState: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ironpet.conversation-mic")
    private var cutter: UtteranceCutter
    private var onNearMiss: (@Sendable (VoiceActivity.NearMiss) -> Void)?

    init(tuning: VoiceActivity.Tuning) { cutter = UtteranceCutter(tuning: tuning) }

    func setNearMissHandler(_ handler: (@Sendable (VoiceActivity.NearMiss) -> Void)?) {
        queue.async { self.onNearMiss = handler }
    }

    func feed(_ samples: [Int16], level: Float, emit: @escaping @Sendable (ConversationMic.Event) -> Void) {
        queue.async {
            switch self.cutter.feed(samples, level: level) {
            case .started: emit(.speechStarted)
            case .piece(let wav): emit(.piece(wav))
            case .finished(let wav): emit(.utterance(wav))
            case .discarded: emit(.discarded)
            case nil: break
            }
            if let miss = self.cutter.activity.takeNearMiss() { self.onNearMiss?(miss) }
        }
    }

    /// Ends the utterance in progress and reports it, or reports that there was none.
    func flush(emit: @escaping @Sendable (ConversationMic.Event) -> Void) {
        queue.async {
            if let wav = self.cutter.flush() { emit(.utterance(wav)) } else { emit(.discarded) }
        }
    }

    func setPlayback(_ playing: Bool) {
        queue.async { self.cutter.activity.playback = playing }
    }

    func reset(then done: (@Sendable () -> Void)? = nil) {
        queue.async {
            self.cutter.reset()
            done?()
        }
    }
}
