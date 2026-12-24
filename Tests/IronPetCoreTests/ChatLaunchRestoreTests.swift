import XCTest
import IronPetKit
@testable import IronPetCore

/// The Mac app builds its chat before `ThreadStore.database` is set. These tests cover the deferred restore (#1201).
@MainActor
final class ChatLaunchRestoreTests: XCTestCase {
    private var root: URL!
    private var database: Database!
    private var previousDB: Database?
    private var previousDir: URL!
    private let keys = ["chatThread", "chatThread.agent-2"]
    private var previousKeys: [String: Any?] = [:]

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-launch-restore-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = Database.open(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        previousDB = ThreadStore.database
        previousDir = ThreadStore.directory
        for key in keys { previousKeys[key] = UserDefaults.standard.object(forKey: key) }
        ThreadStore.database = nil
        ThreadStore.directory = root.appendingPathComponent("threads")
    }

    override func tearDown() async throws {
        ThreadStore.database = previousDB
        ThreadStore.directory = previousDir
        for key in keys {
            if let value = previousKeys[key] ?? nil { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        SyncFiles.shared = nil
        database = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func thread(_ id: String, session: String? = nil, agentId: String? = nil, at seconds: TimeInterval) -> ChatThread {
        let items = [ChatSession.Item(kind: .user("question \(id)")), ChatSession.Item(kind: .assistant("answer \(id)"))]
        return ChatThread(id: id, title: "Title \(id)", workspace: root.path, updatedAt: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                          items: items, agent: "claude", session: session, agentId: agentId)
    }

    func testSecondLaunchRestoresLastChatAndHistoryOnceTheDatabaseIsSet() async throws {
        ThreadStore.database = database
        ThreadStore.save(thread("old", at: 0))
        ThreadStore.save(thread("last", session: "agent-session-1", at: 10))
        UserDefaults.standard.set("last", forKey: "chatThread")

        // Launch: the chat is built before the database is set.
        ThreadStore.database = nil
        let chat = ChatSession(loadsThreads: false)
        XCTAssertNil(chat.threadID)
        XCTAssertTrue(chat.history.isEmpty)

        ThreadStore.database = database
        chat.loadThreadsAfterLaunch()

        XCTAssertEqual(chat.threadID, "last")
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(chat.agentSessionID, "agent-session-1")
        XCTAssertEqual(Set(chat.history.map(\.id)), ["old", "last"])

        // A second call changes nothing, even after the user moved on.
        UserDefaults.standard.set("old", forKey: "chatThread")
        chat.loadThreadsAfterLaunch()
        XCTAssertEqual(chat.threadID, "last")
    }

    func testImmediateRestoreStillWorksByDefault() async throws {
        ThreadStore.database = database
        ThreadStore.save(thread("last", at: 10))
        UserDefaults.standard.set("last", forKey: "chatThread")
        let chat = ChatSession()
        XCTAssertEqual(chat.threadID, "last")
        XCTAssertEqual(chat.history.map(\.id), ["last"])
    }

    func testOtherAgentChatRestoresFromItsOwnKey() async throws {
        ThreadStore.database = database
        ThreadStore.save(thread("agent-two-chat", agentId: "agent-2", at: 10))
        UserDefaults.standard.set("agent-two-chat", forKey: "chatThread.agent-2")
        ThreadStore.database = nil
        let chat = ChatSession(loadsThreads: false, agentID: "agent-2")
        ThreadStore.database = database
        chat.loadThreadsAfterLaunch()
        XCTAssertEqual(chat.threadID, "agent-two-chat")
        XCTAssertEqual(chat.history.map(\.id), ["agent-two-chat"])
    }

    func testLegacyFilesMigratedOnFirstLaunchRestoreFromTheDatabase() async throws {
        let fm = FileManager.default
        let threadsDir = root.appendingPathComponent("threads", isDirectory: true)
        try fm.createDirectory(at: threadsDir, withIntermediateDirectories: true)
        let legacy = thread("legacy-1", session: "legacy-session", at: 5)
        try ThreadStore.encoder.encode(legacy).write(to: ThreadStore.legacyFile("legacy-1"))
        UserDefaults.standard.set("legacy-1", forKey: "chatThread")

        let chat = ChatSession(loadsThreads: false)
        let defaults = makeTestDefaults("launch-restore").defaults
        let report = StorageMigration.run(root: root, appSupport: nil, defaults: defaults, database: database,
                                          chatState: ChatStateStore(database: database), writingStyle: WritingStyleStore(database: database))
        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.migratedThreads, 1)

        ThreadStore.database = database
        chat.loadThreadsAfterLaunch()
        XCTAssertEqual(chat.threadID, "legacy-1")
        XCTAssertEqual(chat.agentSessionID, "legacy-session")
        XCTAssertEqual(chat.history.map(\.id), ["legacy-1"])
    }
}
