import Foundation
#if canImport(Darwin)
import Observation
#endif

/// The REST and WebSocket operations the watch voice client needs from the Mac.
/// Wrapped as a protocol so unit tests can drive `WatchVoiceSession` without a network.
public protocol WatchVoiceChatClient: Sendable {
    func chat() async throws -> RemoteChatSnapshot
    func threads() async throws -> [RemoteChatThread]
    func openThread(id: String) async throws
    func newChat() async throws
    @discardableResult
    func send(text: String, threadID: String?) async throws -> RemoteSendResult
    func openVoiceChannel() -> any VoiceChannel
}

#if canImport(Darwin)
/// Adapts `IronPetClient` to `WatchVoiceChatClient` without colliding with `IronPetClient`'s default-argument overloads.
public struct IronPetWatchChatClient: WatchVoiceChatClient, Sendable {
    public let client: IronPetClient

    public init(client: IronPetClient) {
        self.client = client
    }

    public func chat() async throws -> RemoteChatSnapshot {
        try await client.chat(limit: nil, before: nil, agentId: nil)
    }

    public func threads() async throws -> [RemoteChatThread] {
        try await client.chatThreads(agentId: nil)
    }

    public func openThread(id: String) async throws {
        try await client.openThread(id: id, agentId: nil)
    }

    public func newChat() async throws {
        try await client.newChat(agentId: nil)
    }

    @discardableResult
    public func send(text: String, threadID: String?) async throws -> RemoteSendResult {
        if let threadID, !threadID.isEmpty {
            return try await client.sendMessage(threadID: threadID, text: text, spoken: true)
        }
        return try await client.sendMessage(text: text, spoken: true)
    }

    public func openVoiceChannel() -> any VoiceChannel {
        client.openVoiceChannel()
    }
}
#endif

/// Plays ordered WAV reply chunks on the watch. Replaced by a recording fake in unit tests.
@MainActor
public protocol WatchAudioPlayback: AnyObject {
    /// Enqueues one WAV chunk to play sequentially after any earlier chunks.
    func enqueue(wav: Data)
    /// Stops playback immediately and drops any queued chunks.
    func stop()
}

/// The state of a watch voice session.
public enum WatchVoiceState: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case speaking
    case error(String)
}

#if canImport(Darwin)
/// Small, watch-friendly voice client that speaks the existing `/v1/voice` protocol and manages
/// the active chat thread without depending on UIKit or iPhone audio sessions.
@MainActor
@Observable
public final class WatchVoiceSession {
    public private(set) var state: WatchVoiceState = .idle
    public private(set) var isMuted: Bool = false
    public private(set) var replyText: String = ""
    public private(set) var transcriptText: String = ""
    public private(set) var activeThreadID: String?

    @ObservationIgnored private let client: any WatchVoiceChatClient
    @ObservationIgnored private let audio: any WatchAudioPlayback
    @ObservationIgnored private let makeStreamID: @Sendable () -> String

    @ObservationIgnored private var channel: (any VoiceChannel)?
    @ObservationIgnored private var incomingTask: Task<Void, Never>?
    @ObservationIgnored private var streamID: String?
    @ObservationIgnored private var nextAudioSeq: UInt32 = 0

    // Tracks ordered TTS playback for the active reply.
    @ObservationIgnored private var currentReplyID: String?
    @ObservationIgnored private var announcedReplyID: String?
    @ObservationIgnored private var nextChunkIndex: Int = 0
    @ObservationIgnored private var bufferedChunks: [Int: Data] = [:]

    public init(
        client: any WatchVoiceChatClient,
        audio: any WatchAudioPlayback,
        makeStreamID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.client = client
        self.audio = audio
        self.makeStreamID = makeStreamID
    }

    #if canImport(Darwin)
    public convenience init(client: IronPetClient, audio: any WatchAudioPlayback) {
        self.init(client: IronPetWatchChatClient(client: client), audio: audio)
    }
    #endif

    // MARK: - Thread lifecycle (S6)

    /// Opens the latest Mac chat thread when the watch app starts so the watch continues the existing conversation.
    public func prepareSession() async {
        do {
            let current = try await client.chat()
            let allThreads = try await client.threads()
            let candidates = allThreads.filter(\.isMacOwn)
            let latest = (candidates.isEmpty ? allThreads : candidates).max { $0.updated < $1.updated }

            var snapshot = current
            if let latest {
                if current.threadID != latest.id {
                    try await client.openThread(id: latest.id)
                    snapshot = try await client.chat()
                }
                activeThreadID = latest.id
            } else {
                activeThreadID = current.threadID
            }

            if let lastReply = Self.latestAssistantText(in: snapshot) {
                replyText = lastReply
            }
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Starts a fresh chat thread on the Mac so Mac, iPhone, and Watch share the new thread.
    public func startNewChat() async {
        audio.stop()
        if let channel {
            if state == .listening, let id = streamID {
                try? await channel.send(text: VoiceClientMessage.cancel(id: id).json)
            } else if state == .speaking || state == .thinking {
                try? await channel.send(text: VoiceClientMessage.ttsStop.json)
            }
        }
        streamID = nil
        resetTTSBuffer()

        do {
            try await client.newChat()
            let snapshot = try await client.chat()
            activeThreadID = snapshot.threadID
            replyText = ""
            transcriptText = ""
            state = .idle
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Sends text into the active thread (or the Mac's open chat when no thread id is assigned yet).
    @discardableResult
    public func sendTranscript(_ text: String) async throws -> RemoteSendResult? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        transcriptText = trimmed
        let result = try await client.send(text: trimmed, threadID: activeThreadID)
        if let threadID = result.threadID, !threadID.isEmpty {
            activeThreadID = threadID
        }
        return result
    }

    // MARK: - Voice turn (S5)

    /// Opens the voice socket if needed, enables TTS, and starts a `send`-mode voice stream.
    public func startListening() async {
        audio.stop()
        resetTTSBuffer()

        let activeChannel = ensureChannel()
        let id = makeStreamID()
        streamID = id
        nextAudioSeq = 0
        transcriptText = ""
        state = .listening

        do {
            try await activeChannel.send(text: VoiceClientMessage.ttsEnable(true).json)
            try await activeChannel.send(text: VoiceClientMessage.start(id: id, mode: .send).json)
        } catch {
            streamID = nil
            state = .error(error.localizedDescription)
        }
    }

    /// Wraps raw 16 kHz mono PCM16 audio in a `VoiceWire` audio frame and sends it over the socket.
    /// Drops frames silently while muted (S7) or when not listening.
    public func sendAudioFrame(_ pcm: Data) async {
        guard state == .listening, !isMuted, !pcm.isEmpty, let channel else { return }
        let frame = VoiceWire.audioFrame(seq: nextAudioSeq, pcm: pcm)
        nextAudioSeq += 1
        do {
            try await channel.send(binary: frame)
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    /// Finishes the current voice stream and waits for the transcript and spoken reply.
    public func stopListening() async {
        guard state == .listening, let id = streamID, let channel else { return }
        state = .thinking
        do {
            try await channel.send(text: VoiceClientMessage.end(id: id).json)
        } catch {
            streamID = nil
            state = .error(error.localizedDescription)
        }
    }

    // MARK: - Mute & End controls (S7)

    /// Toggles microphone mute. While muted, `sendAudioFrame(_:)` sends nothing over the socket.
    public func toggleMute() {
        isMuted.toggle()
    }

    /// Ends the current voice session: stops playback, cancels recording or stops TTS, disables TTS, and closes the socket.
    public func endSession() async {
        audio.stop()

        let previousState = state
        let activeStreamID = streamID
        let activeChannel = channel

        streamID = nil
        isMuted = false
        resetTTSBuffer()
        state = .idle

        if let activeChannel {
            if previousState == .listening, let activeStreamID {
                try? await activeChannel.send(text: VoiceClientMessage.cancel(id: activeStreamID).json)
            } else if previousState == .speaking || previousState == .thinking {
                try? await activeChannel.send(text: VoiceClientMessage.ttsStop.json)
            }
            try? await activeChannel.send(text: VoiceClientMessage.ttsEnable(false).json)
            closeChannel()
        }
    }

    // MARK: - Incoming socket handling

    private func ensureChannel() -> any VoiceChannel {
        if let channel { return channel }
        let opened = client.openVoiceChannel()
        channel = opened
        let stream = opened.incoming()
        incomingTask = Task { [weak self] in
            do {
                for try await inbound in stream {
                    await self?.handle(inbound)
                }
            } catch {
                self?.channelFailed(opened, message: error.localizedDescription)
            }
            self?.channelClosed(opened)
        }
        return opened
    }

    private func closeChannel() {
        incomingTask?.cancel()
        incomingTask = nil
        channel?.close()
        channel = nil
    }

    private func channelFailed(_ closed: any VoiceChannel, message: String) {
        guard channel === closed else { return }
        if state != .idle {
            state = .error(message)
        }
    }

    private func channelClosed(_ closed: any VoiceChannel) {
        guard channel === closed else { return }
        channel = nil
        incomingTask = nil
    }

    /// Processes one message from the Mac's `/v1/voice` socket.
    func handle(_ inbound: VoiceInbound) async {
        switch inbound {
        case .text(let text):
            guard let message = VoiceServerMessage.parse(text) else { return }
            switch message {
            case .transcript(let id, let transcript):
                if streamID == nil || streamID == id {
                    streamID = nil
                }
                transcriptText = transcript
                if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state = .idle
                } else if state == .listening {
                    state = .thinking
                }

            case .error(let id, let message):
                if id == nil || id == streamID {
                    streamID = nil
                }
                audio.stop()
                resetTTSBuffer()
                state = .error(message)

            case .ttsChunk(let reply, _, _):
                if currentReplyID != reply {
                    currentReplyID = reply
                    nextChunkIndex = 0
                    bufferedChunks = [:]
                }
                announcedReplyID = reply
                state = .speaking

            case .ttsEnd(let reply):
                if currentReplyID == nil || currentReplyID == reply {
                    flushRemainingBufferedChunks()
                    resetTTSBuffer()
                }
                await refreshReplyText()
                if state == .speaking || state == .thinking {
                    state = .idle
                }
            }

        case .binary(let data):
            guard let parsed = VoiceWire.parseTTSFrame(data), announcedReplyID != nil else { return }
            let index = Int(parsed.index)
            if index < nextChunkIndex { return }
            bufferedChunks[index] = parsed.wav
            flushReadyChunks()
            if state != .speaking {
                state = .speaking
            }
        }
    }

    private func flushReadyChunks() {
        while let wav = bufferedChunks.removeValue(forKey: nextChunkIndex) {
            audio.enqueue(wav: wav)
            nextChunkIndex += 1
        }
    }

    private func flushRemainingBufferedChunks() {
        for index in bufferedChunks.keys.sorted() {
            if let wav = bufferedChunks.removeValue(forKey: index) {
                audio.enqueue(wav: wav)
            }
        }
    }

    private func resetTTSBuffer() {
        currentReplyID = nil
        announcedReplyID = nil
        nextChunkIndex = 0
        bufferedChunks = [:]
    }

    private func refreshReplyText() async {
        guard let snapshot = try? await client.chat() else { return }
        if let threadID = snapshot.threadID, !threadID.isEmpty {
            activeThreadID = threadID
        }
        if let text = Self.latestAssistantText(in: snapshot) {
            replyText = text
        }
    }

    private static func latestAssistantText(in snapshot: RemoteChatSnapshot) -> String? {
        snapshot.items.reversed().first(where: { $0.kind == "assistant" && !($0.text ?? "").isEmpty })?.text
    }

    /// Awaits the current incoming socket reader task. Used by unit tests for deterministic synchronization.
    func waitForIncomingToFinish() async {
        await incomingTask?.value
    }
}
#endif
