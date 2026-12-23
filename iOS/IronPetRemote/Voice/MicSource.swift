import AVFoundation
import Foundation
import os

/// A source of microphone audio as 16 kHz mono 16-bit little-endian PCM, in chunks of any size.
protocol MicSource: AnyObject {
    /// Starts capturing. The stream ends after `stop()`, or when a file source runs out of audio.
    func start() async throws -> AsyncStream<Data>
    func stop()
    /// Called once, from any thread, when capture dies on its own after `start()` (a route change, a phone call, a media services reset).
    /// The source has already torn itself down. The string says what happened and is shown to the user.
    var onFailure: (@Sendable (String) -> Void)? { get set }
    /// Called once, from any thread, when a call, Siri or another app takes the microphone while recording. The source has torn itself
    /// down and the audio it captured so far is intact, so the caller sends it. A source that never reports this uses `onFailure`.
    var onInterrupted: (@Sendable (String) -> Void)? { get set }
}

extension MicSource {
    var onInterrupted: (@Sendable (String) -> Void)? {
        get { nil }
        set {}
    }
}

enum MicError: LocalizedError {
    case denied
    /// A call or another app holds the microphone.
    case busy
    /// The system interrupted the audio session or restarted the audio system.
    case interrupted
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .denied: return "IronPet Remote has no access to the microphone. Allow it in Settings."
        case .busy: return "Another app or a call is using the microphone. Try again when it is done."
        case .interrupted: return "The microphone was interrupted by the system, for example by a call or Siri. Try again."
        case .unavailable(let reason): return "The microphone is not available: \(reason)"
        }
    }
}

/// Converts audio buffers of any format to the format the Mac expects.
final class PCMConverter {
    static let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(16_000), channels: 1, interleaved: true)!

    private var converter: AVAudioConverter?

    /// The 16 kHz mono 16-bit samples of `buffer`, or nil when the buffer cannot be converted.
    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.target)
        }
        guard let converter else { return nil }
        let ratio = Self.target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard failure == nil, output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return nil }
        return Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }
}

/// The phone's microphone through `AVAudioEngine`. With `voiceProcessing` the system removes the phone's own speaker from what the
/// microphone hears (echo cancellation and noise suppression), so voice mode can listen while a reply plays.
///
/// After an interruption, a configuration change or a media services reset the source tears the engine down and builds the session
/// and the engine again, once per failure burst. The stream it returned stays open across that.
final class EngineMicSource: MicSource, @unchecked Sendable {
    /// Maps an error of session activation or engine start to what the user needs to know. The raw code goes to the log only.
    /// `insufficientPriority` is what a call returns while it holds the microphone, `cannotInterruptOthers` what another app does.
    static func micError(forActivation error: NSError) -> MicError {
        switch error.code {
        case AVAudioSession.ErrorCode.insufficientPriority.rawValue,
             AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue,
             AVAudioSession.ErrorCode.isBusy.rawValue:
            return .busy
        case Self.hardwareUnspecified,
             AVAudioSession.ErrorCode.mediaServicesFailed.rawValue,
             AVAudioSession.ErrorCode.resourceNotAvailable.rawValue:
            return .interrupted
        default:
            return .unavailable("the audio system did not start")
        }
    }

    /// 'what' (kAudioHardwareUnspecifiedError): the answer of the audio system after a media services reset or an interruption.
    static let hardwareUnspecified = 2_003_329_396

    /// iOS refuses to activate a session that interrupts other audio from the background (`cannotInterruptOthers`, OSStatus 560557684,
    /// "!int"), which is how an Action button intent starts. `mixWithOthers` makes the session mixable, so activation succeeds.
    static let sessionOptions: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]

    /// A background launch can hand out an input with a 0 Hz format while the session is not ready. Installing a tap on it traps, and
    /// starting the engine on it fails.
    static func requireUsable(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MicError.unavailable("the microphone reports no input format") }
    }

    /// A rebuild that fails this often inside `rebuildWindow` ends the recording instead of looping.
    static let maxRebuilds = 3
    static let rebuildWindow: Duration = .seconds(10)

    private enum State { case idle, running, interrupted, rebuilding }

    private let voiceProcessing: Bool
    private let session: MicAudioSession
    private let makeEngine: () -> MicEngine
    private let requestPermission: () async -> Bool
    private let center: NotificationCenter
    /// True while a call owns the audio session. Shared by default, injected by a test.
    private let callHold: CallHold
    /// How long a rebuild waits after a configuration change, so a burst of them causes one rebuild.
    private let rebuildDelay: Duration
    /// How long a running engine may deliver no buffer before the source rebuilds it. A render failure of the voice processing
    /// unit posts no notification, but the tap stops delivering.
    private let silenceTimeout: Duration
    private let lock = NSLock()
    private var state = State.idle
    private var engine: MicEngine?
    private var continuation: AsyncStream<Data>.Continuation?
    private var observers: [NSObjectProtocol] = []
    private var rebuildTask: Task<Void, Never>?
    private var rebuilds: [ContinuousClock.Instant] = []
    private var lastBuffer = ContinuousClock.now
    private var watchdog: Task<Void, Never>?
    /// True when an interruption began since `start()`. Only then may a failure say that a call or Siri took the microphone.
    private var interruptedSinceStart = false
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?

    init(
        voiceProcessing: Bool = false,
        session: MicAudioSession = SystemMicSession(),
        makeEngine: @escaping () -> MicEngine = { SystemMicEngine() },
        requestPermission: @escaping () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
        center: NotificationCenter = .default,
        callHold: CallHold = SystemMicSession.callHold,
        rebuildDelay: Duration = .milliseconds(300),
        silenceTimeout: Duration = .seconds(2)
    ) {
        self.voiceProcessing = voiceProcessing
        self.session = session
        self.makeEngine = makeEngine
        self.requestPermission = requestPermission
        self.center = center
        self.callHold = callHold
        self.rebuildDelay = rebuildDelay
        self.silenceTimeout = silenceTimeout
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func start() async throws -> AsyncStream<Data> {
        guard await requestPermission() else { throw MicError.denied }
        locked { interruptedSinceStart = false }
        do {
            try await session.activate(voiceProcessing: voiceProcessing)
            MicLog.activation(nil, voiceProcessing: voiceProcessing)
        } catch {
            let nsError = error as NSError
            MicLog.activation(nsError, voiceProcessing: voiceProcessing)
            throw plain(Self.micError(forActivation: nsError))
        }
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        locked { self.continuation = continuation }
        continuation.onTermination = { [weak self] _ in self?.teardown() }
        do {
            try startEngine()
        } catch {
            locked { self.continuation = nil }
            releaseSession()
            throw plain(Self.micError(forStart: error))
        }
        locked { state = .running }
        observeFailures()
        startWatchdog()
        return stream
    }

    /// The message names a call or Siri only when iOS interrupted the session since `start()`. A failure with no interruption behind it
    /// (a media services reset, a hardware error, a rebuild that kept failing) says that the audio system failed.
    private func plain(_ error: MicError) -> MicError {
        guard case .interrupted = error, !locked({ interruptedSinceStart }) else { return error }
        return .unavailable("the audio system stopped")
    }

    /// The error of an engine start as the user reads it. A 0 Hz input means the session was not active or had no input route.
    private static func micError(forStart error: Error) -> MicError {
        if let mic = error as? MicError { return mic }
        return micError(forActivation: error as NSError)
    }

    /// Builds an engine, checks that its input has a format and starts it. Nothing starts on a 0 Hz input.
    private func startEngine() throws {
        let engine = makeEngine()
        let format: AVAudioFormat
        do { format = try engine.prepareInput(voiceProcessing: voiceProcessing) } catch {
            MicLog.engineStartFailed(error as NSError)
            throw error
        }
        do { try Self.requireUsable(format) } catch {
            MicLog.engine.error("engine not started, input format \(format.sampleRate) Hz \(format.channelCount) ch")
            throw error
        }
        let converter = PCMConverter()
        let continuation = locked { () -> AsyncStream<Data>.Continuation? in
            lastBuffer = ContinuousClock.now
            return self.continuation
        }
        do {
            try engine.start { [weak self] buffer in
                self?.locked { self?.lastBuffer = ContinuousClock.now }
                if let pcm = converter.convert(buffer) { continuation?.yield(pcm) }
            }
        } catch {
            MicLog.engineStartFailed(error as NSError)
            throw error
        }
        locked { self.engine = engine }
    }

    /// Checks four times per timeout that a running engine still delivers buffers. An engine that went quiet goes through the same
    /// rebuild as any other failure, so it counts against `maxRebuilds`.
    private func startWatchdog() {
        let interval = silenceTimeout / 4
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.checkSilence()
            }
        }
        locked { watchdog = task }
    }

    private func checkSilence() {
        let quiet = locked { () -> Duration? in
            guard state == .running else { return nil }
            let silent = ContinuousClock.now - lastBuffer
            return silent > silenceTimeout ? silent : nil
        }
        guard let quiet else { return }
        MicLog.engine.error("no audio for \(quiet.formatted(), privacy: .public), rebuilding the engine")
        scheduleRebuild(after: .zero)
    }

    private func stopEngine() {
        let engine = locked { () -> MicEngine? in
            defer { self.engine = nil }
            return self.engine
        }
        engine?.stop()
    }

    /// The engine stops itself on a route or format change, and the session ends under a call or Siri. Each of these ends in a rebuild,
    /// or in a notice when the rebuild fails, so the recording never stalls with the button still on Stop.
    private func observeFailures() {
        let observe = { [weak self] (name: Notification.Name, handler: @escaping (EngineMicSource, Notification) -> Void) in
            self?.center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                handler(self, note)
            }
        }
        let added = [
            observe(.AVAudioEngineConfigurationChange) { source, note in
                let current = source.locked { source.engine?.configurationChangeSource }
                // Each engine posts for itself, so a note of an engine that was replaced is stale.
                if let sender = note.object as AnyObject?, let current, sender !== current { return }
                MicLog.engine.info("configuration change")
                source.scheduleRebuild(after: source.rebuildDelay)
            },
            observe(AVAudioSession.interruptionNotification) { source, note in
                MicLog.interruption(note)
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                switch raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                case .began: source.interruptionBegan()
                case .ended:
                    let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:))
                    source.interruptionEnded(shouldResume: options?.contains(.shouldResume) ?? false)
                default: break
                }
            },
            observe(AVAudioSession.mediaServicesWereResetNotification) { source, _ in
                MicLog.session.error("media services were reset")
                source.scheduleRebuild(after: source.rebuildDelay)
            },
            observe(AVAudioSession.routeChangeNotification) { source, note in
                MicLog.routeChange(note)
                // The input went away (headset unplugged). A rebuild continues on the new input, or ends with a notice when none is left.
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                if raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable {
                    source.scheduleRebuild(after: source.rebuildDelay)
                }
            },
        ].compactMap { $0 }
        locked { observers = added }
    }

    /// A call or Siri took the session. The engine stops and the stream stays open until the interruption ends.
    private func interruptionBegan() {
        locked { interruptedSinceStart = true }
        let wasActive = locked { () -> Bool in
            guard state == .running || state == .rebuilding else { return false }
            state = .interrupted
            rebuildTask?.cancel()
            rebuildTask = nil
            return true
        }
        guard wasActive else { return }
        stopEngine()
    }

    /// Without `.shouldResume` the system does not hand the microphone back, so the recording ends with a notice instead of waiting.
    private func interruptionEnded(shouldResume: Bool) {
        let waiting = locked { state == .interrupted }
        guard waiting else { return }
        // A call keeps the session for the whole of voice mode, so Siri or another app that took the microphone hands it back to the call.
        guard shouldResume || callHold.isHeld else { return die(MicError.interrupted) }
        scheduleRebuild(after: .zero, resumingInterruption: true)
    }

    /// Rebuilds the session and the engine once. A rebuild already under way, or an interruption that has not ended, absorbs the call.
    /// A configuration change or a reset during an interruption is dropped, because the session cannot activate while a call holds it
    /// and the end of the interruption rebuilds anyway.
    private func scheduleRebuild(after delay: Duration, resumingInterruption: Bool = false) {
        let go = locked { () -> Bool in
            guard state == .running || (resumingInterruption && state == .interrupted) else { return false }
            state = .rebuilding
            return true
        }
        guard go else { return }
        stopEngine()
        let task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.rebuild()
        }
        locked { rebuildTask = task }
    }

    private func rebuild() async {
        let allowed = locked { () -> Bool in
            let now = ContinuousClock.now
            rebuilds.removeAll { now - $0 > Self.rebuildWindow }
            rebuilds.append(now)
            return rebuilds.count <= Self.maxRebuilds
        }
        guard allowed else {
            MicLog.engine.error("too many rebuilds, giving up")
            return die(MicError.unavailable("it kept stopping"))
        }
        do {
            try await session.activate(voiceProcessing: voiceProcessing)
            MicLog.activation(nil, voiceProcessing: voiceProcessing)
        } catch {
            MicLog.activation(error as NSError, voiceProcessing: voiceProcessing)
            return die(Self.micError(forActivation: error as NSError))
        }
        // An interruption that began during the activation cancelled this task, and its end may have started a newer rebuild.
        guard !Task.isCancelled, locked({ state == .rebuilding }) else { return }
        do {
            try startEngine()
        } catch {
            return die(Self.micError(forStart: error))
        }
        let stillWanted = locked { () -> Bool in
            guard state == .rebuilding else { return false }
            state = .running
            return true
        }
        if stillWanted {
            MicLog.engine.info("engine rebuilt")
        } else {
            stopEngine()
        }
    }

    /// The rebuild failed. The stream ends with what was captured and the user sees why.
    private func die(_ error: MicError) {
        let wasLive = locked { state != .idle }
        guard wasLive else { return }
        let finish = locked { continuation }
        teardown()
        finish?.finish()
        onFailure?(plain(error).errorDescription ?? "The microphone stopped.")
    }

    func stop() {
        let finish = locked { continuation }
        teardown()
        finish?.finish()
    }

    private func teardown() {
        let (task, old) = locked { () -> (Task<Void, Never>?, [NSObjectProtocol]) in
            watchdog?.cancel()
            defer {
                state = .idle
                watchdog = nil
                rebuildTask = nil
                observers = []
                continuation = nil
            }
            return (rebuildTask, observers)
        }
        task?.cancel()
        old.forEach(center.removeObserver)
        stopEngine()
        releaseSession()
    }

    /// Deactivates the session after the engine stopped, so the next start does not find the microphone busy.
    private func releaseSession() {
        session.release()
    }
}

/// An audio file in place of the microphone, for tests and previews. The stream ends when the file does.
final class FileMicSource: MicSource {
    private let url: URL
    private var task: Task<Void, Never>?
    var onFailure: (@Sendable (String) -> Void)?

    init(url: URL) { self.url = url }

    func start() async throws -> AsyncStream<Data> {
        let file = try AVAudioFile(forReading: url)
        let converter = PCMConverter()
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        task = Task.detached {
            let chunk: AVAudioFrameCount = 4096
            while !Task.isCancelled, file.framePosition < file.length {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
                do { try file.read(into: buffer, frameCount: chunk) } catch { break }
                if buffer.frameLength == 0 { break }
                if let pcm = converter.convert(buffer) { continuation.yield(pcm) }
            }
            continuation.finish()
        }
        return stream
    }

    func stop() { task?.cancel() }
}
