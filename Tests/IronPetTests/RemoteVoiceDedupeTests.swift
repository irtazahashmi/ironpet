@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A message the phone sends by voice and again by `chat.send` with the stream id as the client id lands in the chat once.
@MainActor
final class RemoteVoiceDedupeTests: XCTestCase {
    private var session: ChatSession!
    private var api: IronPetAPI!
    private var voice: RemoteVoice!
    private var remote: RemoteChat!
    private var ledger: RemoteSendLedger!
    private var out: [RemoteVoice.Output] = []
    private var prompts: [String] = []
    private let device = "phone-1"
    private let id = "3f2b8c1e-5a4d-4e6f-9b7a-1c2d3e4f5a6b"

    override func setUp() async throws {
        session = ChatSession(restore: false, speech: SpeechPlayer())
        session.workspace = FileManager.default.temporaryDirectory
        api = APITestSupport.makeAPI(chat: session)
        api.settings.update { $0.voice.enabled = true }
        ledger = RemoteSendLedger()
        out = []
        prompts = []
        session.turnRunner = { [unowned self] turn, onEvent in
            prompts.append(turn.prompt)
            onEvent(.finished(error: nil))
        }
        voice = RemoteVoice(api: api, device: device, ledger: ledger) { [unowned self] in out.append($0) }
        remote = RemoteChat(api: api, device: device, uploads: RemoteUploads())
    }

    override func tearDown() async throws { voice.close() }

    private func speak(_ stream: String) {
        voice.receive(text: VoiceClientMessage.start(id: stream, mode: .send).json)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        voice.receive(text: VoiceClientMessage.end(id: stream).json)
    }

    private var userItems: Int { session.items.filter { if case .user = $0.kind { true } else { false } }.count }

    private var transcripts: Int {
        out.filter { if case .text(let text) = $0, case .transcript = VoiceServerMessage.parse(text) { true } else { false } }.count
    }

    private func wait(_ what: String, until condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(150))
        await ChatSession.finishLaunching()
        await Task.yield()
    }

    // MARK: S1

    func testAResendAfterTheVoiceMessageCreatesNothing() async throws {
        api.voice.transcribeAudio = { _, _, _ in "run the tests" }
        speak(id)
        await wait("the turn") { self.prompts.count == 1 }
        let ack = try await remote.send(clientID: id, ["text": "run the tests"], ledger: ledger)
        await settle()
        XCTAssertEqual(ack.outcome, "sent")
        XCTAssertEqual(userItems, 1)
        XCTAssertEqual(prompts.count, 1)
    }

    // MARK: S2

    func testAResendThatArrivesFirstMakesTheVoicePathAddNothing() async throws {
        var release: CheckedContinuation<Void, Never>?
        api.voice.transcribeAudio = { _, _, _ in
            await withCheckedContinuation { release = $0 }
            return "run the tests"
        }
        speak(id)
        await wait("the transcription to start") { release != nil }
        let ack = try await remote.send(clientID: id, ["text": "run the tests"], ledger: ledger)
        XCTAssertEqual(ack.outcome, "sent")
        release?.resume()
        await wait("the transcript") { self.transcripts == 1 }
        await settle()
        XCTAssertEqual(userItems, 1)
        XCTAssertEqual(prompts.count, 1)
    }

    // MARK: S3

    func testTheSameStreamIdSentTwiceCreatesOneMessage() async throws {
        api.voice.transcribeAudio = { _, _, _ in "run the tests" }
        speak(id)
        await wait("the first transcript") { self.transcripts == 1 }
        speak(id)
        await wait("the second transcript") { self.transcripts == 2 }
        await settle()
        XCTAssertEqual(userItems, 1)
        XCTAssertEqual(prompts.count, 1)
    }

    // MARK: S4

    func testTwoIdsWithTheSameTextAreTwoMessages() async throws {
        api.voice.transcribeAudio = { _, _, _ in "run the tests" }
        speak(id)
        await wait("the first turn") { self.prompts.count == 1 }
        _ = try await remote.send(clientID: UUID().uuidString.lowercased(), ["text": "run the tests"], ledger: ledger)
        await wait("the second turn") { self.prompts.count == 2 }
        speak(UUID().uuidString.lowercased())
        await wait("the third turn") { self.prompts.count == 3 }
        XCTAssertEqual(userItems, 3)
    }

    // MARK: S6

    func testTheLedgerTreatsUpperAndLowerCaseIdsAsOne() async throws {
        var runs = 0
        let work = { () async throws -> RemoteSendAck in
            runs += 1
            return RemoteSendAck(clientID: self.id, outcome: "sent", itemID: nil, seq: 1)
        }
        _ = try await ledger.once(device: device, clientID: id.uppercased(), work)
        _ = try await ledger.once(device: device, clientID: id.lowercased(), work)
        XCTAssertEqual(runs, 1)
    }
}
