import XCTest
@testable import IronPetKit

/// The standalone phone's database: its node id, the one-time import of the four JSON files, and the change log its stores write.
final class StandaloneDatabaseTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func agent(_ database: StandaloneDatabase) throws -> String { "\(try XCTUnwrap(database.nodeID))/agent_default" }

    // MARK: Node id

    func testAFreshInstallHasANodeIDInTheMacsFormatThatSurvivesARelaunch() throws {
        let first = StandaloneDatabase(directory: directory)
        let node = try XCTUnwrap(first.nodeID)
        XCTAssertNotNil(node.range(of: "^node_[0-9a-f]{16}$", options: .regularExpression), node)
        let mac = try Database(path: nil, migrations: NodeIdentity.migrations)
        XCTAssertEqual(NodeIdentity.nodeID(in: mac)?.count, node.count, "the Mac's node id has the same shape")
        XCTAssertEqual(StandaloneDatabase(directory: directory).nodeID, node)
    }

    // MARK: Import

    /// The four files as the phone wrote them before this database: chat lines without ids, a done inbox item, a meeting with a
    /// transcript, speakers and a summary.
    /// #664: pairing from remote mode reads the standalone node id without creating or changing a file.
    func testTheNodeIDIsReadWithoutWritingAnything() throws {
        XCTAssertNil(StandaloneDatabase.existingNodeID(in: directory), "no database, no node id, and no file made")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(StandaloneDatabase.fileName).path))

        var node: String?
        do { node = StandaloneDatabase(directory: directory).nodeID }
        let names = { try FileManager.default.contentsOfDirectory(atPath: self.directory.path).sorted() }
        let before = try names()
        XCTAssertEqual(StandaloneDatabase.existingNodeID(in: directory), try XCTUnwrap(node), "read through the write-ahead log")
        XCTAssertEqual(try names(), before, "no file appears")

        // A database whose log was folded into the main file: the immutable read finds the node id there.
        let file = directory.appendingPathComponent(StandaloneDatabase.fileName)
        try Database(path: file, migrations: StandaloneDatabase.migrations).checkpoint()
        let size = try FileManager.default.attributesOfItem(atPath: file.path + "-wal")[.size] as? Int
        XCTAssertEqual(size, 0)
        let after = try names()
        XCTAssertEqual(StandaloneDatabase.existingNodeID(in: directory), node)
        XCTAssertEqual(try names(), after, "no file appears")
    }

    private func writeLegacyFiles(conversations: Int = 2, messages: Int = 3) throws -> LocalMeeting {
        var chats: [[String: Any]] = []
        for c in 0..<conversations {
            let lines = (0..<messages).map { m -> [String: Any] in
                ["role": m % 2 == 0 ? "user" : "assistant", "text": "conversation \(c) line \(m)"]
            }
            chats.append(["id": "conv-\(c)", "updated": 800_000_000 + Double(c), "messages": lines])
        }
        try JSONSerialization.data(withJSONObject: chats).write(to: directory.appendingPathComponent("standalone-chats.json"))
        try JSONEncoder().encode([LocalMemoryPage(id: "page-1", title: "Anna", body: "Leads the Oslo team."),
                                  LocalMemoryPage(id: "page-2", title: "About me: work", body: "I build apps.")])
            .write(to: directory.appendingPathComponent("standalone-memory.json"))
        try JSONEncoder().encode([LocalInboxRecord(id: "phone-1", title: "Call Anna", notes: "about Oslo", due: "2026-12-07"),
                                  LocalInboxRecord(id: "phone-2", title: "Old task", done: true)])
            .write(to: directory.appendingPathComponent("standalone-inbox.json"))
        let meeting = LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 120,
                                   lines: [.init(start: 0, speakerID: 1, speaker: "Anna", text: "Let us ship on Friday."),
                                           .init(start: 4, speakerID: 2, speaker: "Speaker 2", text: "Agreed.")],
                                   speakers: [.init(id: 1, name: "Anna", seconds: 30, centroid: [0.25, 0.5]),
                                              .init(id: 2, seconds: 10, centroid: [0.75, 0.125])],
                                   summary: "Ship on Friday.")
        try JSONEncoder().encode([meeting]).write(to: directory.appendingPathComponent("standalone-meetings.json"))
        return meeting
    }

    private func legacyExists(_ name: String) -> (json: Bool, imported: Bool) {
        (FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path),
         FileManager.default.fileExists(atPath: directory.appendingPathComponent(name + ".imported").path))
    }

    func testTheJSONFilesAreImportedWithABaselineForEveryRecordAndTheScreensShowTheSameData() async throws {
        let meeting = try writeLegacyFiles()
        let database = StandaloneDatabase(directory: directory)
        let node = try XCTUnwrap(database.nodeID)

        let chats = LocalChatStore(database: database).conversations()
        XCTAssertEqual(chats.map(\.id), ["conv-0", "conv-1"], "newest last, as the file had them")
        XCTAssertEqual(chats[1].messages.map(\.text), ["conversation 1 line 0", "conversation 1 line 1", "conversation 1 line 2"])
        XCTAssertEqual(chats[1].updated, Date(timeIntervalSinceReferenceDate: 800_000_001))
        var imported = try XCTUnwrap(LocalMeetingStore(database: database).meetings().first)
        XCTAssertEqual(imported.recorder, node, "a meeting from before sync is this phone's")
        XCTAssertEqual(imported.ref.map { $0.hasPrefix("meeting_") }, true)
        imported.recorder = nil
        imported.ref = nil
        XCTAssertEqual(imported, meeting)
        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertEqual(items, [InboxEntry(id: "phone-1", title: "Call Anna", due: "2026-12-07", notes: "about Oslo")])
        let page = try await LocalMemory(database: database).page("page-1")
        XCTAssertEqual(page, "# Anna\n\nLeads the Oslo team.")

        let changes = try database.changes()
        XCTAssertTrue(changes.allSatisfy { $0.nodeID == node && $0.id.hasPrefix(node + ":") }, "every baseline is the phone's")
        let records = Set(changes.map { "\($0.recordType)/\($0.recordID)" })
        XCTAssertEqual(records, ["memory_entity/topic:anna", "memory_entity/topic:about me: work", "inbox_item/phone-1", "inbox_item/phone-2",
                                 "chat_thread/conv-0", "chat_thread/conv-1", "meeting/\(try XCTUnwrap(LocalMeetingStore(database: database).meetings().first?.ref))",
                                 "chat_current/\(node)"],
                       "pages are logged in the Mac's memory model, and the chat open after the import as the phone's current one")
        XCTAssertEqual(changes.filter { $0.recordType == "chat_thread" && $0.op == .append }.count, 6, "one append per line")
        XCTAssertEqual(changes.filter { $0.recordID == "phone-2" }.map(\.op).last, .delete, "a done item is off the list, as on the Mac")

        for name in StandaloneDatabase.legacyFiles {
            XCTAssertTrue(legacyExists(name) == (false, true), "\(name) is kept as .imported")
        }
    }

    func testOpeningAgainImportsNothingAndLogsNothing() throws {
        _ = try writeLegacyFiles()
        let count = try StandaloneDatabase(directory: directory).changes().count
        let again = StandaloneDatabase(directory: directory)
        XCTAssertEqual(try again.changes().count, count)
        XCTAssertEqual(LocalChatStore(database: again).conversations().count, 2)
    }

    func testAnImportThatFailedHalfWayIsCompletedAtTheNextLaunchWithoutDuplicates() async throws {
        _ = try writeLegacyFiles()
        struct Stop: Error {}
        let broken = StandaloneDatabase(directory: directory, importStep: { if $0 == "standalone-chats.json" { throw Stop() } })
        XCTAssertTrue(legacyExists("standalone-chats.json") == (true, false), "the file that failed stays for the next launch")
        XCTAssertTrue(LocalChatStore(database: broken).conversations().isEmpty, "the failed file's transaction rolled back")
        XCTAssertEqual(LocalMeetingStore(database: broken).meetings().count, 1, "the files after it were imported")

        let database = StandaloneDatabase(directory: directory)
        XCTAssertEqual(LocalChatStore(database: database).conversations().count, 2)
        let changes = try database.changes()
        XCTAssertEqual(Set(changes.map(\.id)).count, changes.count)
        let keys = changes.map { "\($0.recordType)|\($0.recordID)|\($0.field)|\($0.entry ?? "")|\($0.op)" }
        XCTAssertEqual(Set(keys).count, keys.count, "no change is logged twice")
        XCTAssertEqual(changes.filter { $0.recordType == "memory_entity" && $0.op == .set }.count, 14, "seven fields of each page, once")
        XCTAssertEqual(changes.filter { $0.recordType == "memory_entity" && $0.op == .append }.count, 2, "one fact on each page, once")
        let items = try await LocalInboxRemote(database: database).items().count
        XCTAssertEqual(items, 1)
    }

    func testAnImportThatStoppedBeforeTheRenameIsOnlyRenamedAtTheNextLaunch() throws {
        _ = try writeLegacyFiles()
        let count = try StandaloneDatabase(directory: directory).changes().count
        // The launch committed the import and quit before it renamed the file.
        let name = "standalone-memory.json"
        try FileManager.default.copyItem(at: directory.appendingPathComponent(name + ".imported"), to: directory.appendingPathComponent(name))
        let database = StandaloneDatabase(directory: directory)
        XCTAssertEqual(try database.changes().count, count)
        XCTAssertTrue(legacyExists(name) == (false, true))
    }

    /// An older build wrote the file again after the import: the new conversation is imported, and only the copy of this launch stays.
    func testAFileWrittenAgainAfterTheImportAddsWhatIsNew() throws {
        _ = try writeLegacyFiles()
        _ = StandaloneDatabase(directory: directory)
        let name = "standalone-chats.json"
        let again = #"[{"id":"conv-new","updated":900000000,"messages":[{"role":"user","text":"Made on the older build"}]}]"#
        try Data(again.utf8).write(to: directory.appendingPathComponent(name))

        let database = StandaloneDatabase(directory: directory)
        XCTAssertEqual(LocalChatStore(database: database).conversations().map(\.id), ["conv-0", "conv-1", "conv-new"])
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name + ".imported")), Data(again.utf8))
        let copies = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix(name + ".imported") }
        XCTAssertEqual(copies.count, 1)
        XCTAssertFalse(legacyExists(name).json)
    }

    /// A copy is kept for the launch that imported it, and deleted at the next one, once the database records the import.
    func testTheImportedCopiesAreDeletedAtTheNextLaunch() throws {
        _ = try writeLegacyFiles()
        _ = StandaloneDatabase(directory: directory)
        for name in StandaloneDatabase.legacyFiles { XCTAssertTrue(legacyExists(name) == (false, true), name) }
        let database = StandaloneDatabase(directory: directory)
        for name in StandaloneDatabase.legacyFiles { XCTAssertTrue(legacyExists(name) == (false, false), name) }
        XCTAssertEqual(LocalChatStore(database: database).conversations().count, 2, "the data is in the database")
    }

    /// A file that failed keeps its JSON, and no copy of a file not recorded yet is deleted.
    func testACopyOfAFileThatIsNotRecordedIsKept() throws {
        _ = try writeLegacyFiles()
        struct Stop: Error {}
        _ = StandaloneDatabase(directory: directory, importStep: { if $0 == "standalone-chats.json" { throw Stop() } })
        let next = StandaloneDatabase(directory: directory)
        XCTAssertTrue(legacyExists("standalone-chats.json") == (false, true), "imported by this launch, kept until the next")
        XCTAssertTrue(legacyExists("standalone-memory.json") == (false, false))
        XCTAssertEqual(LocalChatStore(database: next).conversations().count, 2)
    }

    func testAnUnreadableFileStaysAndTheOthersAreImported() throws {
        _ = try writeLegacyFiles()
        try Data("not json".utf8).write(to: directory.appendingPathComponent("standalone-inbox.json"))
        let database = StandaloneDatabase(directory: directory)
        XCTAssertTrue(legacyExists("standalone-inbox.json") == (true, false))
        XCTAssertEqual(LocalChatStore(database: database).conversations().count, 2)
    }

    /// The time the first launch spends importing a long history. Printed for the pull request.
    func testImportingHundredsOfMessagesIsQuick() throws {
        _ = try writeLegacyFiles(conversations: 50, messages: 20)
        let start = Date()
        let database = StandaloneDatabase(directory: directory)
        let elapsed = Date().timeIntervalSince(start)
        print("standalone import: 50 conversations, 1000 messages, a meeting, 2 pages, 2 items in \(Int(elapsed * 1000)) ms")
        XCTAssertEqual(LocalChatStore(database: database).conversations().count, 50)
        XCTAssertLessThan(elapsed, 5)
    }

    // MARK: Chats

    func testEachLineIsOneAppendOnTheThreadWithThePhonesNodeAndAgent() throws {
        let database = StandaloneDatabase(directory: directory)
        let store = LocalChatStore(database: database)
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
        let database = StandaloneDatabase(directory: directory)
        let store = LocalChatStore(database: database)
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
        let database = StandaloneDatabase(directory: directory)
        let store = LocalChatStore(database: database)
        store.save(StoredConversation(id: "c1", messages: [.init(role: .user, text: "one")]))
        store.delete(id: "c1")
        try assertDeleted(database, "chat_thread", "c1")
    }

    // MARK: Memory and inbox

    func testRemovingAPageOrAnItemLogsADeleteWithATombstone() async throws {
        let database = StandaloneDatabase(directory: directory)
        let memory = LocalMemory(database: database)
        let page = memory.write(title: "Anna", body: "Leads Oslo.")
        try memory.delete(id: page)
        try assertDeleted(database, "memory_entity", page)

        let inbox = LocalInboxRemote(database: database)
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

    private func assertDeleted(_ database: StandaloneDatabase, _ type: String, _ id: String, line: UInt = #line) throws {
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
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        var meeting = LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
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
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        store.save(LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Hello.")],
                                speakers: [.init(id: 1, seconds: 30, centroid: [0.5])]))
        let before = try database.changes().count
        let renamed = store.update(id: "rec-1") { $0.lines[0].speaker = "Anna" }
        XCTAssertEqual(renamed?.lines.first?.speaker, "Anna")
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["transcript"])
    }

    /// A database that could not be opened runs on memory: the agent is told a page or an inbox item was not saved, instead of "Saved".
    func testAnUnopenableDatabaseRefusesPagesAndInboxItems() async throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(StandaloneDatabase.fileName), withIntermediateDirectories: true)
        let database = StandaloneDatabase(directory: directory)
        XCTAssertNotNil(database.unavailableReason)
        do {
            _ = try await MemoryWriteTool(LocalMemory(database: database)).run(["title": "Anna", "body": "Leads the Oslo team."])
            XCTFail("the page is not saved")
        } catch {}
        do {
            try await LocalInboxRemote(database: database).deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
            XCTFail("the item stays queued")
        } catch {}
    }

    #if canImport(Darwin)
    /// The write-ahead log holds the text of recent writes, so it stays out of backups with the database.
    func testTheDatabaseAndItsWriteAheadLogAreOutOfBackups() throws {
        let database = StandaloneDatabase(directory: directory)
        XCTAssertNotNil(database.nodeID)
        for name in [StandaloneDatabase.fileName, StandaloneDatabase.fileName + "-wal"] {
            let url = directory.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), name)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, name)
        }
    }
    #endif

    // MARK: Erase

    func testErasingRemovesTheDatabaseTheLogAndTheImportedFiles() throws {
        _ = try writeLegacyFiles()
        var database: StandaloneDatabase? = StandaloneDatabase(directory: directory)
        let node = database?.nodeID
        LocalChatStore(database: try XCTUnwrap(database)).save(StoredConversation(messages: [.init(role: .user, text: "one")]))
        database = nil

        StandaloneDatabase.removeFiles(in: directory)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(left, [], "nothing of the standalone data stays")
        let fresh = StandaloneDatabase(directory: directory)
        XCTAssertTrue(try fresh.changes().isEmpty)
        XCTAssertNotEqual(fresh.nodeID, node, "an erased phone starts as a new node")
    }
}
