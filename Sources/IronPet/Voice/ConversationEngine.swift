import AVFoundation
import IronPetCore
import IronPetMacServer

/// The slice of AVAudioEngine that `ConversationMic` and `LiveDesktopMic` need, so tests can fake an input device that changes
/// its sample rate. Implementations are driven from the owner's serial engine queue, never the main thread.
protocol ConversationEngine: AnyObject, Sendable {
    /// The object that posts `AVAudioEngineConfigurationChange`, or nil when nothing posts it.
    var notificationSource: AVAudioEngine? { get }
    /// Turns voice processing on and attaches the output path it needs. Runs once per `start()`.
    func enableVoiceProcessing() throws
    /// Connects the output path with the formats the hardware reports now. Runs on every start and restart.
    func connectOutputPath() throws
    /// Installs a tap on the input node and returns the format the tap delivers, read fresh from the node.
    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat
    func removeTap()
    /// Drops the formats the graph cached for the previous device.
    func reset()
    func start() throws
    func stop()
    func disableVoiceProcessing()
}

/// Used only from the owner's serial engine queue; `engine` is immutable so `notificationSource` is safe to read anywhere.
final class AVConversationEngine: ConversationEngine, @unchecked Sendable {
    private let engine = AVAudioEngine()
    /// Nothing plays through it. Voice processing needs an output path to start, and this node and mixer are that path.
    private let playerNode = AVAudioPlayerNode()
    private let voiceMixer = AVAudioMixerNode()
    private let voiceProcessing: Bool

    init(voiceProcessing: Bool) {
        self.voiceProcessing = voiceProcessing
    }

    var notificationSource: AVAudioEngine? { engine }

    func enableVoiceProcessing() throws {
        guard voiceProcessing else { return }
        try catchingObjCException {
            let input = engine.inputNode
            try input.setVoiceProcessingEnabled(true)
            // Voice processing ducks other apps' audio by default, which would make music drop whenever the mic opens.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            if playerNode.engine == nil {
                engine.attach(playerNode)
                engine.attach(voiceMixer)
            }
        }
    }

    func connectOutputPath() throws {
        guard voiceProcessing else { return }
        try catchingObjCException {
            // Not through `mainMixerNode`: with voice processing on, the engine then fails to start (-10875). A mixer of
            // its own straight to the output node works.
            engine.connect(playerNode, to: voiceMixer, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            engine.connect(voiceMixer, to: engine.outputNode, format: engine.outputNode.outputFormat(forBus: 0))
        }
    }

    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        try catchingObjCException {
            let input = engine.inputNode
            // With voice processing on, the input side reads 0 Hz once the graph is built; the node's output is what the
            // tap gets: the processed microphone on channel 0, then reference channels (9 in all on a MacBook).
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceError.noInput }
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in handler(buffer) }
            return format
        }
    }

    func removeTap() {
        try? catchingObjCException { engine.inputNode.removeTap(onBus: 0) }
    }

    func reset() {
        try? catchingObjCException { engine.reset() }
    }

    func start() throws {
        try catchingObjCException {
            engine.prepare()
            try engine.start()
        }
    }

    func stop() {
        try? catchingObjCException { engine.stop() }
    }

    func disableVoiceProcessing() {
        guard voiceProcessing else { return }
        try? catchingObjCException { try engine.inputNode.setVoiceProcessingEnabled(false) }
    }
}
