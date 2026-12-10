import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// A build from before paging, started on the same data, never sees, empties or deletes a thread saved with paging (#806, S10, S11).
/// `PreviousBuild` is that build's code for the two things that decide it: which files it lists as threads, and the catch-up that logs
/// the delete of a thread whose file is gone.
@MainActor
final class ThreadDowngradeTests: XCTestCase {
    private var dir: URL!
    private var threadsBefore: URL!
    private var database: Database!
    private var files: SyncFiles!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("downgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = dir.appendingPathComponent("threads", isDirectory: true)
        database = try Database(path: nil, migrations: AppMigrations.all)
        files = SyncFiles(database: database)
        SyncFiles.shared = files
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    private func thread(_ id: String = "t1", count: Int = 120, age: TimeInterval = 0) -> ChatThread {
        let items = (0..<count).map { ChatSession.Item(kind: $0 % 2 == 0 ? .user("u\($0)") : .assistant("a\($0)")) }
        return ChatThread(id: id, title: "Chat", workspace: dir.path, updatedAt: Date(timeIntervalSinceNow: -age), items: items, agent: "claude")
    }

    private func writeOldFormat(_ thread: ChatThread) throws {
        try FileManager.default.createDirectory(at: ThreadStore.directory, withIntermediateDirectories: true)
        try ThreadStore.encoder.encode(thread).write(to: ThreadStore.legacyFile(thread.id))
    }

    /// The previous build's thread list: every `.json` file of the folder that decodes as a thread.
    private func previousList() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: ThreadStore.directory, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? ThreadStore.decoder.decode(ChatThread.self, from: $0) }?.id }
    }

    /// The previous build's catch-up, after it logged the files it lists: the delete of each thread whose file is gone.
    private func previousCatchUp() throws {
        files.wait()
        let prefix = SyncFiles.real(ThreadStore.directory.path) + "/"
        let rows = try database.read { try $0.rows("SELECT path FROM sync_files WHERE record_type = ?", [SyncLog.chatThread]) }
        for case let path as String in rows.compactMap(\.first) where path.hasPrefix(prefix) && !FileManager.default.fileExists(atPath: path) {
            files.removed(URL(fileURLWithPath: path))
        }
    }

    /// The files in the thread's folder that the store keeps and never reads.
    private func strays() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: ThreadStore.folder("t1").path).filter { $0.hasPrefix("stray-") }
    }

    private func logged(_ id: String) throws -> SyncedChat? {
        files.wait()
        return files.chat(id)
    }

    private func deletes() throws -> [Change] {
        try database.read { try SyncLog.changes($0) }.filter { $0.op == .delete && $0.recordType == SyncLog.chatThread }
    }

    // MARK: S10

    func testAThreadSavedWithPagingLeavesNoSingleFileForThePreviousBuild() async throws {
        ThreadStore.save(thread())
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("t1").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ThreadStore.file("t1").path))
        XCTAssertEqual(previousList(), [])
        XCTAssertEqual(ThreadStore.all().map(\.id), ["t1"])
    }

    func testAnOldFormatThreadStaysWhereThePreviousBuildListsItUntilTheNewBuildReadsItsItems() async throws {
        try writeOldFormat(thread())
        XCTAssertEqual(ThreadStore.all().map(\.id), ["t1"], "the new build lists it")
        XCTAssertEqual(ThreadStore.header("t1")?.items.count, 120, "a header read does not split it")
        XCTAssertEqual(previousList(), ["t1"])
        XCTAssertEqual(ThreadStore.tail("t1")?.items.count, 50)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("t1").path), "splitting it removes the single file")
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 120)
    }

    // MARK: S11

    func testThePreviousBuildsCatchUpDoesNotDeleteAThreadSavedWithPaging() async throws {
        ThreadStore.save(thread())
        try previousCatchUp()
        XCTAssertEqual(try deletes().count, 0)
        XCTAssertEqual(try logged("t1")?.deleted, false)
        XCTAssertEqual(try logged("t1")?.items.count, 120)
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 120)
    }

    func testSplittingAnOldFormatThreadMovesItsLogRowSoNoDeleteIsLogged() async throws {
        try writeOldFormat(thread())
        files.catchUp(threads: ThreadStore.directory, meetings: dir.appendingPathComponent("meetings"))
        files.wait()
        XCTAssertEqual(try logged("t1")?.items.count, 120)
        XCTAssertNotNil(ThreadStore.tail("t1"))
        try previousCatchUp()
        files.catchUp(threads: ThreadStore.directory, meetings: dir.appendingPathComponent("meetings"))
        files.wait()
        XCTAssertEqual(try deletes().count, 0)
        XCTAssertEqual(try logged("t1")?.deleted, false)
        XCTAssertEqual(try logged("t1")?.items.count, 120)
        let paths = try database.read { try $0.rows("SELECT path FROM sync_files WHERE record_id = ?", ["t1"]) }.compactMap { $0.first as? String }
        XCTAssertEqual(paths.count, 1)
        XCTAssertTrue(paths[0].hasSuffix("/t1.d/header.json"), paths[0])
    }

    /// A downgrade then an upgrade on the same data: the previous build wrote `<id>.json` when sync gave it the thread, and it is a
    /// whole thread. The new build takes it in when it is newer than the header, so what the other build added shows, and removes it.
    func testASingleFileNewerThanTheHeaderIsSplitAgainAndRemoved() async throws {
        let header = thread(age: 100)
        ThreadStore.save(header)
        var newer = thread(count: 120, age: 0)
        newer.items = header.items + [ChatSession.Item(kind: .user("added by the previous build"))]
        try writeOldFormat(newer)
        XCTAssertEqual(ThreadStore.all().map(\.id), ["t1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("t1").path), "listing takes the file in")
        let loaded = try XCTUnwrap(ThreadStore.load("t1"))
        XCTAssertEqual(loaded.items.map(\.id), newer.items.map(\.id))
        XCTAssertEqual(ThreadStore.tail("t1")?.storedCount, 121)
        XCTAssertEqual(try deletes().count, 0)
        files.wait()
        files.catchUp(threads: ThreadStore.directory, meetings: dir.appendingPathComponent("meetings"))
        files.wait()
        XCTAssertEqual(try logged("t1")?.items.count, 121, "the log has the message too")
        XCTAssertEqual(try strays().count, 1)
    }

    func testANewerSingleFileWithFewerMessagesNeverReplacesTheHeader() async throws {
        ThreadStore.save(thread(age: 100))
        try writeOldFormat(thread(count: 100, age: 0))
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 120)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("t1").path))
        XCTAssertEqual(try strays().count, 1, "the file is kept in the folder")
    }

    func testASingleFileOlderThanTheHeaderIsRemovedAndTheHeaderKept() async throws {
        ThreadStore.save(thread(age: 0))
        try writeOldFormat(thread(count: 3, age: 100))
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 120)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("t1").path))
        XCTAssertEqual(try strays().count, 1)
        files.catchUp(threads: ThreadStore.directory, meetings: dir.appendingPathComponent("meetings"))
        files.wait()
        XCTAssertEqual(try deletes().count, 0)
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 120)
    }

    func testDeletingAThreadStillLogsItsDelete() async throws {
        ThreadStore.save(thread())
        files.wait()
        let url = ThreadStore.file("t1")
        ThreadStore.delete("t1")
        files.removed(url)
        XCTAssertEqual(try deletes().count, 1)
        XCTAssertNil(ThreadStore.header("t1"))
    }
}
