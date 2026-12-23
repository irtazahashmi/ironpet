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
