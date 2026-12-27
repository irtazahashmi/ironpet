import XCTest
@testable import IronPet
@testable import IronPetCore

/// While voice mode is on, every reply is read aloud, whether the message was spoken, typed or pasted. Outside voice mode a typed message stays silent.
@MainActor
final class ChatVoiceModeSpeechTests: XCTestCase {
    private var fake: FakeSpeechOutput!
    private var session: ChatSession!
    private var deliver: [(AgentEvent) -> Void] = []
    private var voiceMode = false

    override func setUp() async throws {
        TestMemory.isolate()
        fake = FakeSpeechOutput()
        fake.isEnabled = { true }
        session = ChatSession(restore: false, speech: fake)
        // A new session reads its chat and voice model from UserDefaults.standard, which every test process on the machine shares through
        // com.apple.dt.xctest.tool.plist. A voice model left there by another test or run makes a typed message wait for the turn's end
        // instead of steering it. Both models are set here so the test does not depend on that state.
        session.model = nil
        session.voiceModel = nil
        session.workspace = FileManager.default.temporaryDirectory
        deliver = []
        voiceMode = false
        session.voiceModeActive = { [unowned self] in voiceMode }
        session.turnRunner = { [unowned self] _, onEvent in deliver.append(onEvent) }
        session.steerRunner = { _ in .delivered }
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func waitForUserMessages(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        func users() -> Int { session.items.filter { if case .user = $0.kind { true } else { false } }.count }
        while users() < count, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        if users() < count { XCTFail("timed out waiting for the steered message", file: file, line: line) }
    }

    func testPastedMessageDuringASpokenTurnIsReadAloud() async {
        voiceMode = true
        XCTAssertEqual(session.submitLocal("first", files: [], reply: nil, spoken: true), .sent)
        await settle()
        deliver.at(0)(.assistant("Looking at it. "))
        XCTAssertEqual(session.submitLocal("here is a picture", files: [], reply: nil, spoken: false), .queued)
        await waitForUserMessages(2)
        deliver.at(0)(.assistant("It is a cat. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Looking at it.", "It is a cat."])
    }

    func testSpokenMessageSteeredIntoATypedTurnReadsTheRestOfTheReply() async {
        XCTAssertEqual(session.submitLocal("first", files: [], reply: nil, spoken: false), .sent)
        await settle()
        deliver.at(0)(.assistant("Before the voice message. "))
        voiceMode = true
        XCTAssertEqual(session.submitLocal("and the tests", files: [], reply: nil, spoken: true), .queued)
        await waitForUserMessages(2)
        XCTAssertTrue(session.readsReply)
        deliver.at(0)(.assistant("Tests pass. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Tests pass."])
    }

    func testTypedMessageIsNotReadAloudOutsideVoiceMode() async {
        XCTAssertEqual(session.submitLocal("hello", files: [], reply: nil, spoken: false), .sent)
        await settle()
        XCTAssertFalse(session.readsReply)
        deliver.at(0)(.assistant("Hi there. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertTrue(fake.spoken.isEmpty)
    }

    func testTypedMessageStartingANewTurnInVoiceModeIsReadAloudAndSoIsTheNextSpokenOne() async {
        voiceMode = true
        XCTAssertEqual(session.submitLocal("typed", files: [], reply: nil, spoken: false), .sent)
        await settle()
        XCTAssertTrue(session.readsReply)
        deliver.at(0)(.assistant("Typed reply. "))
        deliver.at(0)(.finished(error: nil))
        await settle()
        XCTAssertEqual(session.submitLocal("spoken", files: [], reply: nil, spoken: true), .sent)
        await settle()
        deliver.at(1)(.assistant("Spoken reply. "))
        deliver.at(1)(.finished(error: nil))
        await settle()
        XCTAssertEqual(fake.spoken.map(\.text), ["Typed reply.", "Spoken reply."])
    }
}
