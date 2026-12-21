import Foundation

/// The voice socket of a phone that runs on its own. It speaks the same protocol as the Mac (`VoiceClientMessage` in, `VoiceServerMessage`
/// and WAV frames out), so the phone's voice code runs unchanged, but the speech models run on the phone. Audio frames are collected,
/// transcribed when the stream ends, and in `send` mode handed to the agent. The agent's reply is spoken when voice mode asked for it.
// @unchecked Sendable: `streams`, `currentID`, `ttsOn` and `speaking` are only touched while `lock` is held.
public final class LocalVoiceChannel: VoiceChannel, @unchecked Sendable {
    /// Runs the agent on what the user said and returns its reply.
    public typealias Respond = @Sendable (String) async throws -> String
    /// The text of the chat message with this id, for the speaker button of a message.
    public typealias MessageText = @Sendable (String) async -> String?

    private struct Stream {
        var mode: VoiceMode
        var pcm = Data()
    }

    private let transcriber: any SpeechTranscribing
    private let synthesizer: (any SpeechSynthesizing)?
    private let spokenReplies: @Sendable () -> Bool
    private let removeFillerWords: @Sendable () -> Bool
    private let vocabulary: SpokenVocabulary
    private let respond: Respond
    private let messageText: MessageText
    private let lock = NSLock()
    private var streams: [String: Stream] = [:]
    private var currentID: String?
    private var ttsOn = false
    private var tasks: [String: Task<Void, Never>] = [:]
    private var speaking: Task<Void, Never>?
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation

    public init(transcriber: any SpeechTranscribing, synthesizer: (any SpeechSynthesizing)?,
                spokenReplies: @escaping @Sendable () -> Bool = { true },
                removeFillerWords: @escaping @Sendable () -> Bool = { true },
                vocabulary: SpokenVocabulary = .none,
                respond: @escaping Respond,
                messageText: @escaping MessageText = { _ in nil }) {
        self.transcriber = transcriber
        self.synthesizer = synthesizer
        self.spokenReplies = spokenReplies
        self.removeFillerWords = removeFillerWords
        self.vocabulary = vocabulary
        self.respond = respond
        self.messageText = messageText
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    public func send(text: String) async throws {
        switch VoiceClientMessage.parse(text) {
        case .ttsEnable(let on): lock.withLock { ttsOn = on }
        case .start(let id, let mode): lock.withLock { streams[id] = Stream(mode: mode); currentID = id }
        case .cancel(let id): lock.withLock { streams[id] = nil; tasks[id]?.cancel(); tasks[id] = nil }
        case .end(let id): finish(id)
        case .ttsStop: lock.withLock { speaking?.cancel(); speaking = nil }
        case .ttsSpeak(let item): speak(item: item)
        case nil: break
        }
    }

    public func send(binary: Data) async throws {
        guard let frame = VoiceWire.parseAudioFrame(binary) else { return }
        lock.withLock { if let id = currentID { streams[id]?.pcm.append(frame.pcm) } }
    }

    public func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }

    public func close() {
        lock.withLock { tasks.values.forEach { $0.cancel() }; speaking?.cancel(); tasks = [:] }
        continuation.finish()
    }

    private func finish(_ id: String) {
        guard let recording = lock.withLock({ () -> Stream? in tasks[id]?.cancel(); return streams.removeValue(forKey: id) }) else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.transcribeAndReply(id: id, recording: recording)
            self.lock.withLock { self.tasks[id] = nil }
        }
        lock.withLock { tasks[id] = task }
    }

    private func transcribeAndReply(id: String, recording: Stream) async {
        let text: String
        do {
            let spoken = try await transcriber.transcribe(samples: PCMSamples.floats(fromPCM16: recording.pcm), prompt: vocabulary.prompt())
            let samples = PCMSamples.int16(fromPCM16: recording.pcm)
            let heard = SpeechCleanup.clean(spoken, samples: samples, removeFillers: false)
            let segments = SpeechCleanup.clean(heard, samples: [], removeFillers: removeFillerWords())
            let cleaned = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            // Filler removal that takes everything ("uh", "hmm") must not turn something the user said into an empty message.
            // Segments the silence check dropped stay dropped.
            let joined = cleaned.isEmpty ? heard.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
            // The same correction the Mac gives a dictation: known terms spelled as the list has them.
            text = await vocabulary.correct(joined)
        } catch {
            if !(error is CancellationError) { continuation.yield(.text(VoiceServerMessage.error(id: id, message: Self.message(for: error)).json)) }
            return
        }
        guard !Task.isCancelled else { return }
        continuation.yield(.text(VoiceServerMessage.transcript(id: id, text: text).json))
        guard recording.mode == .send, !text.isEmpty else { return }
        let voiceMode = lock.withLock { ttsOn }
        let replyID = "local-" + id
        do {
            let reply = try await respond(text)
            guard !Task.isCancelled else { return }
            if voiceMode {
                // An empty reply has nothing to read, but voice mode still needs the end message to listen again.
                if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: replyID).json)) }
                else { await speakReply(reply, id: replyID, enabled: spokenReplies()) }
            }
        } catch is CancellationError {
        } catch {
            continuation.yield(.text(VoiceServerMessage.error(id: id, message: Self.message(for: error)).json))
            // Voice mode listens again after a reply, so a failed turn ends the reply with no audio.
            if voiceMode { continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: replyID).json)) }
        }
    }

    /// Reads one chat message aloud, as the speaker button asks.
    private func speak(item: String) {
        let task = Task { [weak self] in
            guard let self else { return }
            guard let text = await self.messageText(item), !text.isEmpty else {
                self.continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: item).json))
                return
            }
            await self.speakReply(text, id: item, enabled: true)
        }
        lock.withLock { speaking?.cancel(); speaking = task }
    }

    private func speakReply(_ text: String, id: String, enabled: Bool) async {
        defer { continuation.yield(.text(VoiceServerMessage.ttsEnd(reply: id).json)) }
        guard enabled, let synthesizer else { return }
        do {
            let wav = try await synthesizer.synthesize(text)
            guard !Task.isCancelled, wav.count > 44 else { return }
            continuation.yield(.text(VoiceServerMessage.ttsChunk(reply: id, index: 0, last: true).json))
            continuation.yield(.binary(VoiceWire.ttsFrame(index: 0, wav: wav)))
        } catch is CancellationError {
        } catch {
            continuation.yield(.text(VoiceServerMessage.error(id: nil, message: Self.message(for: error)).json))
        }
    }

    private static func message(for error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
}
