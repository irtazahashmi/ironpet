import AVFoundation
import Foundation
import IronPetCore

/// The microphone for a live desktop request: 16 kHz mono samples, handed to the main actor as they arrive. Voice processing only when
/// the agent speaks its replies, and no utterance cutting, since the live session measures the silence itself.
@MainActor
final class LiveDesktopMic {
    /// A chunk of 16 kHz samples in -1...1, on the main actor.
    var onSamples: (([Float]) -> Void)?
    /// The microphone stopped and could not restart.
    var onFailure: ((String) -> Void)?

    private let engine: ConversationEngine
    private var observer: NSObjectProtocol?
    private var running = false

    private let voiceProcessing: Bool

    /// `voiceProcessing` cancels the agent's own voice out of the microphone signal, the way voice mode does. It is on while the agent
    /// speaks its replies, so the speakers do not feed back into what it hears.
    init(engine: ConversationEngine? = nil, voiceProcessing: Bool = false) {
        self.voiceProcessing = voiceProcessing
        self.engine = engine ?? AVConversationEngine(voiceProcessing: voiceProcessing)
    }

    /// Reads the input device and prepares an engine on a background queue, so the first real start does not pay for the audio system
    /// waking up. Nothing is started and no tap is installed, so no audio is captured and the microphone indicator stays off. Skipped
    /// without microphone permission, so no prompt appears early. Returns the seconds it took, or nil when skipped.
    nonisolated static func warmUp() async -> TimeInterval? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
        let began = Date()
        await Task.detached(priority: .utility) {
            let engine = AVAudioEngine()
            _ = engine.inputNode.outputFormat(forBus: 0)
            engine.prepare()
        }.value
        return Date().timeIntervalSince(began)
    }

    func start() throws {
        guard !running else { return }
        if voiceProcessing { try engine.enableVoiceProcessing() }
        try install()
        running = true
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine.notificationSource, queue: .main) { [weak self] _ in
            // The observer queue is .main, so this closure already runs on the main actor.
            MainActor.assumeIsolated { self?.restart() }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.removeTap()
        engine.stop()
        if voiceProcessing { engine.disableVoiceProcessing() }
    }

    private func install() throws {
        let converter = AdaptiveConverter()
        try engine.connectOutputPath()
        _ = try engine.installTap { [weak self] buffer in
            let floats = converter.convert(ConversationMic.firstChannel(of: buffer))
            guard !floats.isEmpty else { return }
            // The tap runs on an audio thread; hop to the main actor.
            Task { @MainActor in self?.onSamples?(floats) }
        }
        do { try engine.start() } catch {
            engine.removeTap()
            throw error
        }
    }

    /// A device change (headphones, a Bluetooth headset switching profile) stops the engine. Starts it again on the new device once.
    private func restart() { restartNow() }

    /// Reinstalls the tap and starts the engine again. The watchdog calls it when the tap stopped delivering sound.
    func restartNow() {
        guard running else { return }
        engine.removeTap()
        engine.stop()
        engine.reset()
        do { try install() } catch {
            running = false
            onFailure?("The microphone stopped and could not be restarted. Check the input device and try again.")
        }
    }
}
