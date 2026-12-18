import AVFoundation
import Combine
import Foundation
import IronPetCore
import IronPetKit

/// Reads replies aloud: synthesizes the first chunk, plays it while the next one is synthesized, and so on, so
/// speech starts after one sentence instead of after the whole reply.
@MainActor
final class SpeechPlayer: ObservableObject {
    enum Phase: String { case idle, preparing, playing }

    /// Fires before the phase or the item being read change. It follows `objectWillChange`, so `SpeechOutput` clients need no Combine.
    let changes = ChangeSignal()
    private var changeForwarding: AnyCancellable?

    @Published private(set) var phase: Phase = .idle
    /// The chat item being read, so its speaker button shows Stop.
    @Published private(set) var speakingID: UUID?
    /// A failed request, shown in the chat. Not called for a stop.
    var onFailure: ((String) -> Void)?

    var isEnabled: () -> Bool = { ConfigStore.shared.config.speech.canSpeak }
    /// The voice server's key. `AppDelegate` sets the Mac one.
    var voiceKey = VoiceKey.unsupported
    lazy var synthesize: (String) async throws -> Data = { [weak self] in try await SpeechPlayer.synthesizer(voiceKey: self?.voiceKey ?? .unsupported).speak($0) }
    private let player: ClipPlaying
    private var reading: Task<Void, Never>?
    private var previewing: Task<Void, Error>?
    private var reader: SpeechChunkReader?
    private var saying: Task<Void, Error>?
    /// Pieces of a turn's reply waiting to play, each already being synthesized.
    private var queued: [(id: UUID, text: String, audio: Task<Data, Error>)] = []
    private var draining: Task<Void, Never>?
    private(set) var stopCount = 0
    /// The lines this player wrote into the echo guard and has not ended.
    private var echoLines: [UUID] = []
    /// Silence before the first clip after the output went quiet, so a Bluetooth headset or a sleeping output device is awake by the
    /// time speech starts. The value is a guess until measured on a Mac with a Bluetooth headset.
    static let leadIn: Duration = .milliseconds(250)
    /// How long the output must be quiet before the next clip needs the lead-in again.
    static let quietAfter: Duration = .seconds(2)
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// True while a queued piece must wait for its turn to play: the user speaks, the desktop agent talks, or its question waits. The
    /// piece stays queued, and nothing is dropped. Checked before each clip. The desktop agent sets it.
    var holds: () -> Bool = { false }
    /// How often a held piece checks `holds` again.
    var holdPoll: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    static let holdInterval: Duration = .milliseconds(50)
    private var lastClipEnded: ContinuousClock.Instant?

    init(player: ClipPlaying? = nil) {
        self.player = player ?? ClipPlayer()
        changeForwarding = objectWillChange.sink { [weak self] _ in self?.changes.send() }
    }

    /// The synthesizer for the saved settings: the voice server's URL and key with the speech model and voice.
    static func synthesizer(voiceKey: VoiceKey, model: String? = nil, voice: String? = nil) -> Synthesizer {
        Synthesizer.saved(voiceKey: voiceKey, model: model, voice: voice)
    }

    var isSpeaking: Bool { speakingID != nil }

    /// Reads a reply's prose. Does nothing when the reply has no prose. Callers that read on their own check
    /// `isEnabled`; a press on the speaker button reads without the check.
    func speak(_ markdown: String, id: UUID) {
        stop()
        let chunks = SpeechProducer(synthesize: synthesize).chunks(of: markdown)
        guard !chunks.isEmpty else { return }
        speakingID = id
        phase = .preparing
        echoLines.append(DesktopEchoGuard.shared.began(markdown))
        reading = Task { [weak self] in
            do {
                try await self?.read(chunks)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self?.onFailure?(error.localizedDescription) }
            }
            // A stopped read must not clear the state of the reply that replaced it.
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    /// Adds a piece of prose to what is being read. Its synthesis starts at once, so it is ready when the piece before it ends,
    /// and the pieces play one at a time in the order they were added. Does not replace what is being read.
    func enqueue(_ text: String, id: UUID) {
        let synthesize = synthesize
        // The echo guard hears of the line when its clip starts, not now: a line that waits would count as speaking, and the user's next
        // sentence as talking over it.
        queued.append((id, text, Task { try await synthesize(text) }))
        if speakingID == nil {
            speakingID = id
            phase = .preparing
        }
        guard draining == nil else { return }
        draining = Task { [weak self] in await self?.drain() }
    }

    /// Plays one clip, after the lead-in when nothing played during the last `quietAfter`. A stop during the lead-in throws
    /// `CancellationError` before the clip starts.
    private func playClip(_ audio: Data) async throws {
        let now = ContinuousClock.now
        if lastClipEnded.map({ now - $0 > Self.quietAfter }) ?? true {
            try await sleep(Self.leadIn)
            try Task.checkCancellation()
        }
        defer { lastClipEnded = .now }
        try await player.play(audio)
    }

    private func drain() async {
        var played = false
        var firstTextFailure: OnDeviceSpeechError?
        while !queued.isEmpty {
            let piece = queued.removeFirst()
            speakingID = piece.id
            do {
                let audio = try await piece.audio.value
                try Task.checkCancellation()
                while holds() {
                    try await holdPoll(Self.holdInterval)
                    try Task.checkCancellation()
                }
                echoLines.append(DesktopEchoGuard.shared.began(piece.text))
                phase = .playing
                try await playClip(audio)
                played = true
            } catch let error as OnDeviceSpeechError where error.isTextFailure {
                // The model could not read this piece. The pieces behind it may still be readable.
                NSLog("ironpet: speech skipped a piece of %d characters: %@", piece.text.count, error.localizedDescription)
                firstTextFailure = firstTextFailure ?? error
            } catch is CancellationError {
                // A stop ends the loop. A piece whose synthesis was cut short is skipped.
                if Task.isCancelled { return }
            } catch {
                // The server failed, so the pieces behind it would fail the same way.
                guard !Task.isCancelled else { return }
                for rest in queued { rest.audio.cancel() }
                queued = []
                onFailure?(error.localizedDescription)
            }
        }
        // A stop clears `draining` itself, and must not be undone by a drain that ended before it noticed.
        guard !Task.isCancelled else { return }
        draining = nil
        finish()
        if !played, let firstTextFailure { onFailure?(firstTextFailure.localizedDescription) }
    }

    /// Reads `markdown` and returns once it has been spoken, for spoken job updates. Throws what the
    /// server answered, or `CancellationError` when `stop()` cut it short.
    func say(_ markdown: String) async throws {
        stop()
        let chunks = SpeechText.chunks(of: markdown)
        guard !chunks.isEmpty else { return }
        phase = .preparing
        echoLines.append(DesktopEchoGuard.shared.began(markdown))
        let task = Task<Void, Error> { [weak self] in try await self?.read(chunks) }
        saying = task
        defer {
            if saying == task {
                saying = nil
                finish()
            }
        }
        try await task.value
    }

    /// Speaks one short line regardless of the switch, for Settings' Preview. Throws what the server answered, or
    /// `CancellationError` when `stop()` or a reply cut it short.
    func preview(_ text: String, using synthesizer: Synthesizer) async throws {
        stop()
        phase = .preparing
        echoLines.append(DesktopEchoGuard.shared.began(text))
        let task = Task { [weak self] in
            let audio = try await synthesizer.speak(text)
            try Task.checkCancellation()
            self?.phase = .playing
            try await self?.playClip(audio)
        }
        previewing = task
        defer {
            // A reply that started meanwhile owns the phase now.
            if speakingID == nil { phase = .idle; endEchoLines() }
        }
        try await task.value
    }

    /// Shows a reply as being read, for preview renders. Nothing plays.
    func loadPreview(speaking id: UUID) {
        speakingID = id
        phase = .playing
    }

    /// Whether a reply is being played now, so the user's voice can pause it.
    var isPlayingAudio: Bool { phase == .playing }

    /// Pauses the clip that plays, with a 40 ms fade. The reply stays queued where it is.
    func pause() { player.pause() }

    func resume() { player.resume() }

    func stop() {
        stopCount += 1
        draining?.cancel()
        draining = nil
        for piece in queued { piece.audio.cancel() }
        queued = []
        previewing?.cancel()
        previewing = nil
        reading?.cancel()
        reading = nil
        reader?.cancel()
        reader = nil
        saying?.cancel()
        saying = nil
        player.stop()
        finish()
    }

    private func read(_ chunks: [String]) async throws {
        let reader = SpeechProducer(synthesize: synthesize).reader(for: chunks)
        self.reader = reader
        var played = false
        var firstTextFailure: OnDeviceSpeechError?
        while true {
            try Task.checkCancellation()
            let audio: Data?
            do {
                audio = try await reader.next()
            } catch let error as OnDeviceSpeechError where error.isTextFailure {
                NSLog("ironpet: speech skipped a chunk: %@", error.localizedDescription)
                firstTextFailure = firstTextFailure ?? error
                continue
            }
            guard let audio else {
                if !played, let firstTextFailure { throw firstTextFailure }
                return
            }
            try Task.checkCancellation()
            phase = .playing
            try await playClip(audio)
            played = true
        }
    }

    private func finish() {
        reader?.cancel()
        reader = nil
        speakingID = nil
        phase = .idle
        endEchoLines()
    }

    private func endEchoLines() {
        DesktopEchoGuard.shared.ended(echoLines)
        echoLines = []
    }
}

private extension OnDeviceSpeechError {
    var isTextFailure: Bool {
        if case .textFailed = self { return true }
        return false
    }
}

/// `AVAudioPlayer` behind `ClipPlaying`. The player is kept until it ends, since it stops when released.
@MainActor
final class ClipPlayer: NSObject, ClipPlaying, AVAudioPlayerDelegate {
    private var current: AVAudioPlayer?
    private var held = false
    private var continuation: CheckedContinuation<Void, Error>?

    func play(_ audio: Data) async throws {
        stop()
        let player: AVAudioPlayer
        do {
            player = try AVAudioPlayer(data: audio)
        } catch {
            throw SpeechError.noAudio
        }
        player.delegate = self
        current = player
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            if held { player.volume = 0; return }
            if !player.play() { end(player, throwing: SpeechError.noAudio) }
        }
    }

    /// The user speaks: fade out over 40 ms, then hold. A clip that starts while held does not play until `resume()`.
    func pause() {
        held = true
        guard let current else { return }
        current.setVolume(0, fadeDuration: 0.04)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self, weak current] in
            guard let self, self.held, let current, current === self.current else { return }
            current.pause()
        }
    }

    func resume() {
        guard held else { return }
        held = false
        guard let current else { return }
        current.volume = 1
        current.play()
    }

    func stop() {
        held = false
        guard let current else { return }
        current.stop()
        end(current, throwing: CancellationError())
    }

    private func end(_ player: AVAudioPlayer, throwing error: Error?) {
        guard player === current else { return }
        current = nil
        let continuation = continuation
        self.continuation = nil
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.end(player, throwing: nil) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.end(player, throwing: SpeechError.noAudio) }
    }
}
