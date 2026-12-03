import AVFoundation
import Foundation
import IronPetCore
import IronPetKit

/// The microphone for a spoken message. One `AVAudioEngine` with voice processing on, which also removes echo and noise. Each buffer goes to a serial queue, where an
/// `UtteranceCutter` finds where the user starts and stops talking; only those moments reach the main actor.
@MainActor
final class ConversationMic: ConversationListening {
    typealias Event = ConversationMicEvent

    var onEvent: ((Event) -> Void)?
    let levels = LevelBuffer()
    /// Whether the pet's voice plays. Takes effect on the cutter's queue, before the next frame is judged.
    var playback = false {
        didSet { cutting.setPlayback(playback) }
    }

    private let engine = AVAudioEngine()
    /// Nothing plays through it. Voice processing needs an output path to start, and this node and mixer are that path.
    private let playerNode = AVAudioPlayerNode()
    private let voiceMixer = AVAudioMixerNode()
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
    /// Voice processing removes echo of the pet's own voice, which a conversation needs. Waiting for the wake phrase plays nothing, and
    /// the processing would hold the Mac's audio route open all day, so that microphone runs without it.
    private let voiceProcessing: Bool
    private let retry: RestartRetry
    /// Installs the tap and starts the engine. Tests replace it, since no engine can start without hardware.
    private let startEngine: (() throws -> Void)?

    /// `clock` runs on the main queue, so a retry can touch the engine and `onEvent` without hopping.
    init(voiceProcessing: Bool = true, tuning: VoiceActivity.Tuning = VoiceActivity.Tuning(),
         clock: CaptureClock = DispatchCaptureClock(queue: .main), startEngine: (() throws -> Void)? = nil) {
        self.voiceProcessing = voiceProcessing
        cutting = CuttingState(tuning: tuning)
        self.retry = RestartRetry(clock: clock)
        self.startEngine = startEngine
    }

    func start() throws {
        guard !running else { return }
        if voiceProcessing { try catchingObjCException {
            let input = engine.inputNode
            try input.setVoiceProcessingEnabled(true)
            // Voice processing ducks other apps' audio by default, which would make music drop whenever the mic opens.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            // Not through `mainMixerNode`: with voice processing on, the engine then fails to start (-10875). A mixer of
            // its own straight to the output node works.
            if playerNode.engine == nil {
                engine.attach(playerNode)
                engine.attach(voiceMixer)
            }
            engine.connect(playerNode, to: voiceMixer, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            engine.connect(voiceMixer, to: engine.outputNode, format: engine.outputNode.outputFormat(forBus: 0))
        } }
        try startOrInstall()
        running = true
        levels.reset()
        let timer = Timer(timeInterval: LevelBuffer.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.levels.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }
        }
        inputWatcher = DefaultInputWatcher { [weak self] in
            // The watcher delivers on the main queue.
            MainActor.assumeIsolated { self?.defaultInputChanged() }
        }
    }

    private func startOrInstall() throws {
        if let startEngine { try startEngine() } else { try installTapAndStart() }
    }

    private func installTapAndStart() throws {
        let cutting = cutting
        let levels = levels
        let converter = AdaptiveConverter()
        try catchingObjCException {
            let input = engine.inputNode
            // With voice processing on, the input side reads 0 Hz once the graph is built; the node's output is what the
            // tap gets: the processed microphone on channel 0, then reference channels (9 in all on a MacBook).
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.noInput }
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                let floats = converter.convert(Self.firstChannel(of: buffer))
                guard !floats.isEmpty else { return }
                let level = PCMConverter.level(of: floats[...])
                levels.record(level)
                cutting.feed(PCMConverter.int16(floats), level: level) { event in
                    Task { @MainActor in self?.onEvent?(event) }
                }
            }
            engine.prepare()
            try engine.start()
        }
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
        retry.run(attempt: { [weak self] in
            try MainActor.assumeIsolated { // the clock runs on the main queue
                guard let self, self.running else { return }
                try? catchingObjCException { self.engine.inputNode.removeTap(onBus: 0) }
                try? catchingObjCException { self.engine.stop() }
                try self.startOrInstall()
            }
        }, onFailure: { error, attempt in
            MicLog.restartFailed(error, attempt: attempt, reason: "conversation microphone")
        }, onSuccess: { attempt in
            MicLog.restarted(reason: "conversation microphone", attempt: attempt)
        }, onGiveUp: { [weak self] error in
            MicLog.gaveUp(error)
            MainActor.assumeIsolated { // the clock runs on the main queue
                self?.onEvent?(.failed("The microphone stopped and could not be restarted. Check the input device and try again."))
            }
        })
    }

    func stop() {
        guard running else { return }
        running = false
        retry.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        inputWatcher = nil
        levelTimer?.invalidate()
        levelTimer = nil
        try? catchingObjCException { engine.inputNode.removeTap(onBus: 0) }
        try? catchingObjCException { engine.stop() }
        if voiceProcessing { try? catchingObjCException { try engine.inputNode.setVoiceProcessingEnabled(false) } }
        cutting.reset()
    }

    func cutNow() {
        cutting.flush { [weak self] event in
            Task { @MainActor in self?.onEvent?(event) }
        }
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
