import XCTest
import IronPetKit
@testable import IronPetRemote

/// The Mac as the tests see it: sockets fail to send while it is down, and every socket logs into one place.
final class Mac: @unchecked Sendable {
    private let lock = NSLock()
    private var isUp = false
    private var texts: [String] = []
    private var frames = 0
    private var sockets: [Socket] = []

    var up: Bool {
        get { lock.withLock { isUp } }
        set { lock.withLock { isUp = newValue } }
    }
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
    func send(text: String) async throws { try mac.log(text: text) }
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
    func start() async throws -> AsyncStream<Data> {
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

    override func setUp() async throws {
        savedTimeout = VoiceModel.reconnectTimeout
        savedInterval = VoiceModel.reconnectInterval
        VoiceModel.reconnectInterval = .milliseconds(10)
    }

    override func tearDown() async throws {
        VoiceModel.reconnectTimeout = savedTimeout
        VoiceModel.reconnectInterval = savedInterval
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
