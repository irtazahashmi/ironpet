import AVFoundation
import Foundation
import IronPetCore
import IronPetKit

/// The state machine behind voice notes: idle, recording, transcribing. The chat UI, the hotkey and the test
/// endpoints all drive this one object, so they show the same states.
@MainActor
final class VoiceController: ObservableObject {
    enum Phase: String { case idle, recording, transcribing }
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

    private var source: AudioSource?
    /// The recording's pieces, transcribed while the user is still talking.
    private var clip: StreamedClip?
    private var cutting: PieceCutting?
    private var recordingTranscriber: Transcriber?
    private var levelTimer: Timer?
    private var capTask: Task<Void, Never>?
    private var transcription: Task<Void, Never>?
    private var starting = false
    private var stopRequested = false

    /// The voice shortcut to register: nil when voice notes are off or the shortcut is cleared.
    nonisolated static func hotkey(in config: Config) -> String? {
        guard config.voice.enabled, !config.hotkeys.voice.isEmpty else { return nil }
        return config.hotkeys.voice
    }

    /// The voice shortcut went down. A press while recording always stops it, so a recording that outlived a switch
    /// from toggle to hold mode can't get stuck.
    func shortcutPressed(_ kind: Source = .microphone) {
        if phase == .recording || starting { stop() } else { start(kind) }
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
            if case .microphone = kind, !(await Self.microphoneAllowed()) {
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
            case .microphone: source = MicrophoneSource()
            case .file(let url): source = try FileSource(url: url)
            }
            levels.reset()
            let levels = levels
            source.onFailure = { [weak self] message in
                Task { @MainActor in self?.recordingFailed(message) }
            }
            let cutting = PieceCutting()
            source.onSamples = { cutting.feed($0) { [weak self] in DispatchQueue.main.async { self?.addPieces() } } }
            self.cutting = cutting
            try source.start { levels.record($0) }
        } catch {
            cutting = nil
            return onFailure?("Could not start recording: \(error.localizedDescription)", false) ?? ()
        }
        self.source = source
        clip = StreamedClip { [weak self] wav in
            guard let transcriber = await self?.clipTranscriber() else { throw CancellationError() }
            return try await transcriber.transcribe(wav: wav)
        }
        retryAudio = nil
        startedAt = Date()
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
        // The key was let go while the permission prompt was up.
        if stopRequested { cancel() }
    }

    /// Ends the recording and sends it for transcription.
    func stop() {
        if starting { stopRequested = true }
        guard phase == .recording, let source else { return }
        let duration = Date().timeIntervalSince(startedAt ?? Date())
        endRecording()
        let wav = source.finish()
        addPieces()
        if let tail = cutting?.flush() { clip?.add(tail) }
        guard duration >= Self.minDuration else {
            dropClip()
            self.source = nil
            phase = .idle
            return
        }
        transcribe(wav, clip: clip)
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
        case .recording:
            endRecording()
            dropClip()
            source?.cancel()
            source = nil
            phase = .idle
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
    private func recordingFailed(_ message: String) {
        guard phase == .recording else { return }
        endRecording()
        dropClip()
        source?.cancel()
        source = nil
        phase = .idle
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
