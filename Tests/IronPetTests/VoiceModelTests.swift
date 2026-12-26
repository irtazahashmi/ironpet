import XCTest
@testable import IronPet
@testable import IronPetCore

/// The model a turn runs on: a spoken message uses the voice model, a typed one the chat model.
@MainActor
final class VoiceModelTests: XCTestCase {
    private var session: ChatSession!
    private var h: ChatHarness!
    private var turns: [ACPTurn] = []
    private var deliver: [(AgentEvent) -> Void] = []

    /// A models event caches the list in `ChatStateStore`, which would leak into the next test's chat.
    private func clearDefaults() {
        let id = ChatHarness().session.agent.id
        for key in ["cachedModels.\(id)", "chatModel.\(id)", "chatVoiceModel.\(id)"] { UserDefaults.standard.removeObject(forKey: key) }
        try? ChatStateStore.shared?.saveCachedModels([], for: id)
    }

    override func setUp() async throws {
        TestMemory.isolate()
        clearDefaults()
        h = ChatHarness(); session = h.session
        turns = []
        deliver = []
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { [unowned self] turn, onEvent in
            turns.append(turn)
            deliver.append(onEvent)
        }
        session.model = "opus"
        session.voiceModel = "haiku"
    }

    override func tearDown() async throws {
        clearDefaults()
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func finishTurn() async {
        deliver.last?(.finished(error: nil))
        await settle()
    }

    private func speak(_ text: String) { _ = session.submitLocal(text, files: [], reply: nil, spoken: true) }
    private func type(_ text: String) { _ = session.submitLocal(text, files: [], reply: nil) }

    func testSpokenMessageRunsOnTheVoiceModelAndATypedOneOnTheChatModel() async {
        speak("what is on my calendar")
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku"])
        await finishTurn()
        type("now write the plan")
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku", "opus"])
        XCTAssertEqual(Set(turns.map(\.resume)).count, 1, "both turns resume the same agent session")
    }

    func testVoiceNoteAndDictationSentToTheChatRunOnTheVoiceModel() async {
        _ = session.submitLocal("a voice note", files: [], reply: nil, voiceInput: true)
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku"])
    }

    func testAMessageFromAPhoneThatReadsTheReplyAloudRunsOnTheVoiceModel() async {
        session.submit("from the phone, said aloud", from: .ios(device: "phone-1"), readAloud: true)
        await settle()
        await finishTurn()
        session.submit("from the phone, typed", from: .ios(device: "phone-1"))
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku", "opus"])
    }

    func testAPhoneVoiceNoteSentToTheChatRunsOnTheVoiceModelWithoutReadingTheReplyAloud() async {
        session.submit("a voice note from the phone", from: .ios(device: "phone-1"), voiceInput: true)
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku"])
        XCTAssertEqual(turns.item(0)?.prompt.contains("summary"), false, "no spoken summary is asked for")
    }

    func testTheDefaultVoiceModelIsSameAsChat() async {
        session.voiceModel = nil
        speak("hello")
        await settle()
        XCTAssertEqual(turns.map(\.model), ["opus"])
        XCTAssertNil(session.items.compactMap(\.answeredBy).first, "nothing extra is shown when the chat model answered")
    }

    func testChangingTheVoiceModelAppliesToTheNextSpokenTurn() async {
        speak("one")
        await settle()
        await finishTurn()
        session.voiceModel = "sonnet"
        speak("two")
        await settle()
        XCTAssertEqual(turns.map(\.model), ["haiku", "sonnet"])
    }

    func testAQueuedMessageKeepsTheModelOfItsOwnKind() async {
        type("long typed task")
        await settle()
        speak("spoken while it runs")
        XCTAssertEqual(session.queue.count, 1)
        await finishTurn()
        await settle()
        XCTAssertEqual(turns.map(\.model), ["opus", "haiku"], "the queued spoken message runs on the voice model, not on the model of the turn before it")
    }

    func testASpokenMessageDoesNotJoinARunningTurnOnAnotherModel() async {
        type("long typed task")
        await settle()
        speak("quick question")
        await settle()
        XCTAssertEqual(session.queue.count, 1, "it waits for the turn to end, since a running turn cannot change model")
        XCTAssertEqual(turns.count, 1)
    }

    func testAnswersFromTheVoiceModelShowItsNameAndTheChatModelShowsNothing() async {
        speak("hello")
        await settle()
        deliver.last?(.models(current: "opus", [ChatModel(id: "opus", name: "Opus"), ChatModel(id: "haiku", name: "Haiku")]))
        await finishTurn()
        type("and typed")
        await settle()
        let users = session.items.filter { if case .user = $0.kind { return true } else { return false } }
        XCTAssertEqual(users.map(\.answeredBy), ["haiku", nil], "the id stands in until the agent lists its models")
        await finishTurn()
        speak("again")
        await settle()
        XCTAssertEqual(session.items.last { $0.answeredBy != nil }?.answeredBy, "Haiku", "the listed name replaces the id")
    }

    func testTheVoiceModelPickerIsDisabledForAnAgentWithNoModelList() async {
        await h.model.refreshOptions()
        XCTAssertFalse(h.model.canPickVoiceModel, "no model list, so no switch between turns")
        XCTAssertFalse(ChatViewModel.voiceModelUnavailableReason.isEmpty)

        speak("hello")
        await settle()
        deliver.last?(.models(current: "opus", [ChatModel(id: "opus", name: "Opus"), ChatModel(id: "haiku", name: "Haiku")]))
        await settle()
        await h.model.refreshOptions()
        XCTAssertTrue(h.model.canPickVoiceModel)
        XCTAssertEqual(h.model.voiceModelName, "Haiku")
    }

    func testTheVoiceModelNameReadsSameAsChatByDefault() async {
        session.voiceModel = nil
        await h.model.refreshOptions()
        XCTAssertEqual(h.model.voiceModelName, "Same as chat")
    }
}
