import XCTest
import IronPetKit
@testable import IronPetRemote

/// The Mac as the tests see it: sockets fail to send while it is down, and every socket logs into one place.
enum PingBehavior { case answers, throwsError, never }

final class Mac: @unchecked Sendable {
    private let lock = NSLock()
    private var isUp = false
    private var texts: [String] = []
    private var frames = 0
    private var sockets: [Socket] = []
    private var pingBehavior = PingBehavior.answers

    var up: Bool {
        get { lock.withLock { isUp } }
        set { lock.withLock { isUp = newValue } }
    }
    var pings: PingBehavior {
        get { lock.withLock { pingBehavior } }
        set { lock.withLock { pingBehavior = newValue } }
    }
    /// What the Mac does with a message, so a test can answer `tts.speak`. Set it before the first socket opens.
    var onMessage: (@Sendable (VoiceClientMessage, Socket) -> Void)?
    var opened: Int { lock.withLock { sockets.count } }
    var latest: Socket? { lock.withLock { sockets.last } }
    var messages: [VoiceClientMessage] { lock.withLock { texts.compactMap(VoiceClientMessage.parse) } }
    var frameCount: Int { lock.withLock { frames } }
    var ends: Int { messages.filter { if case .end = $0 { true } else { false } }.count }
    var starts: Int { messages.filter { if case .start = $0 { true } else { false } }.count }

    func add(_ socket: Socket) { lock.withLock { sockets.append(socket) } }
    /// The connection drops: the Mac goes down and every open socket ends.
    func drop() {
        let open = lock.withLock { isUp = false; return sockets }
        for socket in open { socket.finish() }
    }

    func log(text: String) throws {
        try lock.withLock {
            guard isUp else { throw URLError(.cannotConnectToHost) }
            texts.append(text)
        }
    }
    func logFrame() throws {
        try lock.withLock {
            guard isUp else { throw URLError(.cannotConnectToHost) }
            frames += 1
        }
    }
}

final class Socket: VoiceChannel, @unchecked Sendable {
    let mac: Mac
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation
    init(_ mac: Mac) { self.mac = mac; (stream, continuation) = AsyncThrowingStream.makeStream(); mac.add(self) }
    func finish() { continuation.finish(throwing: URLError(.networkConnectionLost)) }
    func send(text: String) async throws {
        try mac.log(text: text)
        if let parsed = VoiceClientMessage.parse(text) { mac.onMessage?(parsed, self) }
    }
    func push(_ inbound: VoiceInbound) { continuation.yield(inbound) }
    func ping() async throws {
        switch mac.pings {
        case .answers: break
        case .throwsError: throw URLError(.networkConnectionLost)
        case .never: try await Task.sleep(for: .seconds(60))
        }
    }
    func send(binary: Data) async throws { try mac.logFrame() }
    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }
    func close() { continuation.finish() }
}

@MainActor
private final class SilentEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

private final class Idle: IdleTimerControl { var isIdleTimerDisabled = false }

private final class Mic: MicSource, @unchecked Sendable {
    private var continuation: AsyncStream<Data>.Continuation?
    var onFailure: (@Sendable (String) -> Void)?
    /// Makes `start()` finish later, as the real microphone does.
    var startDelay: Duration = .zero
    func start() async throws -> AsyncStream<Data> {
        if startDelay > .zero { try await Task.sleep(for: startDelay) }
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }
    func stop() { continuation?.finish() }
    func feed(loud: Bool, seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            var pcm = Data()
            for _ in 0..<1_600 { withUnsafeBytes(of: Int16(loud ? 16_000 : 0).littleEndian) { pcm.append(contentsOf: $0) } }
            continuation?.yield(pcm)
        }
    }
}

/// Voice mode listens at once when the Mac does not answer, reconnects in the background, and keeps the message (#932).
@MainActor
final class VoiceReconnectTests: XCTestCase {
    private var savedTimeout = VoiceModel.reconnectTimeout
    private var savedInterval = VoiceModel.reconnectInterval
    private var savedPing = VoiceModel.pingInterval
    private var savedPong = VoiceModel.pongTimeout

    override func setUp() async throws {
        savedTimeout = VoiceModel.reconnectTimeout
        savedInterval = VoiceModel.reconnectInterval
        savedPing = VoiceModel.pingInterval
        savedPong = VoiceModel.pongTimeout
        VoiceModel.reconnectInterval = .milliseconds(10)
        VoiceModel.pingInterval = .milliseconds(20)
        VoiceModel.pongTimeout = .milliseconds(30)
    }

    override func tearDown() async throws {
        VoiceModel.reconnectTimeout = savedTimeout
        VoiceModel.reconnectInterval = savedInterval
        VoiceModel.pingInterval = savedPing
        VoiceModel.pongTimeout = savedPong
    }

    private func rig() -> (voice: VoiceModel, mic: Mic, mac: Mac, events: () -> [VoiceModel.SendEvent], connection: () -> [Bool]) {
        let mac = Mac()
        let mic = Mic()
        let voice = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "reconnect-\(UUID().uuidString)")!,
                               openChannel: { Socket(mac) }, makeMic: { mic }, idleTimer: Idle())
        var events: [VoiceModel.SendEvent] = []
        var connection: [Bool] = []
        voice.onSend = { events.append($0) }
        voice.onActivity = { content in
            let connecting = content.phase == .connecting
            if connecting != (connection.last ?? false) { connection.append(connecting) }
        }
        return (voice, mic, mac, { events }, { connection })
    }

    private func poll(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // S1
    func testVoiceModeListensAtOnceWhileTheMacIsDownAndShowsConnecting() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, _, _, _, connection) = rig()
        let listening = await voice.startVoiceMode()
        XCTAssertTrue(listening)
        XCTAssertNil(voice.startFailure)
        XCTAssertEqual(voice.state, .recording)
        XCTAssertTrue(voice.connecting)
        XCTAssertEqual(connection(), [true])
        voice.stop()
    }

    // S2
    func testTheKeptMessageIsSentWhenTheMacComesUpBeforeTheTimeout() async throws {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, mac, events, connection) = rig()
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        mac.up = true
        await poll { !voice.connecting }
        XCTAssertEqual(connection(), [true, false])
        XCTAssertEqual(mac.starts, 1)
        XCTAssertGreaterThan(mac.frameCount, 0, "what was said before the Mac answered is sent")
        mic.feed(loud: false, seconds: 3)
        await poll { mac.ends == 1 }
        XCTAssertEqual(mac.ends, 1)
        var id = ""
        for case .start(let value, _) in mac.messages { id = value }
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "run the tests").json))
        XCTAssertTrue(events().contains(.transcribed(id: id, text: "run the tests")))
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertNil(voice.errorMessage)
    }

    // S12
    func testPastTheTimeoutVoiceModeStaysOnKeepsListeningAndKeepsTrying() async {
        VoiceModel.reconnectTimeout = .milliseconds(60)
        let (voice, mic, mac, events, _) = rig()
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        await poll { voice.errorMessage == VoiceModel.notReachedNotice }
        XCTAssertEqual(voice.errorMessage, VoiceModel.notReachedNotice, "it says it could not connect yet")
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertEqual(voice.state, .recording)
        XCTAssertTrue(voice.connecting, "it keeps trying")
        mac.up = true
        await poll { !voice.connecting }
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertNil(voice.errorMessage, "the notice goes away once the Mac answers")
        XCTAssertEqual(mac.starts, 1)
        XCTAssertFalse(events().contains { if case .failed = $0 { true } else { false } })
        voice.stop()
    }

    // S9
    func testTwoMessagesSpokenWhileDisconnectedAreKeptInOrderAndVoiceModeStaysOn() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, mac, events, _) = rig()
        _ = await voice.startVoiceMode()
        for _ in 0..<2 {
            let before = events().count
            mic.feed(loud: true, seconds: 1)
            mic.feed(loud: false, seconds: 3)
            await poll { events().count >= before + 2 }
            XCTAssertTrue(voice.voiceModeOn)
        }
        let saved = events().compactMap { event -> String? in if case .offline(let id, _) = event { id } else { nil } }
        let started = events().compactMap { event -> String? in if case .started(let id, _) = event { id } else { nil } }
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved, started, "the messages are kept in the order they were spoken")
        XCTAssertEqual(Set(saved).count, 2)
        await poll { voice.state == .recording }
        XCTAssertEqual(voice.state, .recording, "it listens for the next message")
        XCTAssertFalse(events().contains { if case .failed = $0 { true } else { false } })
        mac.up = true
        await poll { !voice.connecting }
        XCTAssertFalse(voice.connecting)
        XCTAssertTrue(voice.voiceModeOn)
        voice.stop()
    }

    // S10
    func testAReplyThatArrivesAfterTheReconnectIsSpoken() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, _, mac, _, _) = rig()
        _ = await voice.startVoiceMode()
        mac.up = true
        await poll { !voice.connecting }
        XCTAssertTrue(mac.messages.contains(.ttsEnable(true)), "the new socket asks for spoken replies")
        voice.handle(.text(VoiceServerMessage.ttsChunk(reply: "r1", index: 0, last: true).json))
        voice.handle(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2]))))
        XCTAssertTrue(voice.speaking)
        XCTAssertEqual(voice.readingItem, "r1")
        voice.stop()
    }

    // S11
    func testAConnectionThatClosesAfterTheMacHadTheTextKeepsVoiceModeOnAndSaysLostNotFailed() async throws {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, mac, events, _) = rig()
        mic.startDelay = .milliseconds(50)
        mac.up = true
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { mac.ends == 1 }
        var id = ""
        for case .start(let value, _) in mac.messages { id = value }
        voice.handle(.text(VoiceServerMessage.transcript(id: id, text: "run the tests").json))
        mac.drop()
        await poll { voice.connecting }
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertTrue(events().contains(.lost(id: id)))
        XCTAssertFalse(events().contains { if case .failed = $0 { true } else { false } }, "one state, never failed plus queued")
        await poll { voice.state == .recording }
        XCTAssertEqual(voice.state, .recording)
        mac.up = true
        await poll { !voice.connecting }
        XCTAssertFalse(voice.connecting)
        voice.stop()
    }

    // S3
    func testAMessageThatEndsWhileTheMacIsDownIsHandedToTheChatToKeepWithItsAudio() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, _, events, _) = rig()
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { events().contains { if case .offline = $0 { true } else { false } } }
        let saved = events().compactMap { event -> Data? in if case .offline(_, let audio) = event { audio } else { nil } }
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(saved.first?.isEmpty ?? true)
        XCTAssertTrue(voice.voiceModeOn)
        voice.stop()
    }

    private func lastStreamID(_ mac: Mac) -> String {
        var id = ""
        for case .start(let value, _) in mac.messages { id = value }
        return id
    }

    // Voice mode ends only when the user stops it (#932).
    func testAMacErrorReplyKeepsVoiceModeOnShowsTheReasonAndListensAgain() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, mac, events, _) = rig()
        mac.up = true
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { mac.ends == 1 }
        voice.handle(.text(VoiceServerMessage.error(id: lastStreamID(mac), message: "The speech model is busy.").json))
        XCTAssertTrue(voice.voiceModeOn)
        await poll { voice.state == .recording }
        XCTAssertEqual(voice.state, .recording, "it listens for the next message")
        XCTAssertEqual(voice.errorMessage, "The speech model is busy.", "the reason stays on screen")
        XCTAssertTrue(events().contains { if case .failed(_, "The speech model is busy.") = $0 { true } else { false } })
        voice.stop()
    }

    func testAFailedResendWhileVoiceModeIsOnKeepsItOnAndReconnects() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let (voice, mic, mac, _, _) = rig()
        mac.up = true
        _ = await voice.startVoiceMode()
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { mac.ends == 1 }
        let id = lastStreamID(mac)
        voice.handle(.text(VoiceServerMessage.error(id: id, message: "The speech model is busy.").json))
        mac.up = false
        await voice.resend(id)
        XCTAssertTrue(voice.voiceModeOn, "a failed send never turns voice mode off")
        await poll { voice.connecting }
        XCTAssertTrue(voice.connecting)
        XCTAssertEqual(voice.errorMessage, "The Mac is not reachable.")
        voice.stop()
    }

    // MARK: Ping, replay and log (#1093)

    private func behaviorRig(_ mac: Mac, chat: ChatStub, engine: (any ClipEngine)? = nil) -> (voice: VoiceModel, mic: Mic, log: () -> [String]) {
        let mic = Mic()
        let voice = VoiceModel(player: ReplyPlayer(engine: engine ?? SilentEngine()), defaults: UserDefaults(suiteName: "reconnect-\(UUID().uuidString)")!,
                               openChannel: { Socket(mac) }, makeMic: { mic }, idleTimer: Idle())
        var lines: [String] = []
        voice.connectionLog = { lines.append($0) }
        voice.missedReplies = { await chat.ask() }
        return (voice, mic, { lines })
    }

    /// The Mac answers `tts.speak` with one chunk, its audio and the end.
    private func answerSpeaks(_ mac: Mac) {
        mac.onMessage = { message, socket in
            guard case .ttsSpeak(let item) = message else { return }
            socket.push(.text(VoiceServerMessage.ttsChunk(reply: item, index: 0, last: true).json))
            socket.push(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([1, 2]))))
            socket.push(.text(VoiceServerMessage.ttsEnd(reply: item).json))
        }
    }

    private func spokenItems(_ mac: Mac) -> [String] {
        mac.messages.compactMap { if case .ttsSpeak(let item) = $0 { item } else { nil } }
    }

    /// A message sent and no reply yet: the phone waits for one.
    private func sendAMessage(_ voice: VoiceModel, _ mic: Mic, _ mac: Mac) async {
        mic.feed(loud: true, seconds: 1)
        mic.feed(loud: false, seconds: 3)
        await poll { mac.ends == 1 }
        voice.handle(.text(VoiceServerMessage.transcript(id: lastStreamID(mac), text: "secret words").json))
    }

    // S2
    func testASocketWhosePingThrowsIsDroppedAndVoiceModeReconnects() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        mac.up = true
        let (voice, _, _) = behaviorRig(mac, chat: ChatStub())
        _ = await voice.startVoiceMode()
        XCTAssertEqual(mac.opened, 1)
        mac.pings = .throwsError
        await poll { mac.opened >= 2 }
        mac.pings = .answers
        XCTAssertGreaterThanOrEqual(mac.opened, 2, "a new socket replaces the one whose ping failed")
        XCTAssertTrue(voice.voiceModeOn)
        await poll { !voice.connecting }
        XCTAssertFalse(voice.connecting)
        voice.stop()
    }

    // S2
    func testASocketThatNeverAnswersThePingIsDroppedAfterTheTimeout() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        mac.up = true
        let (voice, _, log) = behaviorRig(mac, chat: ChatStub())
        _ = await voice.startVoiceMode()
        mac.pings = .never
        await poll { mac.opened >= 2 }
        mac.pings = .answers
        XCTAssertGreaterThanOrEqual(mac.opened, 2)
        XCTAssertTrue(voice.voiceModeOn)
        XCTAssertTrue(log().contains { $0.hasPrefix("ping failed") })
        voice.stop()
    }

    // S3
    func testAReplyMissedWhileTheSocketWasDownIsSpokenAfterTheReconnect() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        answerSpeaks(mac)
        mac.up = true
        let chat = ChatStub()
        chat.ids = ["a1"]
        let (voice, mic, _) = behaviorRig(mac, chat: chat, engine: FinishingEngine())
        _ = await voice.startVoiceMode()
        await sendAMessage(voice, mic, mac)
        mac.drop()
        await poll { voice.connecting }
        mac.up = true
        await poll { spokenItems(mac) == ["a1"] }
        XCTAssertEqual(spokenItems(mac), ["a1"], "the reply of the chat is asked for by its id")
        await poll { !voice.speaking && voice.state == .recording }
        XCTAssertFalse(voice.speaking)
        XCTAssertEqual(voice.state, .recording, "it listens again after the reply ends")
        XCTAssertTrue(voice.voiceModeOn)
        voice.stop()
    }

    // S4
    func testRepliesOfTheTurnAreNotPlayedWhileTheReplayWaitsAndTheMissedOnesPlayInChatOrder() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        answerSpeaks(mac)
        mac.up = true
        let chat = ChatStub()
        chat.runningAsks = 3
        chat.ids = ["a1", "a2"]
        let (voice, mic, _) = behaviorRig(mac, chat: chat, engine: FinishingEngine())
        _ = await voice.startVoiceMode()
        await sendAMessage(voice, mic, mac)
        mac.drop()
        await poll { voice.connecting }
        mac.up = true
        await poll { chat.asks >= 1 }
        // The turn is still running: its own reply arrives on the new socket and is not played.
        mac.latest?.push(.text(VoiceServerMessage.ttsChunk(reply: "turn", index: 0, last: true).json))
        mac.latest?.push(.binary(VoiceWire.ttsFrame(index: 0, wav: Data([9]))))
        mac.latest?.push(.text(VoiceServerMessage.ttsEnd(reply: "turn").json))
        try? await Task.sleep(for: .milliseconds(10))
        XCTAssertFalse(voice.speaking)
        XCTAssertNil(voice.readingItem)
        XCTAssertTrue(spokenItems(mac).isEmpty, "nothing is asked for while the turn runs")
        await poll { spokenItems(mac).count == 2 }
        XCTAssertEqual(spokenItems(mac), ["a1", "a2"])
        voice.stop()
    }

    // S4
    func testAConnectionLostWhileTheReplayWaitsForTheTurnAsksTheChatAgain() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        answerSpeaks(mac)
        mac.up = true
        let chat = ChatStub()
        chat.runningAsks = 2
        chat.ids = ["a1"]
        let (voice, mic, _) = behaviorRig(mac, chat: chat, engine: FinishingEngine())
        _ = await voice.startVoiceMode()
        await sendAMessage(voice, mic, mac)
        mac.drop()
        await poll { voice.connecting }
        mac.up = true
        await poll { chat.asks >= 1 }
        mac.drop()
        await poll { voice.connecting }
        mac.up = true
        await poll { spokenItems(mac) == ["a1"] }
        XCTAssertEqual(spokenItems(mac), ["a1"], "the second replay has no list of its own and reads what the chat shows")
        voice.stop()
    }

    // S5
    func testTheConnectionLogHasTheOpenTheDropWithItsReasonAndTheReconnectAndNoText() async {
        VoiceModel.reconnectTimeout = .seconds(60)
        let mac = Mac()
        mac.up = true
        let (voice, mic, log) = behaviorRig(mac, chat: ChatStub())
        _ = await voice.startVoiceMode()
        await sendAMessage(voice, mic, mac)
        mac.drop()
        await poll { voice.connecting }
        mac.up = true
        await poll { log().contains { $0.hasPrefix("reconnected") } }
        let lines = log()
        let order = ["socket opened", "voice mode on", "socket dropped", "reconnect attempt", "reconnected"]
        var from = lines.startIndex
        for prefix in order {
            guard let found = lines[from...].firstIndex(where: { $0.hasPrefix(prefix) }) else {
                return XCTFail("\(prefix) is missing or out of order in \(lines)")
            }
            from = found
        }
        XCTAssertTrue(lines.contains { $0.hasPrefix("socket dropped: ") && $0.contains("NSURLErrorDomain") }, "the drop names its reason")
        XCTAssertFalse(lines.contains { $0.contains("secret") }, "no transcript text in the log")
        voice.stop()
    }

    func testAMicrophoneThatCannotListenEndsVoiceModeAndNamesTheReason() async {
        let mac = Mac()
        let denied = DeniedMic()
        let voice = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "reconnect-\(UUID().uuidString)")!,
                               openChannel: { Socket(mac) }, makeMic: { denied }, idleTimer: Idle())
        let listening = await voice.startVoiceMode()
        XCTAssertFalse(listening)
        XCTAssertEqual(voice.startFailure, .microphoneDenied)
        XCTAssertEqual(voice.errorMessage, MicError.denied.errorDescription)
    }
}

private final class DeniedMic: MicSource, @unchecked Sendable {
    var onFailure: (@Sendable (String) -> Void)?
    func start() async throws -> AsyncStream<Data> { throw MicError.denied }
    func stop() {}
}

/// The chat as the replay asks for it: the turn runs for the first asks, then the replies are there.
@MainActor
private final class ChatStub {
    var runningAsks = 0
    var ids: [String] = []
    private(set) var asks = 0

    func ask() async -> (running: Bool, ids: [String]) {
        asks += 1
        return (asks <= runningAsks, ids)
    }
}

/// A clip engine whose clips end at once.
@MainActor
private final class FinishingEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {
        Task { @MainActor in onFinish() }
    }
    func stop() {}
}
