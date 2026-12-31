import XCTest
import IronPetKit
@testable import IronPetCore

/// A session given a `ChatStateStore` keeps its open thread there, not in `UserDefaults`, so the host reopens its chat after a restart (#1269).
@MainActor
final class ChatOpenThreadTests: XCTestCase {
    private var root: URL!
    private var database: Database!
    private var store: ChatStateStore!
    private var previousDB: Database?
    private var previousDir: URL!
    private var previousDefault: Any?

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-open-thread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = Database.open(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        store = ChatStateStore(database: database)
        previousDB = ThreadStore.database
        previousDir = ThreadStore.directory
        previousDefault = UserDefaults.standard.object(forKey: "chatThread")
        UserDefaults.standard.removeObject(forKey: "chatThread")
        ThreadStore.database = database
        ThreadStore.directory = root.appendingPathComponent("threads")
    }

    override func tearDown() async throws {
        ThreadStore.database = previousDB
        ThreadStore.directory = previousDir
        if let previousDefault { UserDefaults.standard.set(previousDefault, forKey: "chatThread") } else { UserDefaults.standard.removeObject(forKey: "chatThread") }
        SyncFiles.shared = nil
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func thread(_ id: String, agentId: String? = nil) -> ChatThread {
        let items = [ChatSession.Item(kind: .user("question \(id)")), ChatSession.Item(kind: .assistant("answer \(id)"))]
        return ChatThread(id: id, title: "Title \(id)", workspace: root.path, updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                          items: items, agent: "claude", session: nil, agentId: agentId)
    }

    func testAFreshStoreRestoresNothing() async throws {
        let chat = ChatSession(restore: false, openThreads: store)
        XCTAssertNil(chat.threadID)
        XCTAssertTrue(chat.items.isEmpty)
    }

    func testANewSessionOnTheSameStoreReopensTheThreadWithoutWritingUserDefaults() async throws {
        ThreadStore.save(thread("chat-1"))
        let first = ChatSession(restore: false, openThreads: store)
        first.open(thread("chat-1"))
        XCTAssertEqual(store.openThread(agent: AgentOwner.defaultID), "chat-1")

        let second = ChatSession(restore: false, openThreads: store)
        XCTAssertEqual(second.threadID, "chat-1")
        XCTAssertEqual(second.items.count, 2)
        XCTAssertNil(UserDefaults.standard.string(forKey: "chatThread"))
    }

    func testNewChatForgetsTheOpenThread() async throws {
        ThreadStore.save(thread("chat-1"))
        let chat = ChatSession(restore: false, openThreads: store)
        chat.open(thread("chat-1"))
        chat.newChat()
        XCTAssertNil(store.openThread(agent: AgentOwner.defaultID))
        XCTAssertNil(ChatSession(restore: false, openThreads: store).threadID)
    }

    func testAnotherAgentsSessionKeepsItsOwnThread() async throws {
        ThreadStore.save(thread("agent-one-chat"))
        ThreadStore.save(thread("agent-two-chat", agentId: "agent-2"))
        let one = ChatSession(restore: false, openThreads: store)
        let two = ChatSession(restore: false, agentID: "agent-2", openThreads: store)
        one.open(thread("agent-one-chat"))
        two.open(thread("agent-two-chat", agentId: "agent-2"))
        XCTAssertEqual(store.openThread(agent: AgentOwner.defaultID), "agent-one-chat")
        XCTAssertEqual(store.openThread(agent: "agent-2"), "agent-two-chat")

        // A restart: new sessions on the same store.
        let oneAgain = ChatSession(restore: false, openThreads: store)
        let twoAgain = ChatSession(restore: false, agentID: "agent-2", openThreads: store)
        XCTAssertEqual(oneAgain.threadID, "agent-one-chat")
        XCTAssertEqual(twoAgain.threadID, "agent-two-chat")
        XCTAssertEqual(twoAgain.items.count, 2)
        XCTAssertEqual(twoAgain.history.map(\.id), ["agent-two-chat"])
    }

    // MARK: A chat whose agent never started a session (#1380)

    private final class Resumes: @unchecked Sendable { var values: [String?] = [] }

    private func wait(until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(5)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func failingChat(_ resumes: Resumes) -> ChatSession {
        let chat = ChatSession(restore: false, openThreads: store)
        chat.workspace = root
        chat.turnRunner = { turn, emit in
            resumes.values.append(turn.resume)
            emit(.finished(error: "cursor-agent was not found"))
        }
        return chat
    }

    func testAMessageIsSavedWhenTheAgentNeverStartsASession() async throws {
        let chat = failingChat(Resumes())
        XCTAssertEqual(chat.submitLocal("hello", files: [], reply: nil), .sent)
        try await wait { chat.state == .failed }
        chat.threadSaver.flush()

        let id = try XCTUnwrap(store.openThread(agent: AgentOwner.defaultID))
        XCTAssertEqual(id, chat.threadID)
        XCTAssertEqual(id, id.lowercased())
        let saved = try XCTUnwrap(ThreadStore.tail(id))
        XCTAssertEqual(saved.items.map(\.kind), [.user("hello"), .error("cursor-agent was not found")])
        XCTAssertEqual(saved.activeSession, nil)

        let restarted = ChatSession(restore: false, openThreads: store)
        XCTAssertEqual(restarted.items.map(\.kind), [.user("hello"), .error("cursor-agent was not found")])
    }

    func testARestoredChatWithoutASessionAsksForANewOneAndRecordsIt() async throws {
        let first = failingChat(Resumes())
        _ = first.submitLocal("hello", files: [], reply: nil)
        try await wait { first.state == .failed }
        first.threadSaver.flush()
        let minted = try XCTUnwrap(first.threadID)

        let resumes = Resumes()
        let second = ChatSession(restore: false, openThreads: store)
        second.workspace = root
        second.turnRunner = { turn, emit in
            resumes.values.append(turn.resume)
            emit(.session("agent-session-1"))
            emit(.finished(error: nil))
        }
        XCTAssertEqual(second.threadID, minted)
        XCTAssertEqual(second.submitLocal("again", files: [], reply: nil), .sent)
        try await wait { second.state == .done }
        second.threadSaver.flush()

        XCTAssertEqual(resumes.values.count, 1)
        XCTAssertNil(resumes.values[0] ?? nil)
        XCTAssertEqual(second.threadID, minted)
        let saved = try XCTUnwrap(ThreadStore.tail(minted))
        XCTAssertEqual(saved.session, "agent-session-1")
        XCTAssertEqual(saved.activeSession, "agent-session-1")
    }
}
