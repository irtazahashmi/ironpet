import XCTest
import IronPetKit
@testable import IronPetCore

/// Verifies `ThreadStore` when backed by `chat_threads` and `chat_thread_items` in `ironpet.db` (#1148 PR 3).
final class ThreadStoreDatabaseTests: XCTestCase {
    private var root: URL!
    private var db: Database!
    private var previousDB: Database?
    private var previousDir: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-thread-db-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        db = Database.open(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        previousDB = ThreadStore.database
        previousDir = ThreadStore.directory
        ThreadStore.database = db
        ThreadStore.directory = root.appendingPathComponent("threads")
    }

    override func tearDown() {
        ThreadStore.database = previousDB
        ThreadStore.directory = previousDir
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeItems(_ count: Int, prefix: String = "m") -> [ChatSession.Item] {
        (0..<count).map { ChatSession.Item(kind: $0 % 2 == 0 ? .user("\(prefix)\($0)") : .assistant("\(prefix)\($0)")) }
    }

    private func makeThread(_ id: String = "t1", items: [ChatSession.Item], updatedAt: Date = Date(), automation: String? = nil, voice: Bool? = nil) -> ChatThread {
        ChatThread(id: id, title: "Title \(id)", workspace: root.path, updatedAt: updatedAt, items: items, agent: "claude", automation: automation, voice: voice)
    }

    func testSaveLoadTailPageAndWindowUpdatesWriteNoFiles() throws {
        let all = makeItems(120)
        ThreadStore.save(makeThread("t1", items: all))

        // Zero files written to threads/
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.directory.path))

        let header = try XCTUnwrap(ThreadStore.header("t1"))
        XCTAssertEqual(header.storedCount, 120)
        XCTAssertTrue(header.items.isEmpty)

        // Tail returns newest page without decoding older items
        let beforeDecode = ThreadStore.itemDecodeCount
        let tail = try XCTUnwrap(ThreadStore.tail("t1", limit: 30))
        XCTAssertEqual(tail.items.map(\.id), all.suffix(30).map(\.id))
        XCTAssertEqual(tail.windowStart, 90)
        XCTAssertEqual(ThreadStore.itemDecodeCount - beforeDecode, 30)

        // Window save preserves items before windowStart
        var updated = tail
        let extra = ChatSession.Item(kind: .user("brand new"))
        updated.items.append(extra)
        ThreadStore.save(updated)

        let full = try XCTUnwrap(ThreadStore.load("t1"))
        XCTAssertEqual(full.items.count, 121)
        XCTAssertEqual(full.items.prefix(90).map(\.id), all.prefix(90).map(\.id))
        XCTAssertEqual(full.items.last?.id, extra.id)

        // Paging backwards reaches every item once in order
        var collected: [ChatSession.Item] = []
        var before: UUID?
        while true {
            let p = try XCTUnwrap(ThreadStore.page("t1", before: before, limit: 40))
            collected = p.items + collected
            guard p.hasMore, let first = p.items.first else { break }
            before = first.id
        }
        XCTAssertEqual(collected.map(\.id), full.items.map(\.id))

        // Position, items slice, search, forEach
        XCTAssertEqual(ThreadStore.position(of: all[42].id, in: "t1"), 42)
        XCTAssertNil(ThreadStore.position(of: UUID(), in: "t1"))
        XCTAssertEqual(ThreadStore.items("t1", from: 10, to: 15)?.map(\.id), Array(all[10..<15]).map(\.id))
        XCTAssertEqual(ThreadStore.search("t1") { $0.id == extra.id }, [extra.id])

        var visited = 0
        ThreadStore.forEach("t1") { _ in visited += 1 }
        XCTAssertEqual(visited, 121)

        // Shortening drops trailing items
        var shorter = makeThread("t1", items: Array(all.prefix(5)))
        shorter.windowStart = 0
        ThreadStore.save(shorter)
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 5)

        // Delete removes header and items
        ThreadStore.delete("t1")
        XCTAssertNil(ThreadStore.header("t1"))
        XCTAssertNil(ThreadStore.load("t1"))
    }

    func testRecentVoiceLatestAndPrune() {
        let now = Date()
        ThreadStore.save(makeThread("u1", items: makeItems(2), updatedAt: now))
        ThreadStore.save(makeThread("v1", items: makeItems(2), updatedAt: now.addingTimeInterval(-10), voice: true))
        ThreadStore.save(makeThread("a1", items: makeItems(2), updatedAt: now.addingTimeInterval(-20), automation: "auto1"))
        ThreadStore.save(makeThread("a2", items: makeItems(2), updatedAt: now.addingTimeInterval(-30), automation: "auto1"))
        ThreadStore.save(makeThread("a3", items: makeItems(2), updatedAt: now.addingTimeInterval(-40), automation: "auto1"))

        XCTAssertEqual(ThreadStore.all().map(\.id), ["u1", "v1", "a1", "a2", "a3"])
        XCTAssertEqual(ThreadStore.voice().map(\.id), ["v1"])
        XCTAssertEqual(ThreadStore.latest(automation: "auto1")?.id, "a1")

        ThreadStore.prune(automation: "auto1", keep: 1)
        XCTAssertEqual(ThreadStore.all().map(\.id), ["u1", "v1", "a1"])
    }

    func testSyncFilesLogsAndDeletesDBBackedThreads() throws {
        XCTAssertNotNil(NodeIdentity.nodeID(in: db))
        let sync = SyncFiles(database: db)
        SyncFiles.shared = sync

        ThreadStore.save(makeThread("sync-1", items: makeItems(3)))

        let synced = try db.read { try SyncLog.chat($0, "sync-1") }
        XCTAssertEqual(synced?.deleted, false)
        XCTAssertEqual(synced?.items.count, 3)

        ThreadStore.delete("sync-1")
        ThreadStore.logRemoval("sync-1", in: sync)

        let deleted = try db.read { try SyncLog.chat($0, "sync-1") }
        XCTAssertEqual(deleted?.deleted, true)
    }
}
