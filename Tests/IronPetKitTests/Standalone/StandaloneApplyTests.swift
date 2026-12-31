import XCTest
@testable import IronPetKit

/// The standalone phone applies changes from another device with the merge engine, and keeps its memory in the Mac's model.
final class StandaloneApplyTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func newDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-apply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    private func phone() throws -> StandaloneDatabase { StandaloneDatabase(directory: try newDirectory()) }

    // MARK: The Mac's changes

    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0

    /// A change the Mac logged at `wall` milliseconds.
    private func fromMac(_ type: String, _ id: String, _ field: String = "", _ op: Change.Op = .set, entry: String? = nil, _ value: String = "null",
                         wall: Int64 = 1_800_000_000_000) -> Change {
        sequence += 1
        return Change(id: Change.id(node: mac, sequence: sequence), recordType: type, recordID: id, field: field, op: op, entry: entry, value: value,
                      version: FieldVersion(wallMs: wall, counter: 0, node: mac), nodeID: mac, agentID: "\(mac)/agent_default")
    }

    private func macPage(_ id: String, name: String, facts: [(ref: String, text: String)], wall: Int64 = 1_800_000_000_000) -> [Change] {
        var changes = [("type", #""topic""#), ("name", SyncLog.json(name)), ("aliases", #""""#), ("identifiers", #""""#), ("mentions", "0"),
                       ("ref", #""page_00000000abcd""#), ("sources", #""""#)].map { fromMac(SyncLog.memoryEntity, id, $0.0, .set, $0.1, wall: wall) }
        for fact in facts {
            let object: [String: Database.Value] = ["entity": id, "date": "2026-12-01", "sources": "", "pinned": Int64(0), "text": fact.text]
            let value = SyncLog.json(object)
            changes.append(fromMac(SyncLog.memoryEntity, id, "claims", .append, entry: fact.ref, value, wall: wall))
        }
        return changes
    }

    private func own(_ database: StandaloneDatabase) throws -> [Change] {
        let node = try XCTUnwrap(database.nodeID)
        return try database.changes().filter { $0.nodeID == node }
    }

    /// Everything a second apply could change: the phone's tables, the log and the versions.
    private func snapshot(_ database: StandaloneDatabase) throws -> [String] {
        try database.database.read { db in
            try ["standalone_inbox", "standalone_memory_entities", "standalone_memory_claims", "standalone_automations", "sync_changes",
                 "sync_versions", "sync_clock"].flatMap { table in
                try db.rows("SELECT * FROM \(table) ORDER BY 1, 2").map { "\(table): " + $0.map { "\($0 ?? "nil")" }.joined(separator: "|") }
            }
        }
    }

    func testTheMacsInboxMemoryAndAutomationsShowOnThePhoneAndLogNoChangeOfThePhone() async throws {
        let database = try phone()
        let before = try own(database).count
        var batch = [fromMac(SyncLog.inboxItem, "inbox_1", "title", .set, #""Call Anna""#),
                     fromMac(SyncLog.inboxItem, "inbox_1", "due", .set, #""2026-12-07""#),
                     fromMac(SyncLog.inboxItem, "inbox_1", "notes", .set, #""about Oslo""#),
                     fromMac(SyncLog.inboxItem, "inbox_1", "url", .set, #""https://example.com""#)]
        batch += macPage("person:anna", name: "Anna", facts: [("claim_000000000001", "Leads the Oslo team."), ("claim_000000000002", "Likes tea.")])
        batch += [fromMac(SyncLog.automation, "auto_1", "name", .set, #""Morning brief""#),
                  fromMac(SyncLog.automation, "auto_1", "enabled", .set, "true"),
                  fromMac(SyncLog.automation, "auto_1", "trigger", .set, #"{"cron":"0 8 * * *"}"#),
                  fromMac(SyncLog.notification, "notif_1", "title", .set, #""Build failed""#)]

        XCTAssertEqual(try database.apply(batch), batch.count)

        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertEqual(items, [InboxEntry(id: "inbox_1", title: "Call Anna", due: "2026-12-07", notes: "about Oslo")])
        let memory = LocalMemory(database: database)
        let page = try await memory.page("person:anna")
        XCTAssertEqual(page, "# Anna\n\nLeads the Oslo team.\nLikes tea.")
        let found = try await memory.search("oslo")
        XCTAssertEqual(found, "person:anna: Anna")
        let automations = try LocalAutomations(database: database).list()
        XCTAssertEqual(automations.map(\.name), ["Morning brief"])
        XCTAssertEqual(automations.first?.enabled, true)

        XCTAssertEqual(try own(database).count, before, "nothing applied is logged as the phone's")
        XCTAssertEqual(try database.changes().filter { $0.nodeID == mac }.count, batch.count, "every change is in the log, the phone keeps them all")
    }

    func testTheSameBatchAppliedTwiceChangesNothing() throws {
        let database = try phone()
        let batch = [fromMac(SyncLog.inboxItem, "inbox_1", "title", .set, #""Call Anna""#)]
            + macPage("person:anna", name: "Anna", facts: [("claim_000000000001", "Leads the Oslo team.")])
            + [fromMac(SyncLog.automation, "auto_1", "name", .set, #""Brief""#), fromMac(SyncLog.memoryEntity, "person:bob", "", .delete)]
        try database.apply(batch)
        let once = try snapshot(database)
        XCTAssertEqual(try database.apply(batch), 0)
        XCTAssertEqual(try snapshot(database), once)
    }

    // MARK: Two devices

    /// A hand edit of one field of an inbox item on `database`, logged as `apply` will see it.
    private func edit(_ database: StandaloneDatabase, _ id: String, _ field: String, _ value: String, at: Date) throws {
        try database.database.write { db in
            try db.execute("UPDATE standalone_inbox SET \(field) = ? WHERE id = ?", [value, id])
            let row = try XCTUnwrap(db.rows("SELECT title, due, notes FROM standalone_inbox WHERE id = ?", [id]).first)
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: id, fields: [("title", row[0]), ("due", row[1]), ("notes", row[2])]),
                            agent: .default, now: at)
        }
    }

    private func exchange(_ a: StandaloneDatabase, _ b: StandaloneDatabase) throws {
        let fromA = try a.changes(), fromB = try b.changes()
        try a.apply(fromB)
        try b.apply(fromA)
    }

    private func item(_ database: StandaloneDatabase, _ id: String) throws -> [String?] {
        try database.database.read { db in
            try XCTUnwrap(db.rows("SELECT title, notes FROM standalone_inbox WHERE id = ?", [id]).first).map { $0 as? String }
        }
    }

    func testEditsToDifferentFieldsOfATaskAreBothKeptAndTheLaterEditOfOneFieldWins() async throws {
        let a = try phone(), b = try phone()
        try await LocalInboxRemote(database: a).deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", notes: "soon"))
        try exchange(a, b)
        XCTAssertEqual(try item(b, "phone-1"), ["Call Anna", "soon"])

        let later = Date().addingTimeInterval(60)
        try edit(a, "phone-1", "title", "Call Anna today", at: later)
        try edit(b, "phone-1", "notes", "about Oslo", at: later)
        try exchange(a, b)
        XCTAssertEqual(try item(a, "phone-1"), ["Call Anna today", "about Oslo"])
        XCTAssertEqual(try item(b, "phone-1"), ["Call Anna today", "about Oslo"])

        try edit(a, "phone-1", "title", "Call Anna at 9", at: later.addingTimeInterval(60))
        try edit(b, "phone-1", "title", "Call Anna at 10", at: later.addingTimeInterval(120))
        try exchange(a, b)
        XCTAssertEqual(try item(a, "phone-1").first, "Call Anna at 10")
        XCTAssertEqual(try item(b, "phone-1").first, "Call Anna at 10")
    }

    func testAnItemDeletedOnTheMacGoesAndALaterEditDoesNotBringItBack() async throws {
        let database = try phone()
        let inbox = LocalInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        try database.apply([fromMac(SyncLog.inboxItem, "phone-1", "", .delete, wall: 1_000)])
        let afterDelete = try await inbox.items()
        XCTAssertTrue(afterDelete.isEmpty)
        try database.apply([fromMac(SyncLog.inboxItem, "phone-1", "title", .set, #""Back""#, wall: 4_000_000_000_000)])
        let afterEdit = try await inbox.items()
        XCTAssertTrue(afterEdit.isEmpty, "deletes are final")
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        let delivered = try await inbox.items()
        XCTAssertTrue(delivered.isEmpty, "the agent's id is still ignored")
    }

    // MARK: Memory

    func testAPageTheMacDeletedIsGoneAndAnEditThePhoneMadeAfterTheDeleteIsDropped() async throws {
        let phone = try phone(), other = try self.phone()
        let memory = LocalMemory(database: phone)
        let id = memory.write(title: "Anna", body: "Leads Oslo.")
        XCTAssertEqual(id, "topic:anna")
        try other.apply(try phone.changes())

        // The other device deletes the page; the phone edits it after that, before it hears of the delete.
        try LocalMemory(database: other, now: { Date().addingTimeInterval(60) }).delete(id: id)
        let edited = LocalMemory(database: phone, now: { Date().addingTimeInterval(120) }).write(title: "Anna", body: "Leads Oslo.\nMoved to Bergen.")
        XCTAssertEqual(edited, id)
        try exchange(phone, other)

        for database in [phone, other] {
            do {
                _ = try await LocalMemory(database: database).page(id)
                XCTFail("the page is gone")
            } catch {}
            let found = try await LocalMemory(database: database).search("bergen")
            XCTAssertEqual(found, "Nothing in memory matches.", "the edit is dropped")
        }
    }

    func testRewritingAPageForgetsTheFactsThatAreGoneAndAppendsTheNewOnes() throws {
        let database = try phone()
        let memory = LocalMemory(database: database)
        let id = memory.write(title: "Anna", body: "Leads Oslo.\nLikes tea.")
        let before = try database.changes().count
        XCTAssertEqual(memory.write(title: "anna", body: "Leads Bergen.\nLikes tea."), id)
        let added = try database.changes().dropFirst(before)
        XCTAssertEqual(added.map(\.op), [.delete, .append])
        XCTAssertEqual(added.first?.recordType, SyncLog.memoryClaim)
        XCTAssertEqual(added.last?.recordType, SyncLog.memoryEntity)
        XCTAssertEqual(added.last?.field, "claims")
        XCTAssertEqual(SyncLog.object(try XCTUnwrap(added.last?.value))["text"] as? String, "Leads Bergen.")
        XCTAssertEqual(added.last?.agentID, "\(try XCTUnwrap(database.nodeID))/agent_default")
    }

    func testWritingTheOldTitleOfAPageRenamedOnTheMacAddsToThatPage() async throws {
        let database = try phone()
        try database.apply(macPage("topic:oslo", name: "Oslo office", facts: [("claim_000000000001", "Opens at nine.")]))
        let memory = LocalMemory(database: database)
        XCTAssertEqual(memory.write(title: "Oslo", body: "Opens at nine.\nHas a gym."), "topic:oslo")
        let page = try await memory.page("topic:oslo")
        XCTAssertEqual(page, "# Oslo office\n\nOpens at nine.\nHas a gym.")
    }

    func testRewritingAPageAsReadKeepsAFactOfSeveralLinesFromTheMac() throws {
        let database = try phone()
        try database.apply(macPage("topic:oslo", name: "Oslo", facts: [("claim_000000000001", "Opens at nine.\nCloses at five. ")]))
        let before = try database.changes().count
        XCTAssertEqual(LocalMemory(database: database).write(title: "Oslo", body: "Opens at nine.\nCloses at five."), "topic:oslo")
        XCTAssertEqual(try database.changes().count, before, "nothing changed, so nothing is logged")
    }

    /// A phone from before migration 616, with pages in `standalone_memory` logged as `memory_page` records.
    func testExistingPagesBecomePagesWithFactsLoggedForSyncOnce() async throws {
        let directory = try newDirectory()
        do {
            let old = try Database(path: directory.appendingPathComponent(StandaloneDatabase.fileName),
                                   migrations: StandaloneDatabase.migrations.filter { $0.version <= 612 })
            try old.write { db in
                for (id, title, body) in [("page-1", "Anna", "Leads the Oslo team.\nLikes tea."), ("page-2", "About me: work", "I build apps.")] {
                    try db.execute("INSERT INTO standalone_memory(id, title, body) VALUES(?, ?, ?)", [id, title, body])
                    try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.memoryPage, id: id, fields: [("title", title), ("body", body)]), agent: .default)
                }
            }
        }
        let database = StandaloneDatabase(directory: directory)
        let memory = LocalMemory(database: database)
        let anna = try await memory.page("page-1")
        XCTAssertEqual(anna, "# Anna\n\nLeads the Oslo team.\nLikes tea.", "the old id still reads the page")
        let work = try await memory.page("topic:about me: work")
        XCTAssertEqual(work, "# About me: work\n\nI build apps.")

        let changes = try database.changes()
        let pages = changes.filter { $0.recordType == SyncLog.memoryPage }
        XCTAssertEqual(pages.filter { $0.op == .delete }.map(\.recordID), ["page-1", "page-2"], "the old records are deleted for peers")
        let facts = changes.filter { $0.recordType == SyncLog.memoryEntity && $0.op == .append }
        XCTAssertEqual(facts.map { SyncLog.object($0.value)["text"] as? String }, ["Leads the Oslo team.", "Likes tea.", "I build apps."])
        XCTAssertTrue(facts.allSatisfy { $0.entry?.range(of: "^claim_[0-9a-f]{12}$", options: .regularExpression) != nil }, "node-safe refs")
        let ref = try XCTUnwrap(changes.first { $0.recordID == "topic:anna" && $0.field == "ref" }.flatMap { SyncLog.value($0.value) as? String })
        XCTAssertNotNil(ref.range(of: "^page_[0-9a-f]{12}$", options: .regularExpression), ref)

        XCTAssertEqual(try StandaloneDatabase(directory: directory).changes().count, changes.count, "opening again logs nothing")
    }

    // MARK: Automations

    func testAnAutomationHostedOnTheMacShowsAndDoesNotRunOnThePhone() throws {
        let database = try phone()
        let node = try XCTUnwrap(database.nodeID)
        try database.apply([fromMac(SyncLog.automation, "auto_1", "name", .set, #""Brief""#),
                            fromMac(SyncLog.automation, "auto_1", "capabilities", .set, #"["shell"]"#),
                            fromMac(SyncLog.automation, "auto_2", "name", .set, #""Mine""#),
                            fromMac(SyncLog.automation, "auto_2", "host", .set, SyncLog.json(node))])
        let list = try LocalAutomations(database: database).list()
        XCTAssertEqual(list.map(\.id), ["auto_1", "auto_2"])
        XCTAssertEqual(list[0].host, mac, "an automation with no host field is hosted where it was made")
        XCTAssertFalse(list[0].runsHere)
        XCTAssertNil(list[0].hostName, "a Mac that has not synced its name is not named")
        XCTAssertFalse(list[0].definition.contains("shell"), "no device's approvals reach the phone")
        XCTAssertTrue(list[1].runsHere)

        try database.apply([fromMac(SyncLog.automation, "auto_1", "", .delete, wall: 1_900_000_000_000)])
        XCTAssertEqual(try LocalAutomations(database: database).list().map(\.id), ["auto_2"])
    }

    func testTheListNamesTheDeviceThatHostsAnAutomation() throws {
        let database = try phone()
        try database.apply([fromMac(SyncLog.automation, "auto_1", "name", .set, #""Brief""#)])
        XCTAssertNil(try LocalAutomations(database: database).list()[0].hostName)
        XCTAssertEqual(try LocalAutomations(database: database).list(names: [mac: "MacBook Pro"])[0].hostName, "MacBook Pro")
    }

    func testAnUnavailableDatabaseRefusesABatch() throws {
        let directory = try newDirectory()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(StandaloneDatabase.fileName), withIntermediateDirectories: true)
        let database = StandaloneDatabase(directory: directory)
        XCTAssertThrowsError(try database.apply([fromMac(SyncLog.inboxItem, "inbox_1", "title", .set, #""Call""#)]))
    }

    /// S10e of #1392: the server's pull has voices and word terms, and the phone keeps neither. A page with them applies, without
    /// `SyncSeal.Unavailable`, and the rest of the page lands.
    func testAPageWithAVoiceAndAWordTermIsAppliedWithoutThemAndTheRestLands() async throws {
        let database = try phone()
        let batch = [fromMac(SyncLog.voice, "voice_1", SyncLog.voiceCentroid, .set, "[0.1,0.2,0.3]"),
                     fromMac(SyncLog.voice, "voice_1", "name", .set, #""Ana""#),
                     fromMac(SyncLog.inboxItem, "inbox_1", "title", .set, #""Call Anna""#),
                     fromMac(SyncLog.wordTerm, "langfuse", WordTerms.field, .set, #"{"term":"Langfuse","misheard":[],"source":"user","updated":1}"#)]

        XCTAssertEqual(try database.apply(batch), 1, "only the inbox item won")

        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
        let kept = try database.changes().filter { [SyncLog.voice, SyncLog.wordTerm].contains($0.recordType) }
        XCTAssertEqual(kept, [], "neither is in the phone's log")
    }

    /// Migration 665: a phone that logged voices and word terms before this version loses their rows, which are sealed under a key it no
    /// longer has. Without it, the next push would throw on them.
    func testAPhoneThatLoggedVoicesAndWordTermsDropsThemAtTheNextOpen() throws {
        let directory = try newDirectory()
        do {
            let old = try Database(path: directory.appendingPathComponent(StandaloneDatabase.fileName),
                                   migrations: StandaloneDatabase.migrations.filter { $0.version < 665 })
            try old.write { db in
                for (index, type) in [SyncLog.voice, SyncLog.wordTerm, SyncLog.inboxItem].enumerated() {
                    try db.execute("""
                        INSERT INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
                        VALUES(?, 'node_00000000000000bb', ?, ?, 'r', 'f', 'set', NULL, '"v"', '1800000000000-0-node_00000000000000bb', NULL, 1)
                        """, ["node_00000000000000bb:\(index + 1)", Int64(index + 1), type])
                    try db.execute("INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES(?, 'r', 'f', 'v', '\"v\"')", [type])
                }
            }
        }
        let database = StandaloneDatabase(directory: directory)
        let logged = try database.database.read { try $0.rows("SELECT record_type FROM sync_changes") }.compactMap { $0[0] as? String }
        XCTAssertEqual(logged, [SyncLog.inboxItem])
        let versions = try database.database.read { try $0.rows("SELECT record_type FROM sync_versions") }.compactMap { $0[0] as? String }
        XCTAssertEqual(versions, [SyncLog.inboxItem])
    }
}
