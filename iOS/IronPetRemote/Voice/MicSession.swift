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
    /// Asks for the session to end after a stop, without waiting. The request is ordered against activations: one that comes after
    /// this call cancels it, so a late release never ends the session of the start that follows a stop.
    func release()
}

extension MicAudioSession {
    func deactivate() async {}
    func release() { Task { await deactivate() } }
}

/// What the system session does, so a test can record the order of activations and deactivations.
protocol SessionDriver: Sendable {
    func activate(voiceProcessing: Bool) throws
    func deactivate()
    /// Sets the category for a session a call owns. The system activated it already, so this never calls `setActive`.
    func configureForCall(voiceProcessing: Bool) throws
}

extension SessionDriver {
    func configureForCall(voiceProcessing: Bool) throws {}
}

struct AVSessionDriver: SessionDriver {
    func activate(voiceProcessing: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: voiceProcessing ? .voiceChat : .default, options: EngineMicSource.sessionOptions)
        try session.setActive(true)
    }

    func deactivate() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }

    func configureForCall(voiceProcessing: Bool) throws { try Self.configureCallSession(voiceProcessing: voiceProcessing) }

    /// The category of a call's session: no `mixWithOthers`, because the call owns the session. Setting it again resets the mode, so
    /// it is set only when it differs.
    static func configureCallSession(voiceProcessing: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = voiceProcessing ? .voiceChat : .default
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        let matches = session.category == .playAndRecord && session.mode == mode && session.categoryOptions.isSuperset(of: options)
            && !session.categoryOptions.contains(.mixWithOthers)
        guard !matches else { return }
        try session.setCategory(.playAndRecord, mode: mode, options: options)
    }
}

/// True while a call owns the audio session. `setActive(false)` during a call breaks the call's audio, and `setActive(true)` is the
/// system's job, so every path that activates or deactivates the session checks this first.
final class CallHold: @unchecked Sendable { // Safe: every access to `held` takes `lock`.
    private let lock = NSLock()
    private var held = false

    var isHeld: Bool { lock.withLock { held } }
    func set(_ value: Bool) { lock.withLock { held = value } }
}

/// Counts activations, so a deactivation requested before one can tell it is stale.
final class ActivationEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    /// Called for every activation, before it is queued.
    func bump() { lock.withLock { value += 1 } }
    var current: Int { lock.withLock { value } }
}

/// The shared `AVAudioSession`. `setActive` blocks until the system answers, which on the main thread is an "AVAudioSession Hang Risk"
/// fault and a frozen screen, so it runs on its own serial queue.
final class SystemMicSession: MicAudioSession {
    /// Every activation, for the microphone and for reply clips, goes through this queue and never through the main thread.
    private static let queue = DispatchQueue(label: "dev.ironpet.remote.audio-session", qos: .userInitiated)
    /// Shared by every activation path, because the audio session is global.
    static let epoch = ActivationEpoch()
    /// Shared like the epoch, because the call and the audio session are global.
    static let callHold = CallHold()

    private let driver: SessionDriver
    private let queue: DispatchQueue
    private let epoch: ActivationEpoch
    private let callHold: CallHold

    init(driver: SessionDriver = AVSessionDriver(), queue: DispatchQueue = SystemMicSession.queue, epoch: ActivationEpoch = SystemMicSession.epoch,
         callHold: CallHold = SystemMicSession.callHold) {
        self.driver = driver
        self.queue = queue
        self.epoch = epoch
        self.callHold = callHold
    }

    /// Activates the session for a reply clip. The microphone may have set the voice chat mode, which cancels echo, so the category is
    /// only set when it is not `playAndRecord` yet: setting it again would reset the mode.
    static func activateForPlayback() async throws {
        epoch.bump()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    if session.category != .playAndRecord {
                        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
                    }
                    // The call's session is active already, and activating it again is the system's job.
                    if !callHold.isHeld { try session.setActive(true) }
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

    /// Activates the session for the muted engine of "Keep voice ready", on the session queue like every other activation. Throws while a
    /// call holds the session, so the engine does not start: its category would reset the call's mode, and a muted engine under a call
    /// that ended keeps the microphone in use. `VoiceKeepAlive` stops when this throws.
    static func activateForWarmEngine(callHold: CallHold = SystemMicSession.callHold) async throws {
        guard !callHold.isHeld else {
            MicLog.session.info("the muted engine did not start: a call holds the audio session")
            throw MicError.unavailable("a call holds the audio session")
        }
        epoch.bump()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                // The call may have started while this waited for the queue.
                if callHold.isHeld { return done.resume(throwing: MicError.unavailable("a call holds the audio session")) }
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

    /// Ends the session, so the system's microphone indicator goes out and other audio resumes. Does nothing when an activation
    /// was requested after this call, because that start owns the session now.
    static func deactivate() async {
        let requested = epoch.current
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                if epoch.current == requested, !callHold.isHeld { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
                done.resume()
            }
        }
    }

    func deactivate() async {
        let requested = epoch.current
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [driver, epoch, callHold] in
                if epoch.current == requested, !callHold.isHeld { driver.deactivate() }
                done.resume()
            }
        }
    }

    func release() {
        let requested = epoch.current
        queue.async { [driver, epoch, callHold] in
            if epoch.current == requested, !callHold.isHeld { driver.deactivate() }
        }
    }

    func activate(voiceProcessing: Bool) async throws {
        epoch.bump()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { [driver, callHold] in
                do {
                    if callHold.isHeld {
                        try driver.configureForCall(voiceProcessing: voiceProcessing)
                    } else {
                        try driver.activate(voiceProcessing: voiceProcessing)
                    }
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
