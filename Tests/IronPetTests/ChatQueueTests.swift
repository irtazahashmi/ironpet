import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class ChatQueueTests: XCTestCase {
    private var session: ChatSession!
    private var h: ChatHarness!
    /// One entry per turn the session started; `deliver` sends events to that turn.
    private var turns: [ACPTurn] = []
    private var deliver: [(AgentEvent) -> Void] = []

    override func setUp() async throws {
        TestMemory.isolate()
        h = ChatHarness(); session = h.session
        turns = []
        deliver = []
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { [unowned self] turn, onEvent in
            turns.append(turn)
            deliver.append(onEvent)
        }
    }

    /// Lets the Task that starts a turn run.
    private func settle() async { for _ in 0..<5 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func complete(_ index: Int, error: String? = nil) async {
        await settle()
        deliver.at(index)(.finished(error: error))
        await settle()
    }

    private func type(_ text: String) async {
        h.model.input = text
        await h.model.sendNow()
        await settle()
    }

    private var userTexts: [String] {
        session.items.compactMap { if case .user(let text) = $0.kind { text } else { nil } }
    }

    private var assistantTexts: [String] {
        session.items.compactMap { if case .assistant(let text) = $0.kind { text } else { nil } }
    }

    func testMemoryHearsTurnEndsThreadSwitchesAndAutomationAnswers() async {
        let saved = ThreadStore.directory
        ThreadStore.directory = FileManager.default.temporaryDirectory.appendingPathComponent("memory-hooks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ThreadStore.directory); ThreadStore.directory = saved }
        var ended: [String] = [], left: [String] = [], answers: [String] = []
        session.onTurnEnded = { ended.append($0) }
        session.onThreadLeft = { left.append($0) }
        session.onAutomationAnswer = { id, answer in answers.append("\(id): \(answer)") }
        await type("hello")
        let thread = session.threadID ?? "no-thread"
        deliver.at(0)(.session(thread))
        await complete(0)
        XCTAssertEqual(ended, [thread])
        session.submitFromAutomation("check things", automation: "watcher")
        await settle()
        deliver.at(1)(.assistant("All quiet."))
        await complete(1)
        XCTAssertEqual(answers, ["watcher: All quiet."])
        session.newChat()
        XCTAssertEqual(left, [thread])
        session.newChat()
        XCTAssertEqual(left, [thread], "a chat with no thread has nothing to leave")
    }

    func testBackgroundResultAfterTheTurnShowsAsItsOwnReplyAndKeepsTheChatIdle() async {
        await type("start it")
        deliver.at(0)(.assistant("started"))
        await complete(0)
        XCTAssertFalse(session.isRunning)
        session.handleBackground(.assistant("RESULT "))
        session.handleBackground(.assistant("done"))
        XCTAssertEqual(assistantTexts, ["started", "RESULT done"])
        XCTAssertFalse(session.isRunning)
        await type("next")
        XCTAssertEqual(turns.count, 2, "a new message starts at once instead of queueing")
        XCTAssertTrue(session.queue.isEmpty)
    }

    private var itemKinds: [String] {
        session.items.map {
            switch $0.kind {
            case .assistant(let text): "assistant:\(text)"
            case .tool(let summary, _): "tool:\(summary)"
            default: "other"
            }
        }
    }

    func testSubagentToolCallsDoNotSplitTheReply() async {
        await type("go")
        deliver.at(0)(.assistant("an offer to start "))
        deliver.at(0)(.toolStarted(id: "agent", summary: "Research"))
        deliver.at(0)(.assistant("then "))
        deliver.at(0)(.subagentTool(parent: "agent", id: "s1", summary: "Ran `ls`", ok: nil))
        deliver.at(0)(.assistant("recording."))
        deliver.at(0)(.subagentTool(parent: "agent", id: "s1", summary: "Ran `ls`", ok: true))
        XCTAssertEqual(itemKinds.dropFirst(), ["assistant:an offer to start ", "tool:Research · 1 tool call", "assistant:then recording."])
    }

    func testSubagentCallBetweenTextChunksKeepsOneMessage() async {
        await type("go")
        deliver.at(0)(.toolStarted(id: "agent", summary: "Research"))
        deliver.at(0)(.assistant("an offer to start "))
        deliver.at(0)(.subagentTool(parent: "agent", id: "s1", summary: "Ran `ls`", ok: nil))
        deliver.at(0)(.assistant("recording."))
        XCTAssertEqual(assistantTexts, ["an offer to start recording."])
    }

    func testMainAgentToolStillSplitsTheReplyInline() async {
        await type("go")
        deliver.at(0)(.assistant("before "))
        deliver.at(0)(.toolStarted(id: "t", summary: "Ran `ls`"))
        deliver.at(0)(.assistant("after"))
        XCTAssertEqual(itemKinds.dropFirst(), ["assistant:before ", "tool:Ran `ls`", "assistant:after"])
    }

    func testSubagentCallAfterTheTurnUpdatesItsParentRow() async {
        await type("go")
        deliver.at(0)(.toolStarted(id: "agent", summary: "Research"))
        await complete(0)
        session.handleBackground(.subagentTool(parent: "agent", id: "s1", summary: "Ran `ls`", ok: nil))
        session.handleBackground(.subagentTool(parent: "agent", id: "s2", summary: "Read a.txt", ok: nil))
        XCTAssertEqual(itemKinds.dropFirst(), ["tool:Research · 2 tool calls"])
        XCTAssertFalse(session.isRunning)
    }

    func testBackgroundUpdateDuringTheNextTurnIsKept() async {
        await type("one")
        session.handleBackground(.assistant("late result"))
        XCTAssertEqual(assistantTexts, ["late result"])
    }

    func testS1QueuesWhileRunning() async {
        await type("first")
        await type("a")
        await type("b")
        XCTAssertEqual(session.queue.map(\.text), ["a", "b"])
        XCTAssertEqual(h.model.input, "")
        XCTAssertEqual(turns.count, 1)
    }

    func testS2SendsQueuedOneAfterAnother() async {
        await type("first")
        await type("a")
        await type("b")
        await complete(0)
        XCTAssertEqual(turns.map(\.prompt), ["first", "a"])
        XCTAssertEqual(userTexts, ["first", "a"])
        XCTAssertEqual(session.queue.map(\.text), ["b"])
        await complete(1)
        XCTAssertEqual(userTexts, ["first", "a", "b"])
        await complete(2)
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(session.state, .done)
        XCTAssertEqual(turns.count, 3)
    }

    func testS3StopRestoresQueueToInput() async {
        await type("first")
        await type("a")
        await type("b")
        h.model.input = "draft"
        session.stop()
        await settle()
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(h.model.input, "draft\n\na\n\nb")
        XCTAssertEqual(turns.count, 1)
    }

    func testS3FailureRestoresQueueToInput() async {
        await type("first")
        await type("a")
        await type("b")
        await complete(0, error: "boom")
        XCTAssertEqual(turns.count, 1)
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(h.model.input, "a\n\nb")
        XCTAssertEqual(session.state, .failed)
    }

    func testS4AttachmentsStayWithTheirMessage() async {
        let shot = URL(fileURLWithPath: "/tmp/shot-a.png")
        let later = URL(fileURLWithPath: "/tmp/shot-b.png")
        await type("first")
        h.model.attach(shot)
        await type("a")
        h.model.attach(later)
        await type("b")
        XCTAssertEqual(session.queue.map(\.attachments), [[shot], [later]])
        XCTAssertTrue(h.model.attachments.isEmpty)
        await complete(0)
        XCTAssertEqual(turns[1].images + turns[1].files, [shot])
        await complete(1)
        XCTAssertEqual(turns[2].images + turns[2].files, [later])
    }

    func testS5RemoveQueued() async {
        await type("first")
        await type("a")
        await type("b")
        session.removeQueued(session.queue[0].id)
        XCTAssertEqual(session.queue.map(\.text), ["b"])
        await complete(0)
        XCTAssertEqual(turns.map(\.prompt), ["first", "b"])
        await complete(1)
        XCTAssertEqual(turns.count, 2)
    }

    func testS6SendsImmediatelyWhenIdle() async {
        await type("hello")
        XCTAssertTrue(session.queue.isEmpty)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(userTexts, ["hello"])
        XCTAssertEqual(h.model.input, "")
    }

    // MARK: Client ids

    private let clientA = "3f2b8c1e-5a4d-4e6f-9b7a-1c2d3e4f5a6b"
    private func phone(_ ref: String = "phone-1") -> ChatOrigin { ChatOrigin(client: "ios", ref: ref, device: ref) }

    func testARepeatOfAQueuedMessageIsDroppedAndTheAgentGetsItOnce() async {
        let api = APITestSupport.makeAPI(chat: session)
        await type("first")
        let request = SendChatRequest(text: "from the phone", origin: phone(), clientID: clientA)
        let first = try? await api.chat.send(request)
        let again = try? await api.chat.send(SendChatRequest(text: "from the phone", origin: phone("watch"), clientID: clientA.uppercased()))
        XCTAssertEqual(first?.outcome, .queued)
        XCTAssertEqual(again?.outcome, .queued)
        XCTAssertEqual(session.queue.count, 1)
        await complete(0)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(userTexts.filter { $0 == "from the phone" }.count, 1)
    }

    func testARepeatOfAMessageThatAlreadyRanStartsNothing() async {
        let api = APITestSupport.makeAPI(chat: session)
        var events = 0
        session.onTurn = { _, _ in events += 1 }
        _ = try? await api.chat.send(SendChatRequest(text: "run it", origin: phone(), clientID: clientA))
        await complete(0)
        let before = (turns.count, session.items.count, events)
        let again = try? await api.chat.send(SendChatRequest(text: "run it", origin: phone(), clientID: clientA))
        await settle()
        XCTAssertEqual(again?.outcome, .sent)
        XCTAssertEqual(turns.count, before.0)
        XCTAssertEqual(session.items.count, before.1)
        XCTAssertEqual(events, before.2)
    }

    func testMessagesWithoutAClientIdOrWithDifferentOnesAllRun() async {
        session.submit("same", from: phone())
        await complete(0)
        session.submit("same", from: phone())
        await complete(1)
        session.submit("same", from: phone(), clientID: clientA)
        await complete(2)
        session.submit("same", from: phone(), clientID: UUID().uuidString)
        await complete(3)
        _ = session.submitLocal("typed", files: [], reply: nil)
        await complete(4)
        _ = session.submitLocal("typed", files: [], reply: nil)
        await settle()
        XCTAssertEqual(turns.count, 6)
        XCTAssertEqual(userTexts.filter { $0 == "same" }.count, 4)
    }
}
