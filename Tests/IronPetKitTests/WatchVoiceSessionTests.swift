import XCTest
@testable import IronPetKit

final class WatchVoiceSessionTests: XCTestCase {

    // MARK: - S5: Speak, stream PCM, play ordered TTS chunks, show reply text

    @MainActor
    func testS5SpeakStopStreamsProtocolPlaysOrderedTTSAndShowsReplyText() async {
        let socket = FakeWatchVoiceChannel()
        let client = FakeWatchChatClient(
            channel: socket,
            chatSnapshot: RemoteChatSnapshot(
                threadID: "th-1",
                items: [
                    RemoteChatItem(id: "m-1", kind: "user", text: "What time is it?"),
                    RemoteChatItem(id: "m-2", kind: "assistant", text: "It is 3:15 PM."),
                ]
            )
        )
        let audio = FakeWatchAudioPlayback()
        let session = WatchVoiceSession(client: client, audio: audio, makeStreamID: { "stream-1" })

        await session.startListening()
        XCTAssertEqual(session.state, .listening)

        let pcm0 = Data(repeating: 0x11, count: VoiceWire.frameBytes)
        let pcm1 = Data(repeating: 0x22, count: VoiceWire.frameBytes)
        await session.sendAudioFrame(pcm0)
        await session.sendAudioFrame(pcm1)

        await session.stopListening()
        XCTAssertEqual(session.state, .thinking)

        // Verify exact outgoing wire sequence: tts.enable true -> voice.start (send) -> PCM frames -> voice.end
        XCTAssertEqual(socket.sentEvents.count, 5)
        XCTAssertEqual(socket.sentEvents[0], .text(VoiceClientMessage.ttsEnable(true).json))
        XCTAssertEqual(socket.sentEvents[1], .text(VoiceClientMessage.start(id: "stream-1", mode: .send).json))
        XCTAssertEqual(socket.sentEvents[2], .binary(VoiceWire.audioFrame(seq: 0, pcm: pcm0)))
        XCTAssertEqual(socket.sentEvents[3], .binary(VoiceWire.audioFrame(seq: 1, pcm: pcm1)))
        XCTAssertEqual(socket.sentEvents[4], .text(VoiceClientMessage.end(id: "stream-1").json))

        // Mac returns transcript, then TTS chunks (intentionally out of order to verify ordering), then tts.end.
        let wav0 = Data("WAV-CHUNK-0".utf8)
        let wav1 = Data("WAV-CHUNK-1".utf8)
        let wav2 = Data("WAV-CHUNK-2".utf8)

        socket.emit(.text(VoiceServerMessage.transcript(id: "stream-1", text: "What time is it?").json))
        socket.emit(.text(VoiceServerMessage.ttsChunk(reply: "reply-1", index: 1, last: false).json))
        socket.emit(.binary(VoiceWire.ttsFrame(index: 1, wav: wav1)))
        socket.emit(.text(VoiceServerMessage.ttsChunk(reply: "reply-1", index: 0, last: false).json))
        socket.emit(.binary(VoiceWire.ttsFrame(index: 0, wav: wav0)))
        socket.emit(.text(VoiceServerMessage.ttsChunk(reply: "reply-1", index: 2, last: true).json))
        socket.emit(.binary(VoiceWire.ttsFrame(index: 2, wav: wav2)))
        socket.emit(.text(VoiceServerMessage.ttsEnd(reply: "reply-1").json))
        socket.finishIncoming()

        await session.waitForIncomingToFinish()

        XCTAssertEqual(session.transcriptText, "What time is it?")
        XCTAssertEqual(audio.enqueuedWAVs, [wav0, wav1, wav2])
        XCTAssertEqual(session.replyText, "It is 3:15 PM.")
        XCTAssertEqual(session.state, .idle)
    }

    // MARK: - S6: Continue latest thread on open, New chat creates shared thread

    @MainActor
    func testS6PrepareSessionContinuesLatestThreadAndSendsOnIt() async throws {
        let older = RemoteChatThread(id: "th-old", title: "Old chat", updated: Date(timeIntervalSince1970: 1_700_000_100))
        let latest = RemoteChatThread(id: "th-latest", title: "Latest chat", updated: Date(timeIntervalSince1970: 1_700_000_900))
        let client = FakeWatchChatClient(
            channel: FakeWatchVoiceChannel(),
            chatSnapshot: RemoteChatSnapshot(
                threadID: "th-old",
                items: [RemoteChatItem(id: "a-1", kind: "assistant", text: "Old reply")]
            ),
            threadsList: [older, latest],
            snapshotByThread: [
                "th-latest": RemoteChatSnapshot(
                    threadID: "th-latest",
                    items: [RemoteChatItem(id: "a-2", kind: "assistant", text: "Welcome back to latest")]
                )
            ]
        )
        let session = WatchVoiceSession(client: client, audio: FakeWatchAudioPlayback())

        await session.prepareSession()

        XCTAssertEqual(client.openedThreadIDs, ["th-latest"])
        XCTAssertEqual(session.activeThreadID, "th-latest")
        XCTAssertEqual(session.replyText, "Welcome back to latest")

        let sendResult = try await session.sendTranscript("Continue this thread")
        XCTAssertEqual(sendResult?.threadID, "th-latest")
        XCTAssertEqual(client.sentMessages.count, 1)
        XCTAssertEqual(client.sentMessages[0].text, "Continue this thread")
        XCTAssertEqual(client.sentMessages[0].threadID, "th-latest")
    }

    @MainActor
    func testS6NewChatStartsSharedThreadOnMacAndSendsIntoIt() async throws {
        let existing = RemoteChatThread(id: "th-1", title: "Earlier", updated: Date(timeIntervalSince1970: 1_700_000_500))
        let client = FakeWatchChatClient(
            channel: FakeWatchVoiceChannel(),
            chatSnapshot: RemoteChatSnapshot(
                threadID: "th-1",
                items: [RemoteChatItem(id: "a-1", kind: "assistant", text: "Earlier reply")]
            ),
            threadsList: [existing],
            newChatThreadID: "th-new-shared"
        )
        let session = WatchVoiceSession(client: client, audio: FakeWatchAudioPlayback())

        await session.prepareSession()
        XCTAssertEqual(session.activeThreadID, "th-1")
        XCTAssertTrue(client.openedThreadIDs.isEmpty, "Should not reopen thread that is already open on Mac")

        await session.startNewChat()

        XCTAssertEqual(client.newChatCount, 1)
        XCTAssertEqual(session.activeThreadID, "th-new-shared")
        XCTAssertEqual(session.replyText, "")
        XCTAssertEqual(session.transcriptText, "")
        XCTAssertEqual(session.state, .idle)

        let result = try await session.sendTranscript("Start fresh")
        XCTAssertEqual(result?.threadID, "th-new-shared")
        XCTAssertEqual(client.sentMessages.count, 1)
        XCTAssertEqual(client.sentMessages[0].text, "Start fresh")
        XCTAssertEqual(client.sentMessages[0].threadID, "th-new-shared")
    }

    // MARK: - S7: Mute drops audio frames; End sends cancel/tts.stop + tts.enable false

    @MainActor
    func testS7MuteDropsAudioFramesAndUnmuteResumes() async {
        let socket = FakeWatchVoiceChannel()
        let client = FakeWatchChatClient(channel: socket)
        let session = WatchVoiceSession(client: client, audio: FakeWatchAudioPlayback(), makeStreamID: { "stream-mute" })

        await session.startListening()

        let pcmA = Data(repeating: 0x0A, count: VoiceWire.frameBytes)
        let pcmMuted = Data(repeating: 0x0B, count: VoiceWire.frameBytes)
        let pcmC = Data(repeating: 0x0C, count: VoiceWire.frameBytes)

        await session.sendAudioFrame(pcmA)

        session.toggleMute()
        XCTAssertTrue(session.isMuted)
        await session.sendAudioFrame(pcmMuted)
        await session.sendAudioFrame(pcmMuted)

        session.toggleMute()
        XCTAssertFalse(session.isMuted)
        await session.sendAudioFrame(pcmC)

        let binaryFrames = socket.sentEvents.compactMap { event -> Data? in
            if case .binary(let data) = event { return data }
            return nil
        }
        XCTAssertEqual(binaryFrames.count, 2)
        XCTAssertEqual(VoiceWire.parseAudioFrame(binaryFrames[0])?.seq, 0)
        XCTAssertEqual(VoiceWire.parseAudioFrame(binaryFrames[0])?.pcm, pcmA)
        XCTAssertEqual(VoiceWire.parseAudioFrame(binaryFrames[1])?.seq, 1)
        XCTAssertEqual(VoiceWire.parseAudioFrame(binaryFrames[1])?.pcm, pcmC)
    }

    @MainActor
    func testS7EndWhileListeningSendsCancelAndTTSEnableFalse() async {
        let socket = FakeWatchVoiceChannel()
        let client = FakeWatchChatClient(channel: socket)
        let audio = FakeWatchAudioPlayback()
        let session = WatchVoiceSession(client: client, audio: audio, makeStreamID: { "stream-cancel" })

        await session.startListening()
        await session.endSession()

        XCTAssertEqual(session.state, .idle)
        XCTAssertFalse(session.isMuted)
        XCTAssertTrue(socket.closed)
        XCTAssertGreaterThanOrEqual(audio.stopCount, 1)

        let textMessages = socket.sentEvents.compactMap { event -> VoiceClientMessage? in
            if case .text(let json) = event { return VoiceClientMessage.parse(json) }
            return nil
        }
        XCTAssertEqual(textMessages, [
            .ttsEnable(true),
            .start(id: "stream-cancel", mode: .send),
            .cancel(id: "stream-cancel"),
            .ttsEnable(false),
        ])
    }

    @MainActor
    func testS7EndWhileSpeakingSendsTTSStopAndTTSEnableFalse() async {
        let socket = FakeWatchVoiceChannel()
        let client = FakeWatchChatClient(channel: socket)
        let audio = FakeWatchAudioPlayback()
        let session = WatchVoiceSession(client: client, audio: audio, makeStreamID: { "stream-speak" })

        await session.startListening()
        await session.stopListening()

        // Drive session into `.speaking` via incoming TTS chunk.
        await session.handle(.text(VoiceServerMessage.ttsChunk(reply: "r-1", index: 0, last: false).json))
        await session.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data("WAV".utf8))))
        XCTAssertEqual(session.state, .speaking)

        let stopsBefore = audio.stopCount
        await session.endSession()

        XCTAssertEqual(session.state, .idle)
        XCTAssertTrue(socket.closed)
        XCTAssertEqual(audio.stopCount, stopsBefore + 1)

        let textMessages = socket.sentEvents.compactMap { event -> VoiceClientMessage? in
            if case .text(let json) = event { return VoiceClientMessage.parse(json) }
            return nil
        }
        XCTAssertEqual(textMessages, [
            .ttsEnable(true),
            .start(id: "stream-speak", mode: .send),
            .end(id: "stream-speak"),
            .ttsStop,
            .ttsEnable(false),
        ])
    }

    @MainActor
    func testS7EndWhileThinkingSendsTTSStopAndTTSEnableFalse() async {
        let socket = FakeWatchVoiceChannel()
        let client = FakeWatchChatClient(channel: socket)
        let session = WatchVoiceSession(client: client, audio: FakeWatchAudioPlayback(), makeStreamID: { "stream-think" })

        await session.startListening()
        await session.stopListening()
        XCTAssertEqual(session.state, .thinking)

        await session.endSession()

        XCTAssertEqual(session.state, .idle)
        XCTAssertTrue(socket.closed)

        let textMessages = socket.sentEvents.compactMap { event -> VoiceClientMessage? in
            if case .text(let json) = event { return VoiceClientMessage.parse(json) }
            return nil
        }
        XCTAssertEqual(textMessages, [
            .ttsEnable(true),
            .start(id: "stream-think", mode: .send),
            .end(id: "stream-think"),
            .ttsStop,
            .ttsEnable(false),
        ])
    }
}

// MARK: - Test Doubles

private final class FakeWatchVoiceChannel: VoiceChannel, @unchecked Sendable {
    enum SentEvent: Equatable {
        case text(String)
        case binary(Data)
    }

    private let lock = NSLock()
    private var _sentEvents: [SentEvent] = []
    private var _closed = false
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation

    init() {
        var captured: AsyncThrowingStream<VoiceInbound, Error>.Continuation!
        stream = AsyncThrowingStream { continuation in
            captured = continuation
        }
        continuation = captured
    }

    var sentEvents: [SentEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _sentEvents
    }

    var closed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _closed
    }

    func send(text: String) async throws {
        lock.lock()
        _sentEvents.append(.text(text))
        lock.unlock()
    }

    func send(binary: Data) async throws {
        lock.lock()
        _sentEvents.append(.binary(binary))
        lock.unlock()
    }

    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> {
        stream
    }

    func close() {
        lock.lock()
        _closed = true
        lock.unlock()
        continuation.finish()
    }

    func emit(_ inbound: VoiceInbound) {
        continuation.yield(inbound)
    }

    func finishIncoming() {
        continuation.finish()
    }
}

private final class FakeWatchChatClient: WatchVoiceChatClient, @unchecked Sendable {
    struct SentMessage: Equatable {
        let text: String
        let threadID: String?
    }

    private let lock = NSLock()
    private let channel: any VoiceChannel
    private var currentSnapshot: RemoteChatSnapshot
    private var threadsList: [RemoteChatThread]
    private var snapshotByThread: [String: RemoteChatSnapshot]
    private let newChatThreadID: String

    private var _openedThreadIDs: [String] = []
    private var _newChatCount: Int = 0
    private var _sentMessages: [SentMessage] = []

    init(
        channel: any VoiceChannel,
        chatSnapshot: RemoteChatSnapshot = RemoteChatSnapshot(),
        threadsList: [RemoteChatThread] = [],
        snapshotByThread: [String: RemoteChatSnapshot] = [:],
        newChatThreadID: String = "th-new"
    ) {
        self.channel = channel
        self.currentSnapshot = chatSnapshot
        self.threadsList = threadsList
        self.snapshotByThread = snapshotByThread
        self.newChatThreadID = newChatThreadID
    }

    var openedThreadIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _openedThreadIDs
    }

    var newChatCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _newChatCount
    }

    var sentMessages: [SentMessage] {
        lock.lock()
        defer { lock.unlock() }
        return _sentMessages
    }

    func chat() async throws -> RemoteChatSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return currentSnapshot
    }

    func threads() async throws -> [RemoteChatThread] {
        lock.lock()
        defer { lock.unlock() }
        return threadsList
    }

    func openThread(id: String) async throws {
        lock.lock()
        _openedThreadIDs.append(id)
        if let snapshot = snapshotByThread[id] {
            currentSnapshot = snapshot
        } else {
            currentSnapshot.threadID = id
        }
        lock.unlock()
    }

    func newChat() async throws {
        lock.lock()
        _newChatCount += 1
        currentSnapshot = RemoteChatSnapshot(threadID: newChatThreadID, items: [])
        lock.unlock()
    }

    @discardableResult
    func send(text: String, threadID: String?) async throws -> RemoteSendResult {
        lock.lock()
        _sentMessages.append(SentMessage(text: text, threadID: threadID))
        let resolvedThread = threadID ?? currentSnapshot.threadID ?? newChatThreadID
        lock.unlock()
        return RemoteSendResult(outcome: "sent", threadID: resolvedThread)
    }

    func openVoiceChannel() -> any VoiceChannel {
        channel
    }
}

@MainActor
private final class FakeWatchAudioPlayback: WatchAudioPlayback {
    private(set) var enqueuedWAVs: [Data] = []
    private(set) var stopCount: Int = 0

    func enqueue(wav: Data) {
        enqueuedWAVs.append(wav)
    }

    func stop() {
        stopCount += 1
    }
}
