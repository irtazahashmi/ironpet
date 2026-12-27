import XCTest
import IronPetKit
@testable import IronPetCore

/// Peer sync on the Mac (#657): two databases exchange their change logs, and each writes the merged values into its inbox,
/// notification, agent and memory tables without logging them again. Also the agent stamp of notification, agent and memory writes.
@MainActor
final class SyncApplyTests: XCTestCase {
    // MARK: Helpers

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    /// Each database applies every change the other one holds.
    /// The clocks receive at `t0` by default, so the edits a test makes after it keep the order of their times.
    private func sync(_ a: Database, _ b: Database, now: Date? = nil) throws {
        let now = now ?? t0
        let fromA = try changes(a), fromB = try changes(b)
        try a.write { try SyncLog.apply($0, fromB, now: now) }
        try b.write { try SyncLog.apply($0, fromA, now: now) }
    }

    /// The rows a merge can touch, to compare two databases or one database before and after.
    private func snapshot(_ database: Database, log: Bool = true) throws -> [String] {
        let queries = [
            "SELECT id, title, due, notes, url, meeting, automation, automation_name, created FROM task_suggestions ORDER BY id",
            "SELECT suggestion, kind, ref, url, label, entry FROM task_suggestion_sources ORDER BY suggestion, entry",
            "SELECT item, at, by, text, entry FROM task_suggestion_notes ORDER BY item, entry",
            "SELECT id, created, source, type, title, summary, description, read FROM notification_items ORDER BY id",
            "SELECT notification, position, kind, ref, label FROM notification_links ORDER BY notification, position",
            "SELECT type, name, aliases, identifiers, mentions, ref, sources FROM memory_entities ORDER BY id",
            "SELECT entity, text, date, sources, pinned, work, ref, invalid_at IS NULL FROM memory_claims ORDER BY ref",
        ] + (log ? ["SELECT id FROM sync_changes ORDER BY id", "SELECT record_type, record_id, field, version, value FROM sync_versions ORDER BY 1, 2, 3",
                    "SELECT version, sequence FROM sync_clock"] : [])
        return try database.read { db in
            try queries.flatMap { query in try db.rows(query).map { $0.map { "\($0 ?? "nil")" }.joined(separator: "|") } }
        }
    }

    private func file(_ store: TaskStore, _ title: String, due: String? = nil) throws -> TaskSuggestion {
        try XCTUnwrap(store.file([TaskSuggestion.Draft(key: title, title: title, due: due)], automation: "gmail-watch", name: "Gmail").first?.item)
    }

    /// Changes one column of an item by hand and logs it, at `now`.
    private func edit(_ database: Database, _ id: String, _ column: String, _ value: String, at now: Date) throws {
        try database.write { db in
            try db.execute("UPDATE task_suggestions SET \(column) = ? WHERE id = ?", [value, id])
            try SyncLog.record(db, now: now)
        }
    }

    private func item(_ database: Database, _ id: String) throws -> [String: String]? {
        try database.read { try $0.rows("SELECT title, due FROM task_suggestions WHERE id = ?", [id]) }.first.map {
            ["title": $0[0] as? String ?? "", "due": $0[1] as? String ?? ""]
        }
    }

    // After the real clock, which a fresh database's baseline already used, so the times a test gives order its edits.
    private let t0 = Date(timeIntervalSinceNow: 3_600)

    // MARK: Scenarios

    func testDifferentFieldsChangedOnTwoMacsAreBothKept() async throws {
        let a = try fresh(), b = try fresh()
        let created = try file(TaskStore(database: a, now: { self.t0 }), "Reply to Maya", due: "Friday")
        try sync(a, b)
        XCTAssertEqual(try item(b, created.id), ["title": "Reply to Maya", "due": "Friday"])

        try edit(a, created.id, "due", "Monday", at: t0 + 60)
        try edit(b, created.id, "title", "Reply to Maya today", at: t0 + 60)
        try sync(a, b)
        for database in [a, b] {
            XCTAssertEqual(try item(database, created.id), ["title": "Reply to Maya today", "due": "Monday"])
        }
        XCTAssertEqual(try snapshot(a, log: false), try snapshot(b, log: false))
    }

    func testTheSameFieldEndsWithTheLaterVersionOnBoth() async throws {
        let a = try fresh(), b = try fresh()
        let created = try file(TaskStore(database: a, now: { self.t0 }), "Reply to Maya", due: "Friday")
        try sync(a, b)
        try edit(b, created.id, "due", "Tuesday", at: t0 + 120)
        try edit(a, created.id, "due", "Monday", at: t0 + 60)
        try sync(a, b)
        XCTAssertEqual(try item(a, created.id)?["due"], "Tuesday")
        XCTAssertEqual(try item(b, created.id)?["due"], "Tuesday")
    }

    func testADeleteBeatsAnEarlierEditAndDropsALaterOne() async throws {
        let a = try fresh(), b = try fresh()
        let store = TaskStore(database: a, now: { self.t0 + 120 })
        let first = try file(TaskStore(database: a, now: { self.t0 }), "Reply to Maya")
        let second = try file(TaskStore(database: a, now: { self.t0 }), "Book the venue")
        try sync(a, b)

        // An edit before the delete: the record is gone on both, whichever applies first.
        try edit(b, first.id, "due", "Monday", at: t0 + 60)
        store.reload()
        try store.done(first.id)
        // An edit after the delete: dropped, so the item does not come back.
        try store.done(second.id)
        try edit(b, second.id, "due", "Monday", at: t0 + 600)
        try sync(a, b)

        for database in [a, b] {
            XCTAssertNil(try item(database, first.id))
            XCTAssertNil(try item(database, second.id))
        }
        let later = try changes(a).first { $0.recordID == second.id && $0.field == "due" && $0.nodeID == (try? self.node(b)) }
        XCTAssertNotNil(later, "the dropped edit is recorded, so it is not sent again")
    }

    func testABatchAppliedTwiceChangesNothing() async throws {
        let a = try fresh(), b = try fresh()
        let tasks = TaskStore(database: a, now: { self.t0 })
        let created = try file(tasks, "Reply to Maya", due: "Friday")
        try tasks.addNote(created.id, text: "She asked twice", by: "cli")
        _ = NotificationStore(database: a).add(NotificationDraft(title: "Build failed", links: [NotificationLink(.thread, "chat_1")]))
        _ = try EntityMemoryStore(database: a).remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let batch = try changes(a)
        try b.write { try SyncLog.apply($0, batch, now: self.t0) }
        let before = try snapshot(b)
        let again = try b.write { try SyncLog.apply($0, batch, now: self.t0 + 60) }
        XCTAssertEqual(again?.recorded.count, 0)
        XCTAssertEqual(try snapshot(b), before)
    }

    func testAnAppliedChangeShowsInTheTableAndIsNotLoggedAgain() async throws {
        let a = try fresh(), b = try fresh()
        let nodeB = try node(b)
        let tasks = TaskStore(database: a, now: { self.t0 })
        let created = try file(tasks, "Reply to Maya", due: "Friday")
        try tasks.addNote(created.id, text: "She asked twice", by: "cli")
        try sync(a, b)

        let local = { try self.changes(b).filter { $0.nodeID == nodeB } }
        let count = try local().count
        let mirror = TaskStore(database: b)
        XCTAssertEqual(mirror.suggestions.map(\.title), ["Reply to Maya"])
        XCTAssertEqual(mirror.suggestions.first?.sources.map(\.label), ["Gmail"])
        XCTAssertEqual(mirror.notes(for: created.id).map(\.text), ["She asked twice"])
        XCTAssertEqual(try local().count, count, "applying logs nothing of this node's")

        // A later local edit logs only what it changed: the source and note from the other Mac keep their entry ids.
        try edit(b, created.id, "due", "Monday", at: t0 + 60)
        let new = try local().dropFirst(count)
        XCTAssertEqual(new.map(\.field), ["due"])
        mirror.reload()
        XCTAssertNotNil(mirror.fill(created.id, url: nil, due: "Monday", notes: "Call first"))
        XCTAssertEqual(try local().dropFirst(count).map(\.field), ["due", "notes"],
                       "the source keeps its entry id when the store rewrites the sources")
    }

    func testAnItemFromThePhoneIsFiledAsAnAgentsItem() async throws {
        let b = try fresh()
        let phone = "node_phone"
        func change(_ sequence: Int64, _ field: String, _ value: String) -> Change {
            Change(id: Change.id(node: phone, sequence: sequence), recordType: SyncLog.inboxItem, recordID: "phone-1", field: field, op: .set,
                   value: value, version: FieldVersion(wallMs: 1_796_400_000_000, counter: Int(sequence), node: phone), nodeID: phone,
                   agentID: "\(phone)/agent_default")
        }
        try b.write { try SyncLog.apply($0, [change(1, "title", "\"Buy milk\""), change(2, "due", "null"), change(3, "notes", "\"\"")]) }
        let row = try b.read { try $0.rows("SELECT title, automation, node_id, agent_id FROM task_suggestions WHERE id = 'phone-1'") }.first
        XCTAssertEqual(row?[0] as? String, "Buy milk")
        XCTAssertEqual(row?[1] as? String, "agent:agent")
        XCTAssertEqual(row?[2] as? String, phone)
        XCTAssertEqual(row?[3] as? String, "\(phone)/agent_default")
        XCTAssertEqual(TaskStore(database: b).suggestions.map(\.id), ["phone-1"])
    }

    /// Rows a push kept before the merge engine (`sync_changes` only) are merged once by migration 614.
    func testMigration614MergesRowsAPushKeptBeforeTheEngine() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-614-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ironpet.db")
        let phone = "node_phone"
        let version = FieldVersion(wallMs: Int64(t0.timeIntervalSince1970 * 1000), counter: 0, node: phone)
        let kept = Change(id: Change.id(node: phone, sequence: 1), recordType: SyncLog.inboxItem, recordID: "phone-1", field: "title",
                          op: .set, value: "\"Buy milk\"", version: version, nodeID: phone, agentID: "\(phone)/agent_default")
        var localCount = 0
        do {
            let old = try Database(path: file, migrations: AppMigrations.all.filter { $0.version <= 613 })
            localCount = try changes(old).count
            // What the exchange's stand-in wrote: the row, and nothing else.
            try old.write { db in
                try db.execute("""
                    INSERT INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
                    VALUES(?, ?, 1, ?, ?, ?, 'set', NULL, ?, ?, ?, 0)
                    """, [kept.id, phone, kept.recordType, kept.recordID, kept.field, kept.value, version.description, kept.agentID])
            }
        }
        let database = try Database(path: file, migrations: AppMigrations.all)
        XCTAssertEqual(database.schemaVersion, AppMigrations.latestVersion)
        XCTAssertEqual(TaskStore(database: database).suggestions.map(\.title), ["Buy milk"])
        XCTAssertEqual(try database.read { try SyncLog.version($0, SyncLog.inboxItem, "phone-1", "title") }, version)
        let log = try changes(database)
        XCTAssertEqual(log.count, localCount + 1, "the kept row is not logged twice, and nothing is logged as this Mac's")
    }

    /// A replay of rows that were merged already writes no table, version or log row, and leaves no mark to log later.
    func testReplayingMergedRowsChangesNothing() async throws {
        let a = try fresh(), b = try fresh()
        let tasks = TaskStore(database: a, now: { self.t0 })
        let created = try file(tasks, "Reply to Maya", due: "Friday")
        try tasks.addNote(created.id, text: "She asked twice", by: "cli")
        let gone = try file(tasks, "Book the venue")
        try tasks.done(gone.id)
        _ = try AgentRegistry(database: a).create(name: "Helper", agentCli: "claude")
        _ = try EntityMemoryStore(database: a).remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        try sync(a, b)
        try edit(b, created.id, "due", "Monday", at: t0 + 60)

        func agentNumbers(_ database: Database) throws -> [String] {
            try database.read { db in
                try db.rows("SELECT id, number FROM agents ORDER BY id").map { "\($0[0] ?? "")|\($0[1] ?? "")" }
            }
        }
        let before = try snapshot(b, log: false), agents = try agentNumbers(b)
        let versions = try b.read { try $0.rows("SELECT record_type, record_id, field, version, value FROM sync_versions ORDER BY 1, 2, 3") }.count
        let count = try changes(b).count
        try b.write { try SyncLog.replayKept($0) }
        XCTAssertEqual(try snapshot(b, log: false), before)
        XCTAssertEqual(try agentNumbers(b), agents)
        XCTAssertEqual(try changes(b).count, count)
        XCTAssertEqual(try b.read { try $0.rows("SELECT 1 FROM sync_versions") }.count, versions)
        XCTAssertEqual(try b.read { try $0.rows("SELECT 1 FROM sync_dirty") }.count, 0)
        XCTAssertEqual(try item(b, created.id)?["due"], "Monday", "the later local edit stays")
    }

    // MARK: Notifications, agents, memory

    func testNotificationsAgentsAndMemorySyncBetweenMacs() async throws {
        let a = try fresh(), b = try fresh()
        let nodeA = try node(a)
        let notifications = NotificationStore(database: a)
        let note = try XCTUnwrap(notifications.add(NotificationDraft(title: "Build failed", links: [NotificationLink(.thread, "chat_1")])))
        a.waitForPendingWrites()
        let agents = AgentRegistry(database: a)
        let helper = try agents.create(name: "Helper", agentCli: "claude")
        let memory = EntityMemoryStore(database: a)
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let claim = try XCTUnwrap(memory.claims(of: "person:maya").first)
        try sync(a, b)

        let synced = await NotificationStore(database: b).get(note.id)
        XCTAssertEqual(synced?.links.map(\.ref), ["chat_1"])
        let registry = AgentRegistry(database: b)
        XCTAssertEqual(registry.get(helper.id)?.name, "Helper")
        // Agent 1 of the other Mac is an agent of its own here, under a number this Mac had free.
        let theirs = try XCTUnwrap(registry.get("\(nodeA)/agent_default"))
        XCTAssertEqual(Set(registry.list().map(\.number)).count, registry.list().count, "numbers stay unique")
        XCTAssertNotEqual(theirs.number, 1)
        XCTAssertEqual(registry.get(AgentID.default.rawValue)?.number, 1)
        XCTAssertEqual(EntityMemoryStore(database: b).claims(of: "person:maya").map(\.ref), [claim.ref])
        XCTAssertEqual(MemoryIndex(database: b).search("payments", kinds: [.note]).map(\.title), ["Person · Maya"], "memory_search finds the fact")

        // Marking read and forgetting on one Mac reach the other.
        notifications.markRead(note.id)
        a.waitForPendingWrites()
        _ = memory.forget("payments", scope: .people, person: "Maya", project: nil, entity: nil, source: "chat:a")
        try agents.delete(helper.id)
        try sync(a, b)
        let syncedRead = await NotificationStore(database: b).get(note.id)
        XCTAssertNotNil(syncedRead?.read)
        XCTAssertTrue(EntityMemoryStore(database: b).claims(of: "person:maya").isEmpty)
        XCTAssertTrue(MemoryIndex(database: b).search("payments", kinds: [.note]).isEmpty, "a forgotten fact leaves the search index")
        XCTAssertNil(AgentRegistry(database: b).get(helper.id))
        XCTAssertNotNil(AgentRegistry(database: b).get(AgentID.default.rawValue))
    }

    /// A page merge moves the facts and deletes the merged page. The other Mac ends with the same facts, whether the delete comes in
    /// the same batch as the moves or before them.
    func testAPageMergeReachesTheOtherMac() async throws {
        for split in [false, true] {
            let a = try fresh(), b = try fresh()
            let memory = EntityMemoryStore(database: a)
            _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
            _ = try memory.remember("Lives in Lisbon", scope: .people, person: "Maya Kovac", source: "chat:a").get()
            try sync(a, b)
            let before = try changes(a).count
            _ = try memory.mergePages(["person:maya kovac"], into: "person:maya").get()
            let merge = Array(try changes(a).dropFirst(before))
            if split {
                let deletes = merge.filter { $0.op == .delete && $0.recordType == SyncLog.memoryEntity }
                XCTAssertFalse(deletes.isEmpty)
                try b.write { try SyncLog.apply($0, deletes, now: t0) }
            }
            try b.write { try SyncLog.apply($0, merge, now: t0) }

            func facts(_ database: Database) -> [String] { EntityMemoryStore(database: database).claims(of: "person:maya").map(\.text).sorted() }
            XCTAssertEqual(facts(b), facts(a), "split: \(split)")
            XCTAssertEqual(facts(b), ["Leads payments", "Lives in Lisbon"], "split: \(split)")
            XCTAssertEqual(MemoryIndex(database: b).search("Lisbon", kinds: [.note]).map(\.title), ["Person · Maya"], "split: \(split)")
            let pages = try b.read { try $0.rows("SELECT id FROM memory_entities WHERE id = 'person:maya kovac'") }
            XCTAssertTrue(pages.isEmpty, "split: \(split)")
        }
    }

    /// Two Macs merge pages at once: one deletes a page the other moves a fact and a link onto. Both end with the same valid facts
    /// and links: what landed on the deleted page goes with it.
    func testConcurrentPageMergesEndTheSame() async throws {
        let a = try fresh(), b = try fresh()
        let memoryA = EntityMemoryStore(database: a)
        _ = try memoryA.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        _ = try memoryA.remember("Lives in Lisbon", scope: .people, person: "Kovac", source: "chat:a").get()
        _ = try memoryA.remember("Plays chess", scope: .people, person: "Sam", source: "chat:a").get()
        try sync(a, b)

        _ = try memoryA.mergePages(["person:kovac"], into: "person:maya").get()
        let memoryB = EntityMemoryStore(database: b)
        _ = try memoryB.mergePages(["person:sam"], into: "person:kovac").get()
        XCTAssertTrue(memoryB.link(from: "person:kovac", to: "person:maya", type: "works_with", source: "chat:b"))
        try sync(a, b)

        func state(_ database: Database) throws -> [String] {
            try database.read { db in
                try db.rows("SELECT entity, text FROM memory_claims WHERE invalid_at IS NULL ORDER BY text").map { "\($0[0] ?? "")|\($0[1] ?? "")" }
                    + db.rows("SELECT from_entity, type, to_entity FROM memory_links ORDER BY 1, 2, 3").map { "\($0[0] ?? "")|\($0[1] ?? "")|\($0[2] ?? "")" }
            }
        }
        XCTAssertEqual(try state(a), try state(b))
        XCTAssertTrue(try state(a).contains("person:maya|Lives in Lisbon"))
    }

    // MARK: Memory records made again

    private func page(_ database: Database, _ id: String) throws -> String? {
        try database.read { try $0.rows("SELECT name FROM memory_entities WHERE id = ?", [id]) }.first?.first as? String
    }

    /// Writes a page row by hand and logs it, at `now`: nil deletes it.
    private func writePage(_ database: Database, _ id: String, name: String?, at now: Date) throws {
        try database.write { db in
            if let name, try !db.rows("SELECT 1 FROM memory_entities WHERE id = ?", [id]).isEmpty {
                try db.execute("UPDATE memory_entities SET name = ? WHERE id = ?", [name, id])
            } else if let name {
                try db.execute("""
                    INSERT INTO memory_entities(id, type, name, aliases, identifiers, mentions, ref, sources) VALUES(?, 'person', ?, '', '', 0, NULL, '')
                    """, [id, name])
            } else {
                try db.execute("DELETE FROM memory_entities WHERE id = ?", [id])
            }
            try SyncLog.record(db, now: now)
        }
    }

    /// A page deleted and then made again under the same id is back on the other Mac. One edit from a Mac that had not seen the
    /// delete leaves it deleted on both.
    func testAMemoryPageMadeAgainComesBackAndAStrayEditDoesNot() async throws {
        let a = try fresh(), b = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        try sync(a, b)
        XCTAssertEqual(try page(b, "person:sam"), "Sam")

        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        try writePage(b, "person:sam", name: "Sam Lee", at: t0 + 120)
        try sync(a, b, now: t0 + 180)
        XCTAssertNil(try page(a, "person:sam"))
        XCTAssertNil(try page(b, "person:sam"))
        XCTAssertEqual(try snapshot(a, log: false), try snapshot(b, log: false))

        try writePage(a, "person:sam", name: "Sam", at: t0 + 240)
        try sync(a, b, now: t0 + 300)
        XCTAssertEqual(try page(a, "person:sam"), "Sam")
        XCTAssertEqual(try page(b, "person:sam"), "Sam")
        XCTAssertEqual(try snapshot(a, log: false), try snapshot(b, log: false))
    }

    /// A link and a fact one Mac added to a page another Mac had deleted stay gone once that page is made again, on every Mac and
    /// whichever order the delete, the edits and the re-create arrive in: they were edits to the deleted page.
    func testALinkAndAFactOnADeletedPageStayGoneWhenThePageIsMadeAgain() async throws {
        let a = try fresh(), b = try fresh(), c = try fresh(), d = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        try writePage(a, "person:kim", name: "Kim", at: t0)
        for other in [b, c, d] { try sync(a, other) }

        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        let deleted = try changes(a)
        try b.write { db in
            try db.execute("""
                INSERT INTO memory_links(from_entity, to_entity, type, first_seen, last_seen, count, sources)
                VALUES('person:sam', 'person:kim', 'knows', ?, ?, 1, 'chat:b')
                """, [(t0 + 120).timeIntervalSince1970, (t0 + 120).timeIntervalSince1970])
            try SyncLog.record(db, now: self.t0 + 120)
        }
        _ = try EntityMemoryStore(database: b).remember("Plays chess", scope: .people, person: "Sam", source: "chat:b").get()
        try writePage(a, "person:sam", name: "Sam", at: t0 + 240)

        // c sees the delete, then the link while the page is deleted, then the re-create. d sees the link first.
        try c.write { try SyncLog.apply($0, deleted, now: self.t0 + 300) }
        try c.write { try SyncLog.apply($0, try self.changes(b), now: self.t0 + 300) }
        try c.write { try SyncLog.apply($0, try self.changes(a), now: self.t0 + 300) }
        try d.write { try SyncLog.apply($0, try self.changes(b), now: self.t0 + 300) }
        try d.write { try SyncLog.apply($0, try self.changes(a), now: self.t0 + 300) }
        try sync(a, b, now: t0 + 300)

        func links(_ database: Database) throws -> [String] {
            try database.read { try $0.rows("SELECT from_entity, type, to_entity FROM memory_links ORDER BY 1, 2, 3") }.map { "\($0[0] ?? "")|\($0[1] ?? "")|\($0[2] ?? "")" }
        }
        for (name, database) in [("a", a), ("b", b), ("c", c), ("d", d)] {
            XCTAssertEqual(try page(database, "person:sam"), "Sam", name)
            XCTAssertEqual(try links(database), [], name)
            XCTAssertTrue(EntityMemoryStore(database: database).claims(of: "person:sam").isEmpty, name)
            XCTAssertEqual(try snapshot(database, log: false), try snapshot(a, log: false), name)
        }
    }

    /// A fact that was invalid before sync has no log rows. Making its page again on another Mac leaves it invalid.
    func testAPageMadeAgainLeavesAnUnloggedOldFactInvalid() async throws {
        let a = try fresh(), b = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        try sync(a, b)
        try b.write { db in
            try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, ref) VALUES('person:sam', 'Old fact', '', '', 1, 0, 'claim_old')")
            try SyncLog.record(db, now: self.t0 + 30)
        }
        XCTAssertEqual(try b.read { try $0.rows("SELECT COUNT(*) FROM sync_versions WHERE record_id = 'claim_old'") }.first?.first as? Int64, 0)
        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        try sync(a, b, now: t0 + 60)
        try writePage(a, "person:sam", name: "Sam", at: t0 + 120)
        try sync(a, b, now: t0 + 120)
        XCTAssertEqual(try b.read { try $0.rows("SELECT invalid_at IS NULL FROM memory_claims WHERE ref = 'claim_old'") }.first?.first as? Int64, 0)
    }

    /// A fact added to a page by a Mac that had not seen its delete leaves the same rows on both Macs: the fact, invalid, and the
    /// page kept for its history.
    func testAFactOnADeletedPageLeavesTheSameRowsOnBothMacs() async throws {
        let a = try fresh(), b = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        try sync(a, b)
        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        _ = try EntityMemoryStore(database: b).remember("Plays chess", scope: .people, person: "Sam", source: "chat:b").get()
        try sync(a, b, now: t0 + 120)
        XCTAssertEqual(try snapshot(a, log: false), try snapshot(b, log: false))
        XCTAssertTrue(EntityMemoryStore(database: a).claims(of: "person:sam").isEmpty)
    }

    /// Facts a Mac adds to a page before it sees the page's delete leave the same page row on every Mac, whether they arrive in one
    /// batch or one at a time.
    func testAPageKeptForItsFactsEndsTheSameInAnyBatching() async throws {
        let a = try fresh(), b = try fresh(), c = try fresh(), d = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        for other in [b, c, d] { try sync(a, other) }
        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        let memory = EntityMemoryStore(database: b)
        _ = try memory.remember("Plays chess", scope: .people, person: "Sam", source: "chat:b").get()
        let first = try changes(b)
        _ = try memory.remember("Lives in Porto", scope: .people, person: "Sam", source: "chat:b2").get()

        // c gets the delete, then b's facts one at a time. d gets them all at once.
        try c.write { try SyncLog.apply($0, try self.changes(a), now: self.t0 + 120) }
        try c.write { try SyncLog.apply($0, first, now: self.t0 + 120) }
        try c.write { try SyncLog.apply($0, try self.changes(b), now: self.t0 + 120) }
        try d.write { try SyncLog.apply($0, try self.changes(a) + self.changes(b), now: self.t0 + 120) }
        try sync(a, b, now: t0 + 120)
        for (name, database) in [("a", a), ("c", c), ("d", d)] {
            XCTAssertEqual(try snapshot(database, log: false), try snapshot(b, log: false), name)
        }
        XCTAssertEqual(try page(c, "person:sam"), "Sam")
    }

    /// A fact moved onto a page by a Mac that had not seen the page's delete brings the page row back on a Mac that had removed it,
    /// though the move logs nothing on the page itself.
    func testAFactMovedOntoADeletedPageBringsItsRowBack() async throws {
        let a = try fresh(), b = try fresh(), c = try fresh()
        try writePage(a, "person:sam", name: "Sam", at: t0)
        try writePage(a, "person:kim", name: "Kim", at: t0)
        _ = try EntityMemoryStore(database: a).remember("Plays chess", scope: .people, person: "Kim", source: "chat:a").get()
        for other in [b, c] { try sync(a, other) }
        try writePage(a, "person:sam", name: nil, at: t0 + 60)
        try b.write { db in
            try db.execute("UPDATE memory_claims SET entity = 'person:sam' WHERE entity = 'person:kim'")
            try SyncLog.record(db, now: self.t0 + 120)
        }
        let moved = try changes(b).filter { $0.recordType == SyncLog.memoryClaim }

        try c.write { try SyncLog.apply($0, try self.changes(a), now: self.t0 + 120) }
        XCTAssertNil(try page(c, "person:sam"))
        try c.write { try SyncLog.apply($0, moved, now: self.t0 + 120) }
        XCTAssertEqual(try page(c, "person:sam"), "Sam")
        let once = try snapshot(c, log: false)
        try c.write { try SyncLog.apply($0, moved, now: self.t0 + 200) }
        try c.write { try SyncLog.apply($0, moved, now: self.t0 + 200, replay: true) }
        XCTAssertEqual(try snapshot(c, log: false), once)
        try sync(a, b, now: t0 + 120)
        XCTAssertEqual(try snapshot(c, log: false), try snapshot(b, log: false), "c")
        XCTAssertEqual(try snapshot(a, log: false), try snapshot(b, log: false), "a")
    }

    /// Undo of Forget on one Mac brings the fact back on the other, in its page and in the search index.
    func testAnUndoneForgetComesBackOnTheOtherMac() async throws {
        let a = try fresh(), b = try fresh()
        let memory = EntityMemoryStore(database: a)
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        let claim = try XCTUnwrap(memory.claims(of: "person:maya").first)
        try sync(a, b)
        XCTAssertTrue(memory.forgetClaim(claim.id, source: "chat:a"))
        try sync(a, b)
        XCTAssertTrue(EntityMemoryStore(database: b).claims(of: "person:maya").isEmpty)

        _ = try memory.undo(try XCTUnwrap(memory.recentChanges(limit: 1).first)).get()
        try sync(a, b)
        XCTAssertEqual(EntityMemoryStore(database: b).claims(of: "person:maya").map(\.text), ["Leads payments"])
        XCTAssertEqual(MemoryIndex(database: b).search("payments", kinds: [.note]).map(\.title), ["Person · Maya"])
    }

    /// A forgotten link value is logged as `null`. Applied to a link that exists, it leaves the column as it is.
    func testANullLinkValueKeepsTheColumn() async throws {
        let a = try fresh(), b = try fresh()
        let memory = EntityMemoryStore(database: a)
        _ = try memory.remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        _ = try memory.remember("Works on ironpet", scope: .people, person: "Sam", source: "chat:a").get()
        XCTAssertTrue(memory.link(from: "person:maya", to: "person:sam", type: "works_with", source: "chat:a"))
        try sync(a, b)
        let nodeA = try node(a)
        let null = Change(id: Change.id(node: nodeA, sequence: 9_999), recordType: SyncLog.memoryLink, recordID: "person:maya|works_with|person:sam",
                          field: "last_seen", op: .set, value: "null",
                          version: FieldVersion(wallMs: Int64(t0.timeIntervalSince1970 * 1000) + 60_000, counter: 0, node: nodeA), nodeID: nodeA, agentID: nil)
        XCTAssertNoThrow(try b.write { try SyncLog.apply($0, [null], now: t0) })
        let row = try b.read { try $0.rows("SELECT last_seen FROM memory_links WHERE from_entity = 'person:maya'") }.first
        XCTAssertNotNil(row?[0] as? Double)
    }

    /// The other Mac's agent 1 takes a new number here. Editing it here logs that number, and its home Mac keeps its own.
    func testEditingASyncedAgentKeepsItsNumberOnItsHomeMac() async throws {
        let a = try fresh(), b = try fresh()
        let nodeA = try node(a)
        try sync(a, b)
        let theirs = try XCTUnwrap(AgentRegistry(database: b).get("\(nodeA)/agent_default"))
        XCTAssertNotEqual(theirs.number, 1)
        _ = try AgentRegistry(database: b).update(theirs.id, AgentRecordPatch(name: "Renamed"))
        try sync(a, b)

        let home = try XCTUnwrap(AgentRegistry(database: a).get(AgentID.default.rawValue))
        XCTAssertNotEqual(home.name, "Renamed", "the home Mac's settings name its agent 1")
        XCTAssertEqual(home.number, 1)
        XCTAssertEqual(AgentRegistry(database: b).get(theirs.id)?.number, theirs.number)
    }

    /// Agent 1 of another Mac is agent 1 here too: it cannot be disabled or deleted, and an `enabled = false` that reaches its home
    /// Mac anyway is not taken.
    func testAnotherMacCannotDisableOrDeleteAgentOne() async throws {
        let a = try fresh(), b = try fresh()
        let nodeA = try node(a)
        try sync(a, b)
        let theirs = "\(nodeA)/agent_default"
        let registry = AgentRegistry(database: b)
        XCTAssertThrowsError(try registry.update(theirs, AgentRecordPatch(enabled: false)))
        XCTAssertThrowsError(try registry.delete(theirs))
        XCTAssertFalse(AgentRecordsAPI(registry: registry).canRemove(theirs))

        try b.write { db in
            try db.execute("UPDATE agents SET enabled = 0 WHERE id = ?", [theirs])
            try SyncLog.record(db, now: t0.addingTimeInterval(60))
        }
        try sync(a, b)
        XCTAssertEqual(AgentRegistry(database: a).get(AgentID.default.rawValue)?.enabled, true)
    }

    /// A phone paired with one Mac reaches the other with its agent. The other Mac never paired it, so it does not remove the agent.
    func testAnotherMacKeepsAPhoneAgentItDidNotPair() async throws {
        let a = try fresh(), b = try fresh()
        let phone = try AgentRegistry(database: a).registerDevice("device_1", name: "iPhone", provider: "openai", model: nil)
        try sync(a, b)
        XCTAssertEqual(AgentRegistry(database: b).get(phone.id)?.deviceID, "device_1")

        AgentRegistry(database: b).prune(devices: [])
        try sync(a, b)
        XCTAssertNotNil(AgentRegistry(database: a).get(phone.id))
        XCTAssertNotNil(AgentRegistry(database: b).get(phone.id))
        AgentRegistry(database: a).prune(devices: [])
        XCTAssertNil(AgentRegistry(database: a).get(phone.id), "the Mac that paired it removes it")
    }

    /// A number this Mac gave out once is not taken by a synced agent, even after its own agent with it was deleted.
    func testASyncedAgentDoesNotReuseADeletedNumber() async throws {
        let a = try fresh(), b = try fresh()
        let theirs = try AgentRegistry(database: a).create(name: "Helper", agentCli: "claude")
        let ours = try AgentRegistry(database: b).create(name: "Gone", agentCli: "claude")
        XCTAssertEqual(theirs.number, ours.number)
        try AgentRegistry(database: b).delete(ours.id)
        try sync(a, b)
        let synced = try XCTUnwrap(AgentRegistry(database: b).get(theirs.id))
        XCTAssertGreaterThan(synced.number, ours.number)
    }

    // MARK: Agent stamp

    func testNotificationAgentAndMemoryWritesCarryTheirAgent() async throws {
        let database = try fresh()
        let other = AgentID("agent_other")
        func last(_ type: String) throws -> Change? { try changes(database).last { $0.recordType == type } }

        let notifications = NotificationStore(database: database)
        notifications.owner = { $0 == "gmail-watch" ? other : nil }
        let raised = try XCTUnwrap(notifications.add(NotificationDraft(source: "gmail-watch", title: "New mail")))
        database.waitForPendingWrites()
        XCTAssertEqual(try last(SyncLog.notification)?.agentID, other.rawValue)
        let row = try database.read { try $0.rows("SELECT agent_id FROM notification_items WHERE id = ?", [raised.id]) }.first
        XCTAssertEqual(row?[0] as? String, other.rawValue)
        _ = notifications.add(NotificationDraft(title: "Named", agent: AgentID("agent_named")))
        database.waitForPendingWrites()
        XCTAssertEqual(try last(SyncLog.notification)?.agentID, "agent_named")
        notifications.markRead(raised.id)
        database.waitForPendingWrites()
        XCTAssertEqual(try last(SyncLog.notification)?.op, .set)
        XCTAssertNil(try last(SyncLog.notification)?.agentID, "the user marks read")

        let records = AgentRecordsAPI(registry: AgentRegistry(database: database))
        guard case .success(let created) = AgentMCP.call("agents_create", ["name": "Helper", "agentCli": "claude"], api: records, agent: other),
              let id = (created as? [String: Any])?["id"] as? String else { return XCTFail("agents_create failed") }
        XCTAssertEqual(try last(SyncLog.agent)?.agentID, other.rawValue)
        _ = AgentMCP.call("agents_update", ["id": id, "name": "Helper two"], api: records, agent: other)
        let renamed = try changes(database).last { $0.recordType == SyncLog.agent && $0.field == "name" }
        XCTAssertEqual(renamed?.value, "\"Helper two\"")
        XCTAssertEqual(renamed?.agentID, other.rawValue)

        let store = EntityMemoryStore(database: database)
        let services = MemoryMCP.Services(store: store, index: nil)
        if case .failure(let error) = MemoryMCP.call("memory_remember", ["text": "Leads payments", "scope": "people", "person": "Maya"],
                                                     services: services, agent: other) {
            XCTFail(error.message)
        }
        let memory = try changes(database).filter { $0.recordType == SyncLog.memoryEntity && $0.recordID == "person:maya" }
        XCTAssertFalse(memory.isEmpty)
        XCTAssertTrue(memory.allSatisfy { $0.agentID == other.rawValue })
        let claim = try database.read { try $0.rows("SELECT agent_id FROM memory_claims WHERE entity = 'person:maya'") }.first
        XCTAssertEqual(claim?[0] as? String, other.rawValue)
        // Outside the call, writes are agent 1's again.
        _ = try store.remember("Prefers mornings", scope: .people, person: "Maya", source: "chat:a").get()
        XCTAssertEqual(try last(SyncLog.memoryEntity)?.agentID, "\(try node(database))/agent_default")
    }

    func testTheUsersInboxDoneAndRemoveNameNoAgent() async throws {
        let database = try fresh()
        let store = TaskStore(database: database)
        let api = TasksAPI(store: store)
        let first = try file(store, "Reply to Maya"), second = try file(store, "Book the venue")
        try api.done(first.id, agent: nil)
        try api.remove(RemoveSuggestionRequest(id: second.id), agent: nil)
        let deletes = try changes(database).filter { $0.op == .delete && $0.recordType == SyncLog.inboxItem }
        XCTAssertEqual(deletes.map(\.recordID), [first.id, second.id])
        XCTAssertTrue(deletes.allSatisfy { $0.agentID == nil })
    }

    func testALinkIDSplitsWhereBothEndsArePages() async {
        XCTAssertEqual(SyncLog.linkParts("person:maya|works_on|project:ironpet").map { [$0.0, $0.1, $0.2] }, ["person:maya", "works_on", "project:ironpet"])
        XCTAssertEqual(SyncLog.linkParts("person:a|b|works_on|project:x").map { [$0.0, $0.1, $0.2] }, ["person:a|b", "works_on", "project:x"])
        XCTAssertNil(SyncLog.linkParts("nothing"))
    }
}
