import AVFoundation
import Foundation
import IronPetCore
import IronPetKit
import IronPetMacServer

/// The state machine behind voice notes: idle, opening the microphone, recording, transcribing. The chat UI, the hotkey and the test
/// endpoints all drive this one object, so they show the same states.
@MainActor
final class VoiceController: ObservableObject {
    /// `opening` lasts from the press until the source delivers its first samples. Opening a Bluetooth headset's
    /// microphone can take seconds, so it runs off the main thread and the recording only starts counting once sound arrives.
    enum Phase: String { case idle, opening, recording, transcribing }
    enum Source {
        case microphone
        case file(URL)
    }

    /// A voice note is cut off here instead of being split into several uploads (OpenAI accepts 25 MB).
    static let maxDuration: TimeInterval = 300
    /// Shorter recordings are treated as an accidental tap and dropped.
    static let minDuration: TimeInterval = 0.3

    @Published private(set) var phase: Phase = .idle
    let levels = LevelBuffer()
    private(set) var startedAt: Date?
    /// The last recording, kept while its transcription has failed so Retry can re-send it.
    private(set) var retryAudio: Data?

    /// `--render-previews` only: shows the recording state with a made-up waveform, without touching the microphone.
    func loadPreview() {
        for index in 0..<120 {
            levels.record(index % 40 > 24 ? Float(0.25 + 0.5 * abs(sin(Double(index)))) : 0.04)
            levels.tick()
        }
        startedAt = Date().addingTimeInterval(-3)
        phase = .recording
    }

    /// `--render-previews` only: shows the state before the microphone delivers sound.
    func loadOpeningPreview() {
        startedAt = nil
        phase = .opening
    }

    var onTranscript: ((String) -> Void)?
    /// A message for the chat, and whether Retry makes sense for it.
    var onFailure: ((String, Bool) -> Void)?
    /// The voice server's key. `AppDelegate` sets the Mac one.
    var voiceKey = VoiceKey.unsupported
    lazy var makeTranscriber: () -> Transcriber = { [weak self] in
        let voice = ConfigStore.shared.config.voice
        return Transcriber.configured(voice, apiKey: self?.voiceKey.load(), usageFeature: .voiceTranscription,
                                      prompt: VoiceVocabulary.shared.prompt())
    }
    /// Spells known terms correctly in a transcript. Tests replace it.
    var correct: (String) async -> String = { await VoiceVocabulary.shared.correct($0) }
    var isEnabled: () -> Bool = { ConfigStore.shared.config.voice.enabled }
    /// Makes the microphone source. Tests replace it with one whose `start` blocks.
    var makeMicrophone: () -> AudioSource = { MicrophoneSource() }
    /// What the microphone open log calls this controller's recordings: "voice note" or "dictation".
    var logKind = "voice note"
    /// Whether the app may use the microphone, asking the first time. Tests replace it.
    var microphoneAllowed: () async -> Bool = { await VoiceController.microphoneAllowed() }
    /// Called on the main actor right before a microphone source is opened, so the wake phrase can let go of its microphone first.
    var willOpenMicrophone: () -> Void = {}
    /// Called on the main actor once a recording that opened the microphone has ended in any way: stopped, cancelled, failed,
    /// too short or never opened.
    var didReleaseMicrophone: () -> Void = {}

    private var source: AudioSource?
    /// The recording's pieces, transcribed while the user is still talking.
    private var clip: StreamedClip?
    private var cutting: PieceCutting?
    private var recordingTranscriber: Transcriber?
    private var levelTimer: Timer?
    private var capTask: Task<Void, Never>?
    private var transcription: Task<Void, Never>?
    /// True only while the microphone permission is being checked. `phase == .opening` covers the rest of the start.
    private var starting = false
    private var stopRequested = false
    /// Bumped by every start and every end, so a late callback from an earlier attempt knows it is stale.
    private var generation = 0
    /// How many attempts ran `willOpenMicrophone` and have not yet run `didReleaseMicrophone`. An attempt that was cancelled
    /// while its microphone was still opening stays counted until that microphone is closed, and a new one can start meanwhile.
    private var heldMicrophones = 0
    /// Whether a microphone this controller opened is open or still being closed. The wake phrase keeps its own closed meanwhile.
    var isUsingMicrophone: Bool { heldMicrophones > 0 }
    /// Where each attempt's `start` and its late `cancel` run, in that order.
    private var openQueue: DispatchQueue?
    private var isMicrophoneAttempt = false

    /// The voice shortcut to register: nil when voice notes are off or the shortcut is cleared.
    nonisolated static func hotkey(in config: Config) -> String? {
        guard config.voice.enabled, !config.hotkeys.voice.isEmpty else { return nil }
        return config.hotkeys.voice
    }

    /// The voice shortcut went down. A press while recording always stops it, so a recording that outlived a switch
    /// from toggle to hold mode can't get stuck.
    func shortcutPressed(_ kind: Source = .microphone) {
        if phase == .recording || phase == .opening || starting { stop() } else { start(kind) }
    }

    /// The voice shortcut came up. Only hold-to-talk acts on it. After Esc cancelled the recording this finds the
    /// controller idle and does nothing.
    func shortcutReleased(holdToTalk: Bool) {
        if holdToTalk { stop() }
    }

    var isBusy: Bool { phase != .idle || starting }

    /// Starts a recording. A first microphone use asks macOS for permission here and nowhere earlier.
    func start(_ kind: Source = .microphone) {
        guard isEnabled(), !isBusy else { return }
        starting = true
        stopRequested = false
        Task {
            if case .microphone = kind, !(await microphoneAllowed()) {
                starting = false
                return onFailure?("ironpet can't use the microphone. Allow it under System Settings → Privacy & Security → Microphone, then try again.", false) ?? ()
            }
            // Voice notes may have been switched off while the permission prompt was up.
            guard isEnabled() else { starting = false; return }
            begin(kind)
        }
    }

    private func begin(_ kind: Source) {
        defer { starting = false }
        let source: AudioSource
        do {
            switch kind {
            case .microphone: source = makeMicrophone()
            case .file(let url): source = try FileSource(url: url)
            }
        } catch {
            return onFailure?("Could not start recording: \(error.localizedDescription)", false) ?? ()
        }
        generation += 1
        let attempt = generation
        (source as? MicrophoneTimed)?.logKind = logKind
        // A borrowed microphone is the wake phrase's own, which stays open, so there is nothing to hand over.
        if case .microphone = kind, !(source is BorrowedMicSource) { isMicrophoneAttempt = true } else { isMicrophoneAttempt = false }
        levels.reset()
        let levels = levels
        source.onFailure = { [weak self] message in
            Task { @MainActor in self?.recordingFailed(message, attempt: attempt) }
        }
        let cutting = PieceCutting()
        let first = FirstDelivery()
        source.onSamples = { [weak self] samples in
            if first.claim() {
                let at = Date()
                DispatchQueue.main.async { self?.firstSamples(at: at, attempt: attempt) }
            }
            cutting.feed(samples) { DispatchQueue.main.async { self?.addPieces() } }
        }
        self.cutting = cutting
        self.source = source
        clip = StreamedClip { [weak self] wav in
            guard let transcriber = await self?.clipTranscriber() else { throw CancellationError() }
            return try await transcriber.transcribe(wav: wav)
        }
        retryAudio = nil
        startedAt = nil
        phase = .opening
        if isMicrophoneAttempt {
            heldMicrophones += 1
            willOpenMicrophone()
        }
        let queue = DispatchQueue(label: "ironpet.voice-open", qos: .userInitiated)
        openQueue = queue
        queue.async { [weak self] in
            let failure: String?
            do {
                try source.start { levels.record($0) }
                failure = nil
            } catch {
                failure = "Could not start recording: \(error.localizedDescription)"
            }
            DispatchQueue.main.async { self?.openFinished(failure, attempt: attempt) }
        }
        // The key was let go while the permission prompt was up.
        if stopRequested { cancel() }
    }

    /// The source's `start` returned. A stale attempt was already ended by `cancel()`, which queued the source's cancel behind its start.
    private func openFinished(_ failure: String?, attempt: Int) {
        guard attempt == generation, phase == .opening || phase == .recording, let failure else { return }
        endAttempt(cancelSource: true)
        onFailure?(failure, false)
    }

    /// The first samples arrived: the recording has really begun.
    private func firstSamples(at date: Date, attempt: Int) {
        guard attempt == generation, phase == .opening else { return }
        startedAt = date
        phase = .recording
        let timer = Timer(timeInterval: LevelBuffer.tickInterval, repeats: true) { [weak self] _ in
            self?.levels.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
        capTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maxDuration))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    /// Ends the attempt in progress without a transcription: the source is cancelled off the main thread, since a source
    /// that is still inside `start` holds a lock that `cancel` waits for.
    private func endAttempt(cancelSource: Bool) {
        generation += 1
        endRecording()
        dropClip()
        let source = source, queue = openQueue
        self.source = nil
        openQueue = nil
        startedAt = nil
        phase = .idle
        let holdsMicrophone = isMicrophoneAttempt
        if cancelSource, let source, let queue {
            queue.async { [weak self] in
                source.cancel()
                if holdsMicrophone { DispatchQueue.main.async { self?.releaseMicrophone() } }
            }
        } else if holdsMicrophone {
            releaseMicrophone()
        }
    }

    private func releaseIfMicrophone() {
        if isMicrophoneAttempt { releaseMicrophone() }
    }

    private func releaseMicrophone() {
        guard heldMicrophones > 0 else { return }
        heldMicrophones -= 1
        didReleaseMicrophone()
    }

    /// Ends the recording and sends it for transcription.
    func stop() {
        if starting { stopRequested = true }
        if phase == .opening { return endAttempt(cancelSource: true) }
        guard phase == .recording, let source else { return }
        let duration = Date().timeIntervalSince(startedAt ?? Date())
        endRecording()
        generation += 1
        openQueue = nil
        let wav = source.finish()
        addPieces()
        if let tail = cutting?.flush() { clip?.add(tail) }
        guard duration >= Self.minDuration else {
            dropClip()
            self.source = nil
            phase = .idle
            return releaseIfMicrophone()
        }
        transcribe(wav, clip: clip)
        releaseIfMicrophone()
    }

    /// Hands the clip the pieces the cutter has finished since the last call, so their requests start while the user talks.
    private func addPieces() {
        guard let clip, let cutting else { return }
        let pieces = cutting.pieces
        guard pieces.count > clip.pieceCount else { return }
        for piece in pieces[clip.pieceCount...] { clip.add(piece) }
    }

    /// One transcriber for the whole recording, made when the first piece or the end of the recording needs it.
    private func clipTranscriber() -> Transcriber {
        if let recordingTranscriber { return recordingTranscriber }
        let made = makeTranscriber()
        recordingTranscriber = made
        return made
    }

    private func dropClip() {
        recordingTranscriber = nil
        clip?.cancel()
        clip = nil
        cutting = nil
    }

    /// Discards the recording, or abandons a transcription in flight. Nothing is sent.
    func cancel() {
        stopRequested = starting
        switch phase {
        case .opening:
            endAttempt(cancelSource: true)
        case .recording:
            // Off the main thread like an opening one: a restart in progress holds the source's lock.
            endAttempt(cancelSource: true)
        case .transcribing:
            transcription?.cancel()
            transcription = nil
            dropClip()
            retryAudio = nil
            phase = .idle
        case .idle:
            break
        }
    }

    /// The source lost its input mid-recording and could not recover. Ends the recording and says so.
    private func recordingFailed(_ message: String, attempt: Int) {
        guard attempt == generation, phase == .opening || phase == .recording else { return }
        endAttempt(cancelSource: true)
        onFailure?(message, false)
    }

    /// Drops the kept recording, for callers that never offer Retry.
    func discardRetryAudio() { retryAudio = nil }

    /// Sends the kept recording again.
    func retry() {
        guard phase == .idle, let audio = retryAudio else { return }
        transcribe(audio)
    }

    private func endRecording() {
        levelTimer?.invalidate()
        levelTimer = nil
        capTask?.cancel()
        capTask = nil
    }

    private func transcribe(_ wav: Data, clip: StreamedClip? = nil) {
        source = nil
        retryAudio = wav
        phase = .transcribing
        let transcriber = clip == nil ? makeTranscriber() : clipTranscriber()
        transcription = Task { [weak self] in
            do {
                let raw: String
                if let clip { raw = try await clip.text() } else { raw = try await transcriber.transcribe(wav: wav) }
                let text = raw.isEmpty ? raw : await self?.correct(raw) ?? raw
                self?.finished(text)
            } catch is CancellationError {
                // cancel() already reset the state.
            } catch {
                self?.failed(error)
            }
        }
    }

    private func finished(_ text: String) {
        guard phase == .transcribing else { return }
        dropClip()
        phase = .idle
        retryAudio = nil
        if text.isEmpty {
            onFailure?("No speech was recognised in the recording.", false)
        } else {
            onTranscript?(text)
        }
    }

    private func failed(_ error: Error) {
        guard phase == .transcribing else { return }
        dropClip()
        phase = .idle
        onFailure?(error.localizedDescription, true)
    }

    static func microphoneAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}

/// Lets the first caller through, from any thread.
private final class FirstDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { claimed = true }
        return !claimed
    }
}

/// Cuts a recording into pieces on its own queue, as the microphone delivers samples.
final class PieceCutting: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ironpet.voice-pieces")
    private var cutter = PieceCutter()
    private var finished: [Data] = []

    /// The pieces cut so far, in order.
    var pieces: [Data] { queue.sync { finished } }

    /// Adds samples. `onPiece` runs on the queue when one was cut.
    func feed(_ samples: [Int16], onPiece: @escaping @Sendable () -> Void) {
        queue.async {
            if let piece = self.cutter.feed(samples) {
                self.finished.append(piece)
                onPiece()
            }
        }
    }

    /// The audio after the last piece, once every sample fed before this call has been cut.
    func flush() -> Data? { queue.sync { cutter.flush() } }
}
