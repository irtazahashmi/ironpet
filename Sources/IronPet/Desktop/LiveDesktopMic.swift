import AVFoundation
import Foundation
import IronPetCore
import IronPetMacServer

/// The microphone for a live desktop request: 16 kHz mono samples, handed to the main actor as they arrive. Voice processing only when
/// the agent speaks its replies, and no utterance cutting, since the live session measures the silence itself. Engine setup, restarts
/// and teardown run on a serial queue so a Bluetooth headset switching profiles never freezes the main thread.
@MainActor
final class LiveDesktopMic {
    /// A chunk of 16 kHz samples in -1...1, on the main actor.
    var onSamples: (([Float]) -> Void)?
    /// The microphone stopped and could not restart.
    var onFailure: ((String) -> Void)?

    private let engine: ConversationEngine
    private let engineQueue = DispatchQueue(label: "ironpet.live-desktop-mic.engine", qos: .userInitiated)
    private let runner: DesktopEngineRunner
    private var observer: NSObjectProtocol?
    private var running = false
    private var opening = false
    private var stopRequested = false

    /// `voiceProcessing` cancels the agent's own voice out of the microphone signal, the way voice mode does. It is on while the agent
    /// speaks its replies, so the speakers do not feed back into what it hears.
    init(engine: ConversationEngine? = nil, voiceProcessing: Bool = false, log: @escaping @Sendable (String) -> Void = { MicLog.logOpen($0) }) {
        let resolvedEngine = engine ?? AVConversationEngine(voiceProcessing: voiceProcessing)
        self.engine = resolvedEngine
        let timing = MicOpenTracking(make: { MicOpenTimer(kind: $0, emit: log) })
        self.runner = DesktopEngineRunner(engine: resolvedEngine, voiceProcessing: voiceProcessing, timing: timing)
        self.runner.onSamples = { [weak self] floats in
            Task { @MainActor in self?.onSamples?(floats) }
        }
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
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine.notificationSource, queue: .main) { [weak self] _ in
            // The observer queue is .main, so this closure already runs on the main actor.
            MainActor.assumeIsolated { self?.restart() }
        }
    }

    func stop() {
        guard running || opening else { return }
        running = false
        stopRequested = true
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let runner = runner
        engineQueue.async { runner.stop() }
    }

    /// A device change (headphones, a Bluetooth headset switching profile) stops the engine. Starts it again on the new device once.
    private func restart() { restartNow() }

    /// Reinstalls the tap and starts the engine again. The watchdog calls it when the tap stopped delivering sound.
    func restartNow() {
        guard running else { return }
        let runner = runner
        engineQueue.async { [weak self] in
            do {
                try runner.restart()
            } catch {
                Task { @MainActor [weak self] in
                    guard let self, self.running else { return }
                    self.running = false
                    self.onFailure?("The microphone stopped and could not be restarted. Check the input device and try again.")
                }
            }
        }
    }
}

/// Drives `ConversationEngine` for `LiveDesktopMic` on its serial queue.
private final class DesktopEngineRunner: @unchecked Sendable { // Only used on `LiveDesktopMic.engineQueue`.
    private let engine: ConversationEngine
    private let voiceProcessing: Bool
    private let timing: MicOpenTracking
    private var active = false
    /// Set once in `LiveDesktopMic.init` before any method runs.
    var onSamples: (@Sendable ([Float]) -> Void)?

    init(engine: ConversationEngine, voiceProcessing: Bool, timing: MicOpenTracking) {
        self.engine = engine
        self.voiceProcessing = voiceProcessing
        self.timing = timing
    }

    func start() throws {
        timing.begin("desktop")
        if voiceProcessing { try engine.enableVoiceProcessing() }
        try install()
        timing.startReturned()
        active = true
    }

    func restart() throws {
        guard active else { return }
        timing.begin("restart")
        engine.removeTap()
        engine.stop()
        engine.reset()
        do {
            try install()
            timing.startReturned()
        } catch {
            active = false
            throw error
        }
    }

    func stop() {
        let wasActive = active
        active = false
        timing.sourceStopped()
        guard wasActive else { return }
        engine.removeTap()
        engine.stop()
        if voiceProcessing { engine.disableVoiceProcessing() }
    }

    private func install() throws {
        let converter = AdaptiveConverter()
        let timing = timing
        let emit = onSamples
        try engine.connectOutputPath()
        _ = try engine.installTap { buffer in
            timing.firstBuffer(buffer)
            let floats = converter.convert(ConversationMic.firstChannel(of: buffer))
            guard !floats.isEmpty else { return }
            emit?(floats)
        }
        do { try engine.start() } catch {
            engine.removeTap()
            throw error
        }
    }
}
