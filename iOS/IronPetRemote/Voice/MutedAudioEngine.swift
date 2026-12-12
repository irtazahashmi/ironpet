import AVFoundation
import IronPetKit
import os

/// The engine "Keep voice ready" runs in the background. It has the microphone as input, muted, and a tap that drops every buffer, so
/// nothing is recorded, stored or sent. It plays nothing. Its only job is to keep the `audio` background mode, and with it the app and
/// the loaded speech model, alive. `stop(endSession: true)` also ends the audio session, which puts out the system's microphone indicator.
final class MutedAudioEngine: WarmAudioEngine, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-ready")
    private let lock = NSLock()
    private var engine: AVAudioEngine?

    func start() async throws {
        guard lock.withLock({ engine == nil }) else { return }
        try await SystemMicSession.activateForWarmEngine()
        try lock.withLock {
            guard engine == nil else { return }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            // Voice processing is what offers a mute switch for the input. Without it the tap below still drops every buffer.
            if (try? input.setVoiceProcessingEnabled(true)) != nil { input.isVoiceProcessingInputMuted = true }
            let format = input.outputFormat(forBus: 0)
            try EngineMicSource.requireUsable(format)
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { _, _ in }
            engine.prepare()
            try engine.start()
            self.engine = engine
            Self.logger.info("muted engine started")
        }
    }

    func stop(endSession: Bool) async {
        lock.withLock {
            if let engine {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                self.engine = nil
            }
        }
        if endSession { await SystemMicSession.deactivate() }
        Self.logger.info("muted engine stopped, session ended: \(endSession, privacy: .public)")
    }
}
