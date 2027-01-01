import XCTest
@testable import IronPetKit

/// The phone cache's database: its node id and the change log its stores write.
final class PhoneCacheDatabaseTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func agent(_ database: PhoneCacheDatabase) throws -> String { "\(try XCTUnwrap(database.nodeID))/agent_default" }

    // MARK: Node id

    func testAFreshInstallHasANodeIDInTheMacsFormatThatSurvivesARelaunch() throws {
        let first = PhoneCacheDatabase(directory: directory)
        let node = try XCTUnwrap(first.nodeID)
        XCTAssertNotNil(node.range(of: "^node_[0-9a-f]{16}$", options: .regularExpression), node)
        let mac = try Database(path: nil, migrations: NodeIdentity.migrations)
        XCTAssertEqual(NodeIdentity.nodeID(in: mac)?.count, node.count, "the Mac's node id has the same shape")
        XCTAssertEqual(PhoneCacheDatabase(directory: directory).nodeID, node)
    }

    // MARK: Chats

    func testEachLineIsOneAppendOnTheThreadWithThePhonesNodeAndAgent() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedChatStore(database: database)
        let user = StoredChatMessage(role: .user, text: "Plan my week")
        var reply = StoredChatMessage(role: .assistant, text: "")
        // The turn starts: the user's line and an empty reply row.
        store.save(StoredConversation(id: "c1", messages: [user, reply]))
        reply.text = "Here is a plan."
        store.save(StoredConversation(id: "c1", messages: [user, reply]))
        store.save(StoredConversation(id: "c1", messages: [user, reply]))

        let changes = try database.changes()
        let appends = changes.filter { $0.op == .append }
        XCTAssertEqual(appends.map(\.entry), [user.id, reply.id], "each line once; the empty reply row is not logged")
        XCTAssertTrue(appends.allSatisfy { $0.recordType == "chat_thread" && $0.recordID == "c1" && $0.field == "items" })
        let node = try XCTUnwrap(database.nodeID)
        XCTAssertTrue(changes.allSatisfy { $0.nodeID == node })
        XCTAssertTrue(try changes.filter { $0.recordType == "chat_thread" }.allSatisfy { $0.agentID == (try agent(database)) })
        XCTAssertEqual(appends[0].value, #"{"id":"\#(user.id)","kind":{"user":{"_0":"Plan my week"}}}"#, "the Mac's chat item shape")
        XCTAssertEqual(changes.filter { $0.op == .set && $0.recordType == "chat_thread" }.map(\.field).sorted(), ["agent_id", "owner", "title"])
        XCTAssertEqual(changes.filter { $0.recordType == SyncLog.chatCurrent }.map(\.value), ["\"c1\""], "the open chat, logged once")
    }

    func testAReplyThatGrewIsAppendedAgainUnderTheSameID() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedChatStore(database: database)
        let user = StoredChatMessage(role: .user, text: "Hi")
        var reply = StoredChatMessage(role: .assistant, text: "Hel")
        store.save(StoredConversation(id: "c1", messages: [user, reply]))
        reply.text = "Hello there"
        store.save(StoredConversation(id: "c1", messages: [user, reply]))
        let appends = try database.changes().filter { $0.entry == reply.id }
        XCTAssertEqual(appends.count, 2)
        XCTAssertTrue(appends[1].value.contains("Hello there"))
    }

    func testDeletingAConversationLogsATombstone() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedChatStore(database: database)
        store.save(StoredConversation(id: "c1", messages: [.init(role: .user, text: "one")]))
        store.delete(id: "c1")
        try assertDeleted(database, "chat_thread", "c1")
    }

    // MARK: Memory and inbox

    func testRemovingAPageOrAnItemLogsADeleteWithATombstone() async throws {
        let database = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: database)
        let page = memory.write(title: "Anna", body: "Leads Oslo.")
        try memory.delete(id: page)
        try assertDeleted(database, "memory_entity", page)

        let inbox = CachedInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", due: "2026-12-07"))
        try await inbox.deliver(QueuedInboxItem(id: "phone-2", title: "Book a room"))
        let fields = try database.changes().filter { $0.recordID == "phone-1" }.map(\.field)
        XCTAssertEqual(fields, ["title", "due", "notes"])
        try await inbox.remove(id: "phone-1", note: nil)
        try assertDeleted(database, "inbox_item", "phone-1")
        try await inbox.markDone(id: "phone-2")
        try assertDeleted(database, "inbox_item", "phone-2")
        let left = try await inbox.items()
        XCTAssertTrue(left.isEmpty)
    }

    private func assertDeleted(_ database: PhoneCacheDatabase, _ type: String, _ id: String, line: UInt = #line) throws {
        let changes = try database.changes().filter { $0.recordType == type && $0.recordID == id }
        let delete = try XCTUnwrap(changes.last, line: line)
        XCTAssertEqual(delete.op, .delete, line: line)
        XCTAssertEqual(delete.field, "", line: line)
        XCTAssertEqual(delete.agentID, try agent(database), line: line)
        let tombstone = try database.database.read { try SyncLog.version($0, type, id, "") }
        XCTAssertEqual(tombstone, delete.version, line: line)
        XCTAssertTrue(changes.dropLast().allSatisfy { $0.version < delete.version }, "the tombstone is above every field", line: line)
    }

    // MARK: Meetings

    func testAMeetingsTranscriptAndSummaryAreTextFieldsAndTheVoicesAreNotLogged() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        var meeting = CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                   lines: [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Ship it on Friday.")],
                                   speakers: [.init(id: 1, seconds: 30, centroid: [0.123456, 0.654321])])
        store.save(meeting)
        meeting.summary = "Ship on Friday."
        store.save(meeting)

        let changes = try database.changes()
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        XCTAssertTrue(changes.allSatisfy { $0.recordType == "meeting" && $0.recordID == ref && $0.op == .set })
        XCTAssertEqual(changes.map(\.field), ["recorder", "started_at", "duration", "title", "transcript", "summary", "processed_by", "summary"])
        XCTAssertEqual(changes.first?.value, SyncLog.json(try XCTUnwrap(database.nodeID)), "the recording device is this phone")
        XCTAssertEqual(changes.first { $0.field == "transcript" }?.value, SyncLog.json(meeting.transcript))
        XCTAssertEqual(changes.last?.value, #""Ship on Friday.""#)
        XCTAssertFalse(changes.contains { $0.value.contains("0.123456") }, "a voice is never logged")
    }

    func testNamingASpeakerLogsTheNewTranscript() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        store.save(CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Hello.")],
                                speakers: [.init(id: 1, seconds: 30, centroid: [0.5])]))
        let before = try database.changes().count
        let renamed = store.update(id: "rec-1") { $0.lines[0].speaker = "Anna" }
        XCTAssertEqual(renamed?.lines.first?.speaker, "Anna")
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["transcript"])
    }

    /// A database that could not be opened runs on memory: a page or an inbox item that was not saved says so.
    func testAnUnopenableDatabaseRefusesPagesAndInboxItems() async throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(PhoneCacheDatabase.fileName), withIntermediateDirectories: true)
        let database = PhoneCacheDatabase(directory: directory)
        XCTAssertNotNil(database.unavailableReason)
        XCTAssertEqual(CachedMemory(database: database).write(title: "Anna", body: "Leads the Oslo team."), "", "the page is not saved")
        do {
            try await CachedInboxRemote(database: database).deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
            XCTFail("the item stays queued")
        } catch {}
    }

    #if canImport(Darwin)
    /// The write-ahead log holds the text of recent writes, so it stays out of backups with the database.
    func testTheDatabaseAndItsWriteAheadLogAreOutOfBackups() throws {
        let database = PhoneCacheDatabase(directory: directory)
        XCTAssertNotNil(database.nodeID)
        for name in [PhoneCacheDatabase.fileName, PhoneCacheDatabase.fileName + "-wal"] {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), name)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, name)
        }
    }
    #endif

    // MARK: Erase

    func testErasingRemovesTheDatabaseTheLogAndTheLeftoverJSONFiles() throws {
        for name in PhoneCacheDatabase.legacyFiles + PhoneCacheDatabase.legacyFiles.map({ $0 + ".imported" }) {
            try Data("[]".utf8).write(to: directory.appendingPathComponent(name))
        }
        var database: PhoneCacheDatabase? = PhoneCacheDatabase(directory: directory)
        let node = database?.nodeID
        CachedChatStore(database: try XCTUnwrap(database)).save(StoredConversation(messages: [.init(role: .user, text: "one")]))
        database = nil

        PhoneCacheDatabase.removeFiles(in: directory)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(left, [], "nothing of the standalone data stays")
        let fresh = PhoneCacheDatabase(directory: directory)
        XCTAssertTrue(try fresh.changes().isEmpty)
        XCTAssertNotEqual(fresh.nodeID, node, "an erased phone starts as a new node")
    }
}
