import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// A dictated or voice-mode message reaches the agent marked as spoken, and only chat sessions are told about the word list (#980).
@MainActor
final class WordListChatTests: XCTestCase {
    override func setUp() async throws { TestMemory.isolate() }

    /// The turn the chat starts for `send`, on a fresh session.
    private func firstTurn(_ send: (ChatSession) -> Void) async -> ACPTurn? {
        let session = ChatHarness().session
        var turns: [ACPTurn] = []
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { turn, _ in turns.append(turn) }
        send(session)
        for _ in 0..<50 where turns.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        return turns.first
    }

    private func turn(_ send: (ChatSession) -> Void) async throws -> ACPTurn {
        let started = await firstTurn(send)
        return try XCTUnwrap(started)
    }

    // S5
    func testATypedMessageHasNoMarker() async throws {
        let turn = try await turn { _ = $0.submitLocal("typed text", files: [], reply: nil) }
        XCTAssertFalse(turn.prompt.contains(WordListAgent.spokenMarker), turn.prompt)
    }

    func testDictatedAndVoiceModeMessagesOnTheMacCarryTheMarker() async throws {
        let dictated = try await turn { _ = $0.submitLocal("dictated", files: [], reply: nil, voiceInput: true) }
        XCTAssertTrue(dictated.prompt.contains(WordListAgent.spokenMarker), dictated.prompt)
        let spoken = try await turn { _ = $0.submitLocal("said aloud", files: [], reply: nil, spoken: true) }
        XCTAssertTrue(spoken.prompt.contains(WordListAgent.spokenMarker), spoken.prompt)
    }

    func testPhoneMessagesCarryTheMarkerOnlyWhenSpoken() async throws {
        let voiceMode = try await turn { $0.submit("from the phone, said aloud", from: .ios(device: "phone-1"), readAloud: true) }
        XCTAssertTrue(voiceMode.prompt.contains(WordListAgent.spokenMarker), voiceMode.prompt)
        let voiceNote = try await turn { $0.submit("a voice note from the phone", from: .ios(device: "phone-1"), voiceInput: true) }
        XCTAssertTrue(voiceNote.prompt.contains(WordListAgent.spokenMarker), voiceNote.prompt)
        let typed = try await turn { $0.submit("typed on the phone", from: .ios(device: "phone-1")) }
        XCTAssertFalse(typed.prompt.contains(WordListAgent.spokenMarker), typed.prompt)
    }

    func testTheMarkerIsNotInTheChatTranscript() async throws {
        let session = ChatHarness().session
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { _, _ in }
        _ = session.submitLocal("dictated", files: [], reply: nil, voiceInput: true)
        let users = session.items.compactMap { item -> String? in if case .user(let text) = item.kind { text } else { nil } }
        XCTAssertEqual(users, ["dictated"])
    }

    // S6
    func testANewChatSessionsFirstTurnHasTheWordListText() async throws {
        let turn = try await turn { _ = $0.submitLocal("hello", files: [], reply: nil) }
        XCTAssertTrue(turn.preamble?.contains(WordListAgent.instructions) == true)
    }

    // The chat widget rule (#1237) goes where the word list text goes.
    func testANewChatSessionsFirstTurnHasTheChatWidgetRuleOnce() async throws {
        let turn = try await turn { _ = $0.submitLocal("hello", files: [], reply: nil) }
        let preamble = try XCTUnwrap(turn.preamble)
        XCTAssertEqual(preamble.components(separatedBy: ChatWidgetAgent.rule).count - 1, 1)
    }

    func testAJobsPreambleHasNoChatWidgetRule() {
        let job = Job(id: "job-1", title: "Fix", prompt: "Fix it", folder: FileManager.default.temporaryDirectory.path, agent: "claude", created: Date())
        let service = JobService(database: Database.open(path: nil, migrations: AppMigrations.all).database)
        XCTAssertFalse(service.preamble(job).contains(ChatWidgetAgent.rule))
        XCTAssertFalse(service.preamble(job).contains("chat_widget_guide"))
    }

    func testAJobsPreambleHasNoWordListText() {
        let job = Job(id: "job-1", title: "Fix", prompt: "Fix it", folder: FileManager.default.temporaryDirectory.path, agent: "claude", created: Date())
        let service = JobService(database: Database.open(path: nil, migrations: AppMigrations.all).database)
        XCTAssertFalse(service.preamble(job).contains("word_list_add"))
    }
}

/// An automation's own session starts without the word list text.
final class WordListAutomationTests: AutomationTestCase {
    func testAnAutomationSessionsFirstTurnHasNoWordListText() async throws {
        var turns: [ACPTurn] = []
        let automation = Automation(id: "mail", name: "Check mail", trigger: .init(type: "interval", minutes: 60, clock: "wall"),
                                    action: .init(type: "prompt", prompt: "Check the mail", agent: "cursor", session: "new"))
        _ = await AutomationSession.run(automation, prompt: "Check the mail", workspace: dir.appendingPathComponent("ws"), spawner: UnsupportedProcessSpawner(),
                                        turnRunner: { turn, emit in
            turns.append(turn)
            emit(.session("s1"))
            emit(.assistant("Done."))
            emit(.finished(error: nil))
        }, now: Date())
        XCTAssertEqual(turns.count, 1)
        XCTAssertFalse(turns.first?.preamble?.contains("word_list_add") == true)
        XCTAssertFalse(turns.first?.prompt.contains("word_list_add") == true)
        XCTAssertFalse(turns.first?.preamble?.contains(ChatWidgetAgent.rule) == true, "S1: an automation session has no chat widget rule")
        XCTAssertFalse(turns.first?.prompt.contains(ChatWidgetAgent.rule) == true)
    }
}
