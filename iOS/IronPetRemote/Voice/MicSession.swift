import AVFoundation
import Foundation
import os

/// The log lines of the microphone path. `log stream --predicate 'subsystem == "ironpet"'` shows them, and the raw CoreAudio codes
/// stay here and out of the notices the user reads.
enum MicLog {
    static let subsystem = "ironpet"
    static let session = Logger(subsystem: subsystem, category: "session")
    static let engine = Logger(subsystem: subsystem, category: "engine")

    static func interruption(_ note: Notification) {
        let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
        let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt).flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
        session.info("interruption \(type == .began ? "began" : "ended", privacy: .public) reason \(reason.map { String($0.rawValue) } ?? "none", privacy: .public)")
    }

    static func routeChange(_ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let input = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "none"
        session.info("route change reason \(raw.map { String($0) } ?? "unknown", privacy: .public) input \(input, privacy: .public)")
    }

    static func activation(_ error: NSError?, voiceProcessing: Bool) {
        if let error {
            session.error("activation failed \(error.domain, privacy: .public) \(error.code) voiceProcessing \(voiceProcessing)")
        } else {
            session.info("activation succeeded voiceProcessing \(voiceProcessing)")
        }
    }

    static func engineStartFailed(_ error: NSError) {
        engine.error("engine start failed \(error.domain, privacy: .public) \(error.code)")
    }
}

/// Configures and activates the shared audio session for recording.
protocol MicAudioSession: AnyObject {
    /// Sets the recording category and activates the session. Called once per start and once per rebuild, never on the main thread.
    func activate(voiceProcessing: Bool) async throws
    /// Ends the session so the microphone indicator goes out and the next start finds it free. The system refuses while audio still
    /// runs, which is fine: the reply that plays keeps its own session.
    func deactivate() async
}

extension MicAudioSession {
    func deactivate() async {}
}

/// The shared `AVAudioSession`. `setActive` blocks until the system answers, which on the main thread is an "AVAudioSession Hang Risk"
/// fault and a frozen screen, so it runs on its own serial queue.
final class SystemMicSession: MicAudioSession {
    /// Every activation, for the microphone and for reply clips, goes through this queue and never through the main thread.
    private static let queue = DispatchQueue(label: "dev.ironpet.remote.audio-session", qos: .userInitiated)

    /// Activates the session for a reply clip. The microphone may have set the voice chat mode, which cancels echo, so the category is
    /// only set when it is not `playAndRecord` yet: setting it again would reset the mode.
    static func activateForPlayback() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    if session.category != .playAndRecord {
                        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
                    }
                    try session.setActive(true)
                    MicLog.session.info("activation succeeded for playback")
                    done.resume()
                } catch {
                    let nsError = error as NSError
                    MicLog.session.error("activation for playback failed \(nsError.domain, privacy: .public) \(nsError.code)")
                    done.resume(throwing: error)
                }
            }
        }
    }

    /// Activates the session for the muted engine of "Keep voice ready", on the session queue like every other activation.
    static func activateForWarmEngine() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playAndRecord, mode: .default, options: EngineMicSource.sessionOptions)
                    try session.setActive(true)
                    done.resume()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
    }

    /// Ends the session, so the system's microphone indicator goes out and other audio resumes.
    static func deactivate() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                done.resume()
            }
        }
    }

    func deactivate() async { await Self.deactivate() }

    func activate(voiceProcessing: Bool) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            Self.queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playAndRecord, mode: voiceProcessing ? .voiceChat : .default, options: EngineMicSource.sessionOptions)
                    try session.setActive(true)
                    done.resume()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
    }
}

/// The capture side of `AVAudioEngine`: input format, tap and start.
protocol MicEngine: AnyObject {
    /// The object that posts `AVAudioEngineConfigurationChange` for this engine, or nil when the engine posts none.
    var configurationChangeSource: AnyObject? { get }
    /// Turns voice processing on when asked and returns the input format that results.
    func prepareInput(voiceProcessing: Bool) throws -> AVAudioFormat
    /// Installs the tap and starts the engine. A failed start leaves no tap behind.
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws
    func stop()
}

final class SystemMicEngine: MicEngine {
    private let engine = AVAudioEngine()
    var configurationChangeSource: AnyObject? { engine }

    func prepareInput(voiceProcessing: Bool) throws -> AVAudioFormat {
        let input = engine.inputNode
        if voiceProcessing {
            do { try input.setVoiceProcessingEnabled(true) } catch {
                // Without it the pet's own voice reaches the microphone: the louder barge-in level is the only guard left.
                MicLog.engine.error("voice processing is not available: \(error.localizedDescription, privacy: .public)")
            }
        }
        return input.outputFormat(forBus: 0)
    }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let input = engine.inputNode
        // Voice processing changes the input format. A tap with a format that differs from the node's raises an Objective-C
        // exception, which Swift cannot catch. So the tap takes the node's own format (nil), and the converter reads each buffer's.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in onBuffer(buffer) }
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
