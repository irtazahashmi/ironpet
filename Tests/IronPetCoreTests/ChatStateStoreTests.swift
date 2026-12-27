import XCTest
import IronPetKit
@testable import IronPetCore

final class ChatStateStoreTests: XCTestCase {
    private var dir: URL!
    private var database: Database!
    private var store: ChatStateStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-chat-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        database = try Database(path: dir.appendingPathComponent("ironpet.db"), migrations: ChatStateStore.migrations)
        store = ChatStateStore(database: database)
    }

    override func tearDownWithError() throws {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func testDraftStartsEmptyAndPersistsTextAndAttachments() throws {
        XCTAssertEqual(store.draft(), ChatStateStore.Draft())

        try store.saveDraftText("hello ghost")
        XCTAssertEqual(store.draft(), ChatStateStore.Draft(text: "hello ghost", attachments: []))

        try store.saveDraftAttachments(["/tmp/a.png", "/tmp/b.txt"])
        XCTAssertEqual(store.draft(), ChatStateStore.Draft(text: "hello ghost", attachments: ["/tmp/a.png", "/tmp/b.txt"]))

        try store.saveDraft(text: "", attachments: [])
        XCTAssertEqual(store.draft(), ChatStateStore.Draft())
    }

    func testOpenThreadIsKeptPerAgentAndNilForgetsIt() throws {
        XCTAssertNil(store.openThread(agent: "1"))
        try store.saveOpenThread("thread-a", agent: "1")
        try store.saveOpenThread("thread-b", agent: "2")
        XCTAssertEqual(store.openThread(agent: "1"), "thread-a")
        try store.saveOpenThread("thread-c", agent: "1")
        XCTAssertEqual(store.openThread(agent: "1"), "thread-c")
        XCTAssertEqual(store.openThread(agent: "2"), "thread-b")
        try store.saveOpenThread(nil, agent: "1")
        XCTAssertNil(store.openThread(agent: "1"))
        XCTAssertEqual(store.openThread(agent: "2"), "thread-b")
    }

    func testTwoDatabasesKeepTheirOwnOpenThread() throws {
        let otherDir = dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let other = ChatStateStore(database: try Database(path: otherDir.appendingPathComponent("ironpet.db"), migrations: ChatStateStore.migrations))
        try store.saveOpenThread("first-root", agent: "1")
        try other.saveOpenThread("second-root", agent: "1")
        XCTAssertEqual(store.openThread(agent: "1"), "first-root")
        XCTAssertEqual(other.openThread(agent: "1"), "second-root")
    }

    func testCachedModelsPersistPerAgent() throws {
        XCTAssertEqual(store.cachedModels(for: "claude"), [])

        let claude = [ChatModel(id: "sonnet", name: "Sonnet"), ChatModel(id: "opus", name: "Opus")]
        let codex = [ChatModel(id: "o3", name: "o3")]
        try store.saveCachedModels(claude, for: "claude")
        try store.saveCachedModels(codex, for: "codex")

        XCTAssertEqual(store.cachedModels(for: "claude"), claude)
        XCTAssertEqual(store.cachedModels(for: "codex"), codex)

        try store.removeCachedModels(for: "claude")
        XCTAssertEqual(store.cachedModels(for: "claude"), [])
        XCTAssertEqual(store.cachedModels(for: "codex"), codex)
    }
}
