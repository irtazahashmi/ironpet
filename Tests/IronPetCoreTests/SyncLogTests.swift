import XCTest
import IronPetKit
@testable import IronPetCore

/// The change log of the synced stores (#635): field versions, appends, tombstones, the backfill and the transaction it shares.
@MainActor
final class SyncLogTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: Helpers

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    private func version(_ database: Database, _ type: String, _ id: String, _ field: String) throws -> FieldVersion? {
        try database.read { try SyncLog.version($0, type, id, field) }
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func file(_ store: TaskStore, _ title: String, due: String? = nil, agent: AgentID = .default) throws -> TaskSuggestion {
        try XCTUnwrap(store.file([TaskSuggestion.Draft(key: title, title: title, due: due)], automation: "gmail-watch", name: "Gmail", by: agent)
            .first?.item)
    }

    private static let inboxFields: Set<String> = ["title", "due", "notes", "url", "meeting", "automation", "automation_name", "created",
                                                   "waiting_on", "source_ref"]

    // MARK: S1

    func testFreshDatabase() async throws {
        let database = try fresh()
        XCTAssertEqual(database.schemaVersion, AppMigrations.latestVersion)
        XCTAssertEqual(AppMigrations.latestVersion, 662)
        let tables = try database.read { try $0.rows("SELECT name FROM sqlite_master WHERE type = 'table'") }.compactMap { $0[0] as? String }
        for table in ["sync_changes", "sync_versions", "sync_clock"] { XCTAssertTrue(tables.contains(table), table) }
        let clock = try database.read { try $0.rows("SELECT node_id, sequence FROM sync_clock") }
        XCTAssertEqual(clock.first?[0] as? String, try node(database))
        // Agent 1 and the memory "About me" page exist on every install, so a fresh database logs them as its baseline.
        let types = Set(try changes(database).map(\.recordType))
        XCTAssertEqual(types, [SyncLog.agent])
    }

    // MARK: S2

    func testUpgradeBackfillsBaseline() async throws {
        let file = dir.appendingPathComponent("ironpet.db")
        var itemID = ""
        var notificationID = ""
        var claimRef = ""
        do {
            let old = try Database(path: file, migrations: AppMigrations.all.filter { $0.version <= 608 })
            XCTAssertEqual(old.schemaVersion, 608)
            let tasks = TaskStore(database: old)
            itemID = try self.file(tasks, "Reply to Maya", due: "Friday").id
            try tasks.addNote(itemID, text: "She asked twice", by: "cli")
            notificationID = try XCTUnwrap(NotificationStore(database: old).add(NotificationDraft(title: "Build failed",
                                                                                                   links: [NotificationLink(.thread, "chat_1")]))).id
            old.waitForPendingWrites()
            // The rows as a build of that version wrote them; today's store reads columns added later.
            claimRef = "claim_0a0b0c"
            try old.write { db in
                try db.execute("INSERT INTO memory_entities(id, type, name, mentions, ref, sources) VALUES('person:maya', 'person', 'Maya', 1, 'page_0a0b0c', 'chat:a')")
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, pinned, ref) VALUES('person:maya', 'Leads payments', '2026-11-01', 'chat:a', 0, ?)",
                               [claimRef])
            }
        }

        let database = try Database(path: file, migrations: AppMigrations.all)
        XCTAssertEqual(database.schemaVersion, AppMigrations.latestVersion)
        let node = try node(database)
        XCTAssertEqual(TaskStore(database: database).suggestions.map(\.id), [itemID])
        let migrated = await NotificationStore(database: database).get(notificationID)
        XCTAssertNotNil(migrated)
        XCTAssertEqual(EntityMemoryStore(database: database).claims(of: "person:maya").map(\.ref), [claimRef])

        let log = try changes(database)
        XCTAssertFalse(log.isEmpty)
        XCTAssertTrue(log.allSatisfy { $0.nodeID == node && $0.id.hasPrefix(node + ":") })

        func sets(_ type: String, _ id: String) -> [String] { log.filter { $0.recordType == type && $0.recordID == id && $0.op == .set }.map(\.field) }
        let itemSets = sets(SyncLog.inboxItem, itemID)
        XCTAssertEqual(Set(itemSets), Self.inboxFields)
        XCTAssertEqual(itemSets.count, Self.inboxFields.count, "one baseline set per field")
        XCTAssertEqual(log.filter { $0.recordID == itemID && $0.op == .append && $0.field == "added_notes" }.count, 1)
        XCTAssertEqual(log.filter { $0.recordID == itemID && $0.op == .append && $0.field == "sources" }.count, 1)

        XCTAssertEqual(Set(sets(SyncLog.notification, notificationID)), ["created", "source", "type", "title", "summary", "description", "read"])
        XCTAssertEqual(log.filter { $0.recordID == notificationID && $0.op == .append }.count, 1)

        let agentSets = sets(SyncLog.agent, "\(node)/agent_default")
        XCTAssertEqual(agentSets.count, Set(agentSets).count)
        XCTAssertTrue(agentSets.contains("name") && agentSets.contains("number"))

        let pageSets = sets(SyncLog.memoryEntity, "person:maya")
        XCTAssertEqual(Set(pageSets), ["type", "name", "aliases", "identifiers", "mentions", "ref", "sources"])
        XCTAssertEqual(pageSets.count, 7)
        let claims = log.filter { $0.recordType == SyncLog.memoryEntity && $0.recordID == "person:maya" && $0.op == .append }
        XCTAssertEqual(claims.map(\.entry), [claimRef])
        XCTAssertTrue(claims[0].value.contains("Leads payments"))
    }

    /// A real install reached 604 without migration 591, so it had no notes table, and 609 must still open it.
    func testUpgradeWithoutTheNotesTableStillOpens() async throws {
        let file = dir.appendingPathComponent("ironpet.db")
        do {
            let old = try Database(path: file, migrations: AppMigrations.all.filter { $0.version <= 608 })
            try old.write { try $0.execute("DROP TABLE task_suggestion_notes") }
        }
        let database = try Database(path: file, migrations: AppMigrations.all)
        XCTAssertEqual(database.schemaVersion, AppMigrations.latestVersion)
        let store = TaskStore(database: database)
        let item = try self.file(store, "Reply to Maya")
        try store.addNote(item.id, text: "Logged", by: "cli")
        XCTAssertTrue(try changes(database).contains { $0.recordID == item.id && $0.field == "added_notes" })
    }

    // MARK: S3

    func testCreateStampsNodeAndAgent() async throws {
        let database = try fresh()
        let before = try changes(database).count
        let store = TaskStore(database: database)
        let item = try file(store, "Reply to Maya", agent: AgentID("agent_x"))
        let log = Array(try changes(database).dropFirst(before))
        let sets = log.filter { $0.recordID == item.id && $0.op == .set }
        XCTAssertEqual(Set(sets.map(\.field)), Self.inboxFields)
        XCTAssertEqual(sets.count, Self.inboxFields.count)
        let node = try node(database)
        XCTAssertTrue(log.allSatisfy { $0.nodeID == node && $0.agentID == "agent_x" })
        // The row carries the same node and agent, written by the same transaction.
        let row = try database.read { try $0.rows("SELECT node_id, agent_id FROM task_suggestions WHERE id = ?", [item.id]) }.first
        XCTAssertEqual(row?[0] as? String, node)
        XCTAssertEqual(row?[1] as? String, "agent_x")
    }

    // MARK: S4

    func testEditLogsOnlyChangedField() async throws {
        let database = try fresh()
        let store = TaskStore(database: database)
        let item = try file(store, "Reply to Maya", due: "Friday")
        let title = try version(database, SyncLog.inboxItem, item.id, "title")
        let notes = try version(database, SyncLog.inboxItem, item.id, "notes")
        let due = try XCTUnwrap(version(database, SyncLog.inboxItem, item.id, "due"))
        let count = try changes(database).count

        // The same key from the same watcher updates the item; only the due date differs.
        _ = store.file([TaskSuggestion.Draft(key: "Reply to Maya", title: "Reply to Maya", due: "Monday")], automation: "gmail-watch", name: "Gmail")
        XCTAssertEqual(store.suggestions.first?.due, "Monday")

        let new = Array(try changes(database).dropFirst(count))
        XCTAssertEqual(new.map(\.field), ["due"])
        XCTAssertEqual(new.first?.op, .set)
        XCTAssertEqual(new.first?.value, "\"Monday\"")
        XCTAssertGreaterThan(try XCTUnwrap(version(database, SyncLog.inboxItem, item.id, "due")), due)
        XCTAssertEqual(try version(database, SyncLog.inboxItem, item.id, "title"), title)
        XCTAssertEqual(try version(database, SyncLog.inboxItem, item.id, "notes"), notes)
    }

    // MARK: S5

    func testNoOpWriteLogsNothing() async throws {
        let database = try fresh()
        let store = TaskStore(database: database)
        let item = try file(store, "Reply to Maya", due: "Friday")
        let count = try changes(database).count
        // A new url makes `fill` write the row; the due date it passes is the one the item has.
        XCTAssertNotNil(store.fill(item.id, url: URL(string: "https://mail.example/1"), due: "Friday", notes: nil))
        let filled = Array(try changes(database).dropFirst(count))
        XCTAssertEqual(Set(filled.filter { $0.op == .set }.map(\.field)), ["url"])
        let afterFill = try changes(database).count
        try database.write { db in
            try db.execute("UPDATE task_suggestions SET due = due, title = title WHERE id = ?", [item.id])
            try SyncLog.record(db)
        }
        XCTAssertEqual(try changes(database).count, afterFill)
    }

    // MARK: S6

    func testNotesAppend() async throws {
        let database = try fresh()
        let store = TaskStore(database: database)
        let item = try file(store, "Reply to Maya")
        let versions = try Self.inboxFields.map { try version(database, SyncLog.inboxItem, item.id, $0) }
        let count = try changes(database).count

        try store.addNote(item.id, text: "First", by: "cli")
        try store.addNote(item.id, text: "Second", by: "agent:mcp")

        let new = Array(try changes(database).dropFirst(count))
        XCTAssertEqual(new.map(\.op), [.append, .append])
        XCTAssertEqual(new.map(\.field), ["added_notes", "added_notes"])
        let entries = new.compactMap(\.entry)
        XCTAssertEqual(Set(entries).count, 2)
        XCTAssertTrue(new[0].value.contains("First") && new[1].value.contains("Second"))
        XCTAssertEqual(try Self.inboxFields.map { try version(database, SyncLog.inboxItem, item.id, $0) }, versions)
    }

    // MARK: S7

    func testDeleteLeavesTombstone() async throws {
        let database = try fresh()
        let tasks = TaskStore(database: database)
        let notifications = NotificationStore(database: database, now: { Date(timeIntervalSince1970: 1_000_000) })
        let agents = AgentRegistry(database: database)
        let memory = EntityMemoryStore(database: database)

        let item = try file(tasks, "Reply to Maya")
        let notification = try XCTUnwrap(notifications.add(NotificationDraft(title: "Old")))
        database.waitForPendingWrites()
        let agent = try agents.create(name: "Scout", agentCli: "claude")
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let claim = try XCTUnwrap(memory.claims(of: "person:maya").first)

        try tasks.done(item.id)
        // Notifications are removed only by age.
        NotificationStore(database: database, now: { Date(timeIntervalSince1970: 1_000_000 + NotificationStore.retention + 60) }).prune()
        database.waitForPendingWrites()
        try agents.delete(agent.id)
        XCTAssertTrue(memory.forgetClaim(claim.id, source: "chat:a"))

        let log = try changes(database)
        for (type, id) in [(SyncLog.inboxItem, item.id), (SyncLog.notification, notification.id), (SyncLog.agent, agent.id),
                           (SyncLog.memoryClaim, claim.ref)] {
            XCTAssertEqual(log.filter { $0.recordType == type && $0.recordID == id && $0.op == .delete }.count, 1, "\(type) \(id)")
            let rows = try database.read { try $0.rows("SELECT field, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) }
            let tombstone = try XCTUnwrap(rows.first { ($0[0] as? String) == "" }?[1] as? String, "\(type) has a tombstone")
            let fields = rows.filter { ($0[0] as? String) != "" }.compactMap { $0[1] as? String }
            XCTAssertFalse(fields.isEmpty, type)
            XCTAssertTrue(fields.allSatisfy { $0 < tombstone }, "\(type) tombstone is above every field version")
        }
    }

    // MARK: S8

    func testRollbackKeepsNoLog() async throws {
        let database = try fresh()
        let before = try changes(database)
        let last = try database.read { try $0.rows("SELECT sequence FROM sync_clock") }.first?[0] as? Int64 ?? 0
        struct Boom: Error {}
        XCTAssertThrowsError(try database.write { db in
            try db.execute("""
                INSERT INTO notification_items(id, created, source, type, title, summary, description) VALUES('n1', 1, 'system', 'other', 'T', '', '')
                """)
            try SyncLog.record(db)
            throw Boom()
        })
        XCTAssertEqual(try changes(database), before)
        let rolledBack = await NotificationStore(database: database).get("n1")
        XCTAssertNil(rolledBack)
        XCTAssertEqual(try database.read { try $0.rows("SELECT COUNT(*) FROM sync_dirty") }.first?[0] as? Int64, 0)

        let item = try file(TaskStore(database: database), "Reply to Maya")
        let next = Array(try changes(database).dropFirst(before.count))
        XCTAssertEqual(next.first?.id, Change.id(node: try node(database), sequence: last + 1))
        XCTAssertTrue(next.allSatisfy { $0.recordID == item.id })
    }

    // MARK: S9 is FieldVersionTests in IronPetKitTests.

    // MARK: S10

    func testInboxIdsAreDeviceSafe() async throws {
        // Each simulated node files "Reply to Maya" with its own random digits and an empty inbox.
        var ids = Set<String>()
        for _ in 0..<10_000 {
            let id = RecordID.make(.inbox, taken: { _ in false })
            XCTAssertEqual(RecordID.parse(id)?.kind, .inbox)
            ids.insert(id)
        }
        XCTAssertEqual(ids.count, 10_000)

        let database = try fresh()
        let store = TaskStore(database: database)
        let filed = try file(store, "Reply to Maya")
        XCTAssertEqual(RecordID.parse(filed.id)?.kind, .inbox)

        // An item from before keeps its slug id, and the store and the API (which the CLI calls) still find it.
        try database.write { db in
            try db.execute("""
                INSERT INTO task_suggestions(id, title, notes, automation, automation_name, created) VALUES('reply-to-sam', 'Reply to Sam', '', 'gmail-watch', 'Gmail', 1)
                """)
        }
        store.reload()
        XCTAssertEqual(store.item(named: "reply-to-sam", scopes: store.agentScopes)?.title, "Reply to Sam")
        let api = TasksAPI(store: store)
        guard case .success = TaskJSON.call(api, "get", ["id": "reply-to-sam"], by: "cli") else { return XCTFail("the CLI did not find reply-to-sam") }
        try api.addNote("reply-to-sam", text: "Still waiting", by: "cli")
        XCTAssertEqual(api.notes(for: "reply-to-sam").map(\.text), ["Still waiting"])
        XCTAssertEqual(try api.resolve(ResolveSuggestionRequest(id: "reply-to-sam", reason: "Sam answered")).id, "reply-to-sam")
    }

    // MARK: S11

    func testRestartContinuesSequence() async throws {
        let file = dir.appendingPathComponent("ironpet.db")
        var first: [Change] = []
        var clock: FieldVersion?
        do {
            let database = try Database(path: file, migrations: AppMigrations.all)
            _ = try self.file(TaskStore(database: database), "Reply to Maya")
            first = try changes(database)
            clock = try database.read { try $0.rows("SELECT version FROM sync_clock") }.first.flatMap { ($0[0] as? String).flatMap(FieldVersion.init) }
        }
        let database = try Database(path: file, migrations: AppMigrations.all)
        XCTAssertEqual(try changes(database), first)
        _ = try self.file(TaskStore(database: database), "Reply to Sam")
        let all = try changes(database)
        XCTAssertGreaterThan(all.count, first.count)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "no change id repeats")
        let node = try node(database)
        XCTAssertEqual(all.map(\.id), (1...all.count).map { Change.id(node: node, sequence: Int64($0)) })
        let later = all.dropFirst(first.count).map(\.version)
        XCTAssertTrue(later.allSatisfy { $0 > clock! })
    }

    // MARK: Memory and agents

    func testAgentEditsAreFieldLevel() async throws {
        let database = try fresh()
        let agents = AgentRegistry(database: database)
        let count = try changes(database).count
        try agents.update(AgentRegistry.chatAgentID, AgentRecordPatch(name: "Casper"))
        let all = Array(try changes(database).dropFirst(count))
        // The rename also logs the pet record, which has its own tests (`SyncPetTests`).
        XCTAssertEqual(Set(all.filter { $0.recordType == SyncLog.pet }.map(\.field)), ["name", "sprite"])
        let new = all.filter { $0.recordType == SyncLog.agent }
        XCTAssertEqual(Set(new.map(\.field)), ["name", "updated"])
        XCTAssertTrue(new.allSatisfy { $0.recordID == "\(try! node(database))/agent_default" })
        XCTAssertTrue(new.allSatisfy { $0.agentID == "\(try! node(database))/agent_default" }, "agent 1 has one id in the log")
    }

    func testMemoryUndoRevivesAClaimAboveItsTombstone() async throws {
        let database = try fresh()
        let memory = EntityMemoryStore(database: database)
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let claim = try XCTUnwrap(memory.claims(of: "person:maya").first)
        XCTAssertTrue(memory.forgetClaim(claim.id, source: "chat:a"))
        let tombstone = try XCTUnwrap(version(database, SyncLog.memoryClaim, claim.ref, ""))
        let change = try XCTUnwrap(memory.recentChanges(limit: 1).first)
        _ = try memory.undo(change).get()
        XCTAssertEqual(memory.claims(of: "person:maya").map(\.ref), [claim.ref])
        let entity = try XCTUnwrap(version(database, SyncLog.memoryClaim, claim.ref, "entity"))
        XCTAssertGreaterThan(entity, tombstone)
    }

    /// Forget Everything keeps the deletes in the log but none of the text the log copied from memory.
    func testForgetEverythingDropsMemoryTextFromTheLog() async throws {
        let database = try fresh()
        let memory = EntityMemoryStore(database: database)
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let claim = try XCTUnwrap(memory.claims(of: "person:maya").first)
        memory.forgetEverything()
        let hits = try database.read { db in
            try db.rows("SELECT value FROM sync_changes WHERE value LIKE '%Leads payments%' OR value LIKE '%Maya%'").count
                + db.rows("SELECT value FROM sync_versions WHERE value LIKE '%Leads payments%' OR value LIKE '%Maya%'").count
        }
        XCTAssertEqual(hits, 0)
        XCTAssertNotNil(try version(database, SyncLog.memoryClaim, claim.ref, ""), "the claim keeps its tombstone")
        XCTAssertNotNil(try version(database, SyncLog.memoryEntity, "person:maya", ""), "the page keeps its tombstone")
    }

    /// The `get` tool reads an inbox item by its `inbox_` id and by the slug of an item filed before.
    func testGetReadsInboxIdsAndOldSlugs() async throws {
        let database = try fresh()
        let store = TaskStore(database: database)
        let filed = try file(store, "Reply to Maya")
        try database.write { db in
            try db.execute("""
                INSERT INTO task_suggestions(id, title, notes, automation, automation_name, created) VALUES('reply-to-sam', 'Reply to Sam', '', 'gmail-watch', 'Gmail', 1)
                """)
        }
        store.reload()
        let api = TasksAPI(store: store)
        let resolver = RecordResolver(refs: RecordRefs(database: database))
        for (id, title) in [(filed.id, "Reply to Maya"), ("reply-to-sam", "Reply to Sam")] {
            let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                                                   "params": ["name": "get", "arguments": ["id": id]]])
            let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: api, records: resolver)
            let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, false, id)
            let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first)?["text"] as? String)
            XCTAssertTrue(text.contains(title), text)
        }
    }

    /// An inbox write over MCP is logged under the agent that called the tool.
    func testMCPInboxWriteNamesTheCallingAgent() async throws {
        let database = try fresh()
        let api = TasksAPI(store: TaskStore(database: database))
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "inbox_add", "arguments": ["id": "mail:1", "title": "Call Ana", "origin": ["kind": "email", "ref": "mail:1", "reason": "asked"]]],
        ])
        _ = await MCPEndpoint.handle(body, automations: nil, tasks: api, agent: "agent_x")
        let item = try XCTUnwrap(api.suggestions.first)
        let logged = try changes(database).filter { $0.recordID == item.id }
        XCTAssertFalse(logged.isEmpty)
        XCTAssertTrue(logged.allSatisfy { $0.agentID == "agent_x" }, "\(logged.map(\.agentID))")
    }

    /// A link from a page whose name holds a `|` is still logged.
    func testLinkFromAPageNamedWithABarIsLogged() async throws {
        let database = try fresh()
        let memory = EntityMemoryStore(database: database)
        _ = try memory.remember("Owns the API", scope: .people, person: "Web | Platform", source: "chat:a").get()
        _ = try memory.remember("Works on payments", scope: .people, person: "Maya", source: "chat:a").get()
        let from = try XCTUnwrap(memory.entities().first { $0.id.contains("|") }).id
        XCTAssertTrue(memory.link(from: from, to: "person:maya", type: "works_with", source: "chat:a"))
        let key = "\(from)|works_with|person:maya"
        XCTAssertTrue(try changes(database).contains { $0.recordType == SyncLog.memoryLink && $0.recordID == key && $0.field == "count" })
    }
}
