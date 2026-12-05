import XCTest
@testable import IronPetKit

/// The merge engine of peer sync (#657): per-field versions, appends, final deletes, the clock and idempotence, on replicas held in
/// memory, and its log writes on the phone's database.
final class SyncMergeTests: XCTestCase {
    /// A node's log in memory: its clock, the changes it holds and its `sync_versions`, merged with the engine only.
    private struct Replica {
        var clock: HybridClock
        var changes: [Change] = []
        var versions: [SyncMerge.Key: SyncMerge.Stored] = [:]
        var sequence: Int64 = 0
        var node: String { clock.node }

        init(_ node: String) { clock = HybridClock(node: node) }

        /// A local change: the next sequence and a version from the clock, stored as the local writer stores it.
        @discardableResult
        mutating func make(_ op: Change.Op, _ id: String, _ field: String = "", entry: String? = nil, value: String = "null",
                           at wallMs: Int64, type: String = SyncLog.inboxItem) -> Change {
            sequence += 1
            let version = clock.tick(wallMs: wallMs)
            let change = Change(id: Change.id(node: node, sequence: sequence), recordType: type, recordID: id, field: op == .delete ? "" : field,
                                op: op, entry: entry, value: value, version: version, nodeID: node, agentID: "agent_x")
            changes.append(change)
            switch op {
            case .set: versions[SyncMerge.Key(type, id, field)] = .init(version, value)
            case .append: versions[.entry(type, field, entry ?? "")] = .init(version, value)
            case .delete: versions[.tombstone(type, id)] = .init(version, value)
            }
            return change
        }

        /// Merges another replica's changes and keeps what the engine wrote.
        @discardableResult
        mutating func receive(_ batch: [Change], at wallMs: Int64 = 0) -> SyncMerge.Outcome {
            let state = SyncMerge.State(known: Set(changes.map(\.id)), versions: versions, clock: clock)
            let outcome = SyncMerge.merge(batch, into: state, wallMs: wallMs)
            changes += outcome.recorded
            versions.merge(outcome.writes) { $1 }
            clock = outcome.clock
            return outcome
        }

        func value(_ id: String, _ field: String, type: String = SyncLog.inboxItem) -> String? {
            versions[SyncMerge.Key(type, id, field)]?.value
        }

        func deleted(_ id: String, type: String = SyncLog.inboxItem) -> Bool {
            SyncLog.deleted(type, tombstone: versions[.tombstone(type, id)]?.version) { versions[SyncMerge.Key(type, id, $0)]?.version }
        }

        /// Sets every field of a revivable record, as a page made again under the same id or an Undo of Forget logs it.
        @discardableResult
        mutating func recreate(_ id: String, type: String, at wallMs: Int64) -> [Change] {
            (SyncLog.revivable[type] ?? []).map { make(.set, id, $0, value: "\"\($0) again\"", at: wallMs, type: type) }
        }
    }

    // MARK: Scenarios

    func testDifferentFieldsChangedOnTwoNodesAreBothKept() {
        var a = Replica("node_a"), b = Replica("node_b")
        a.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        a.make(.set, "item", "due", value: "\"Friday\"", at: 1_000)
        b.receive(a.changes)
        a.make(.set, "item", "due", value: "\"Monday\"", at: 2_000)
        b.make(.set, "item", "title", value: "\"Reply to Maya\"", at: 2_000)
        let fromA = a.changes, fromB = b.changes
        a.receive(fromB)
        b.receive(fromA)
        for replica in [a, b] {
            XCTAssertEqual(replica.value("item", "title"), "\"Reply to Maya\"", replica.node)
            XCTAssertEqual(replica.value("item", "due"), "\"Monday\"", replica.node)
        }
        XCTAssertEqual(a.versions, b.versions)
    }

    func testTheSameFieldEndsWithTheLaterVersionOnBothNodes() {
        var a = Replica("node_a"), b = Replica("node_b")
        a.make(.set, "item", "title", value: "\"Early\"", at: 1_000)
        b.make(.set, "item", "title", value: "\"Late\"", at: 3_000)
        let fromA = a.changes, fromB = b.changes
        let applied = a.receive(fromB)
        let lost = b.receive(fromA)
        XCTAssertEqual(a.value("item", "title"), "\"Late\"")
        XCTAssertEqual(b.value("item", "title"), "\"Late\"")
        XCTAssertEqual(applied.applied.count, 1)
        // The losing change is still recorded, so the vector moves past it.
        XCTAssertEqual(lost.recorded.count, 1)
        XCTAssertTrue(lost.applied.isEmpty)
        XCTAssertTrue(lost.writes.isEmpty)
    }

    func testADeleteBeatsAnEarlierEditInEitherOrder() {
        var origin = Replica("node_a")
        let create = origin.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        var editor = Replica("node_b"), deleter = Replica("node_c")
        editor.receive([create])
        deleter.receive([create])
        let edit = editor.make(.set, "item", "title", value: "\"Edited\"", at: 2_000)
        let delete = deleter.make(.delete, "item", at: 3_000)
        XCTAssertLessThan(edit.version, delete.version)

        for order in [[edit, delete], [delete, edit]] {
            var node = Replica("node_d")
            node.receive([create])
            node.receive(order)
            XCTAssertTrue(node.deleted("item"))
            XCTAssertEqual(node.versions[.tombstone(SyncLog.inboxItem, "item")]?.version, delete.version)
        }
    }

    func testAnEditLaterThanTheDeleteIsDroppedInEitherOrder() {
        var origin = Replica("node_a")
        let create = origin.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        var editor = Replica("node_b"), deleter = Replica("node_c")
        editor.receive([create])
        deleter.receive([create])
        let delete = deleter.make(.delete, "item", at: 2_000)
        let edit = editor.make(.set, "item", "title", value: "\"Back again\"", at: 9_000)
        let note = editor.make(.append, "item", "added_notes", entry: "node_b:note-1", value: "{\"text\":\"late\"}", at: 9_000)
        XCTAssertGreaterThan(edit.version, delete.version)

        var deleteFirst = Replica("node_d")
        deleteFirst.receive([create, delete])
        let dropped = deleteFirst.receive([edit, note])
        XCTAssertTrue(dropped.applied.isEmpty, "deletes are final")
        XCTAssertEqual(dropped.recorded.count, 2)
        XCTAssertEqual(deleteFirst.value("item", "title"), "\"Reply\"")

        var editFirst = Replica("node_e")
        editFirst.receive([create, edit, note])
        editFirst.receive([delete])
        XCTAssertTrue(deleteFirst.deleted("item"))
        XCTAssertTrue(editFirst.deleted("item"))
    }

    func testABatchAppliedTwiceChangesNothing() {
        var a = Replica("node_a"), b = Replica("node_b")
        a.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        a.make(.append, "item", "sources", entry: "node_a:item/0", value: "{\"kind\":\"email\"}", at: 1_000)
        a.make(.delete, "other", at: 1_500)
        b.receive(a.changes)
        let versions = b.versions, clock = b.clock, count = b.changes.count
        let again = b.receive(a.changes)
        XCTAssertTrue(again.recorded.isEmpty)
        XCTAssertTrue(again.applied.isEmpty)
        XCTAssertTrue(again.writes.isEmpty)
        XCTAssertTrue(again.records.isEmpty)
        XCTAssertEqual(b.versions, versions)
        XCTAssertEqual(b.clock, clock)
        XCTAssertEqual(b.changes.count, count)
    }

    // MARK: Rules

    func testTheClockReceivesTheHighestVersion() {
        var a = Replica("node_a"), b = Replica("node_b")
        // The other node's wall clock is ahead of this one.
        let remote = a.make(.set, "item", "title", value: "\"Reply\"", at: 900_000)
        b.receive([remote], at: 1_000)
        let next = b.make(.set, "item", "title", value: "\"Mine\"", at: 1_000)
        XCTAssertGreaterThan(next.version, remote.version)
        b.receive(a.changes)
        XCTAssertEqual(b.value("item", "title"), "\"Mine\"")
    }

    func testAnAppendWithAKnownEntryReplacesItOnlyWhenNewer() {
        var a = Replica("node_a"), b = Replica("node_b")
        let first = a.make(.append, "item", "sources", entry: "node_a:item/0", value: "{\"label\":\"Old\"}", at: 1_000)
        let second = a.make(.append, "item", "sources", entry: "node_a:item/0", value: "{\"label\":\"New\"}", at: 2_000)
        b.receive([second])
        let older = b.receive([first])
        XCTAssertTrue(older.applied.isEmpty)
        XCTAssertEqual(b.versions[.entry(SyncLog.inboxItem, "sources", "node_a:item/0")]?.value, "{\"label\":\"New\"}")
        let third = a.make(.append, "item", "sources", entry: "node_a:item/0", value: "{\"label\":\"Newest\"}", at: 3_000)
        XCTAssertEqual(b.receive([third]).applied, [third])
        XCTAssertEqual(b.versions[.entry(SyncLog.inboxItem, "sources", "node_a:item/0")]?.value, "{\"label\":\"Newest\"}")
    }

    // MARK: Memory records made again

    /// A memory page deleted on one node and made again under the same id on another that saw the delete is back on every node,
    /// whichever of the delete and the re-create arrives first.
    func testAFullReCreateBringsAMemoryPageBackInEitherOrder() {
        let type = SyncLog.memoryEntity
        var origin = Replica("node_a")
        let create = origin.recreate("person:maya", type: type, at: 1_000)
        let delete = origin.make(.delete, "person:maya", at: 2_000, type: type)
        let again = origin.recreate("person:maya", type: type, at: 3_000)
        XCTAssertFalse(origin.deleted("person:maya", type: type))

        var deleteFirst = Replica("node_b"), againFirst = Replica("node_c")
        deleteFirst.receive(create + [delete])
        XCTAssertTrue(deleteFirst.deleted("person:maya", type: type))
        deleteFirst.receive(again)
        againFirst.receive(create + again)
        againFirst.receive([delete])
        for replica in [deleteFirst, againFirst] {
            XCTAssertFalse(replica.deleted("person:maya", type: type), replica.node)
            XCTAssertEqual(replica.value("person:maya", "name", type: type), "\"name again\"", replica.node)
        }
        XCTAssertEqual(deleteFirst.versions, againFirst.versions)
    }

    /// One edit from a node that had not seen the delete leaves the page deleted on every node, in either order. A full re-create
    /// later still brings it back.
    func testASingleEditAfterAMemoryDeleteLeavesItDeleted() {
        let type = SyncLog.memoryEntity
        var origin = Replica("node_a")
        let create = origin.recreate("person:maya", type: type, at: 1_000)
        var editor = Replica("node_b"), deleter = Replica("node_c")
        editor.receive(create)
        deleter.receive(create)
        let delete = deleter.make(.delete, "person:maya", at: 2_000, type: type)
        let edit = editor.make(.set, "person:maya", "name", value: "\"Maya K\"", at: 9_000, type: type)
        XCTAssertGreaterThan(edit.version, delete.version)

        var deleteFirst = Replica("node_d"), editFirst = Replica("node_e")
        deleteFirst.receive(create + [delete])
        deleteFirst.receive([edit])
        editFirst.receive(create + [edit])
        editFirst.receive([delete])
        editor.receive([delete])
        deleter.receive([edit])
        for replica in [deleteFirst, editFirst, editor, deleter] {
            XCTAssertTrue(replica.deleted("person:maya", type: type), replica.node)
        }
        XCTAssertEqual(deleteFirst.versions, editFirst.versions)

        let again = deleter.recreate("person:maya", type: type, at: 10_000)
        deleteFirst.receive(again)
        XCTAssertFalse(deleteFirst.deleted("person:maya", type: type))
    }

    /// Every field set above the tombstone does not bring back an inbox item: its delete stays final.
    func testAFullReCreateDoesNotBringBackAnInboxItem() {
        var origin = Replica("node_a"), other = Replica("node_b")
        let create = origin.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        let delete = origin.make(.delete, "item", at: 2_000)
        let again = ["title", "due", "notes", "url"].map { origin.make(.set, "item", $0, value: "\"again\"", at: 3_000) }
        other.receive([create, delete])
        XCTAssertTrue(other.receive(again).applied.isEmpty)
        XCTAssertTrue(other.deleted("item"))
    }

    /// Undo of Forget sets every field of the claim above its tombstone: the claim is back, and so is its text from the append.
    func testAnUndoneForgetBringsAClaimBack() {
        let type = SyncLog.memoryClaim
        var a = Replica("node_a"), b = Replica("node_b")
        let append = a.make(.append, "person:maya", "claims", entry: "claim_1",
                            value: "{\"date\":\"\",\"entity\":\"person:maya\",\"pinned\":0,\"sources\":\"chat:a\",\"text\":\"Leads payments\"}",
                            at: 1_000, type: SyncLog.memoryEntity)
        let forget = a.make(.delete, "claim_1", at: 2_000, type: type)
        b.receive([append, forget])
        XCTAssertTrue(b.deleted("claim_1", type: type))
        let pin = a.make(.set, "claim_1", "pinned", value: "1", at: 2_500, type: type)
        b.receive([pin])
        XCTAssertTrue(b.deleted("claim_1", type: type), "one field is not a re-create")
        b.receive(a.recreate("claim_1", type: type, at: 3_000))
        XCTAssertFalse(b.deleted("claim_1", type: type))
        XCTAssertNotNil(b.versions[.entry(SyncLog.memoryEntity, "claims", "claim_1")])
    }

    /// A fact added to a deleted page by a node that had not seen the delete lands in the same log on every node, whether it arrives
    /// while the page is deleted or after it was made again.
    func testAFactOnADeletedPageMergesTheSameInEitherOrder() {
        let type = SyncLog.memoryEntity
        var origin = Replica("node_a"), stray = Replica("node_b")
        let create = origin.recreate("person:maya", type: type, at: 1_000)
        stray.receive(create)
        let delete = origin.make(.delete, "person:maya", at: 2_000, type: type)
        let fact = stray.make(.append, "person:maya", "claims", entry: "claim_1",
                              value: "{\"date\":\"\",\"entity\":\"person:maya\",\"pinned\":0,\"sources\":\"chat:b\",\"text\":\"Leads payments\"}",
                              at: 5_000, type: type)
        let again = origin.recreate("person:maya", type: type, at: 6_000)

        var deletedFirst = Replica("node_c"), madeAgainFirst = Replica("node_d")
        deletedFirst.receive(create + [delete])
        deletedFirst.receive([fact])
        deletedFirst.receive(again)
        madeAgainFirst.receive(create + [delete] + again)
        madeAgainFirst.receive([fact])
        XCTAssertEqual(deletedFirst.versions, madeAgainFirst.versions)
    }

    /// A phone memory page has no re-create: an edit, or every field set again, after the Mac deleted it is dropped (spec scenario 4).
    func testAnEditToADeletedPhonePageIsDropped() {
        let type = SyncLog.memoryPage
        var phone = Replica("node_phone"), mac = Replica("node_mac")
        let create = ["title", "body"].map { phone.make(.set, "page-1", $0, value: "\"text\"", at: 1_000, type: type) }
        mac.receive(create)
        let delete = mac.make(.delete, "page-1", at: 2_000, type: type)
        let edits = ["title", "body"].map { phone.make(.set, "page-1", $0, value: "\"edited\"", at: 3_000, type: type) }
        XCTAssertTrue(mac.receive(edits).applied.isEmpty)
        phone.receive([delete])
        for replica in [mac, phone] {
            XCTAssertTrue(replica.deleted("page-1", type: type), replica.node)
        }
    }

    func testAClaimAppendFillsTheClaimRecordAndALaterSetKeepsItsValue() {
        var a = Replica("node_a"), b = Replica("node_b")
        let append = a.make(.append, "person:maya", "claims", entry: "claim_1",
                            value: "{\"date\":\"\",\"entity\":\"person:maya\",\"pinned\":0,\"sources\":\"chat:a\",\"text\":\"Leads payments\"}",
                            at: 1_000, type: SyncLog.memoryEntity)
        let pin = a.make(.set, "claim_1", "pinned", value: "1", at: 2_000, type: SyncLog.memoryClaim)
        let outcome = b.receive([pin, append])
        XCTAssertEqual(Set(outcome.records), [SyncMerge.Record(SyncLog.memoryClaim, "claim_1"), SyncMerge.Record(SyncLog.memoryEntity, "person:maya")])
        XCTAssertEqual(b.value("claim_1", "pinned", type: SyncLog.memoryClaim), "1")
        XCTAssertEqual(b.value("claim_1", "entity", type: SyncLog.memoryClaim), "\"person:maya\"")
        XCTAssertEqual(b.value("claim_1", "sources", type: SyncLog.memoryClaim), "\"chat:a\"")

        // An append that arrives after the claim was deleted leaves it deleted, and the log ends as if it had come first.
        var c = Replica("node_c"), d = Replica("node_d")
        let forget = a.make(.delete, "claim_1", at: 3_000, type: SyncLog.memoryClaim)
        c.receive([forget])
        c.receive([append])
        d.receive([append])
        d.receive([forget])
        XCTAssertTrue(c.deleted("claim_1", type: SyncLog.memoryClaim))
        XCTAssertEqual(c.versions, d.versions)
    }

    // MARK: Log

    func testMergeWritesThePhonesLogAndIsIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = StandaloneDatabase(directory: directory)
        let local = try XCTUnwrap(phone.nodeID)
        var mac = Replica("node_mac")
        mac.make(.set, "item", "title", value: "\"Reply\"", at: 1_000)
        mac.make(.set, "item", "due", value: "\"Friday\"", at: 1_000)
        let bad = Change(id: "node_mac:x", recordType: SyncLog.inboxItem, recordID: "item", field: "notes", op: .set, value: "\"\"",
                         version: FieldVersion(wallMs: 1, counter: 0, node: "node_mac"), nodeID: "node_mac", agentID: nil)

        func snapshot() throws -> [[String]] {
            try phone.database.read { db in
                try db.rows("SELECT id FROM sync_changes ORDER BY id").map { ["\($0[0] ?? "")"] }
                    + db.rows("SELECT record_type, record_id, field, version, value FROM sync_versions ORDER BY 1, 2, 3").map { $0.map { "\($0 ?? "")" } }
                    + db.rows("SELECT version, sequence FROM sync_clock").map { $0.map { "\($0 ?? "")" } }
            }
        }

        let outcome = try XCTUnwrap(try phone.database.write { try SyncLog.merge($0, mac.changes + [bad], now: Date(timeIntervalSince1970: 2)) })
        XCTAssertEqual(outcome.recorded.count, 2, "a change whose id is not node:sequence is skipped")
        let logged = try phone.changes().filter { $0.nodeID == "node_mac" }
        XCTAssertEqual(logged, mac.changes)
        let rows = try phone.database.read { try $0.rows("SELECT node_id, sequence FROM sync_changes WHERE node_id = 'node_mac' ORDER BY sequence") }
        XCTAssertEqual(rows.map { $0[1] as? Int64 }, [1, 2])
        XCTAssertEqual(try phone.database.read { try SyncLog.version($0, SyncLog.inboxItem, "item", "due") }, mac.changes[1].version)
        let clock = try XCTUnwrap(try phone.database.read { try $0.rows("SELECT version FROM sync_clock") }.first?.first as? String)
        XCTAssertGreaterThan(try XCTUnwrap(FieldVersion(clock)), mac.changes[1].version)
        XCTAssertEqual(FieldVersion(clock)?.node, local)

        let before = try snapshot()
        let again = try XCTUnwrap(try phone.database.write { try SyncLog.merge($0, mac.changes, now: Date(timeIntervalSince1970: 3)) })
        XCTAssertTrue(again.recorded.isEmpty)
        XCTAssertEqual(try snapshot(), before)
    }

    func testValuesReadBackAsTheyWereWritten() {
        let values: [Database.Value] = ["Reply \"now\"", Int64(3), 1_733_000_000.25, 1_796_466_490.0673487, nil]
        for value in values {
            let text = SyncLog.json(value)
            XCTAssertEqual(SyncLog.json(SyncLog.value(text)), text)
        }
        let fields: [String: Database.Value] = ["pinned": Int64(1), "date": "2026-12-05", "at": 1_733_000_000.5]
        let object = SyncLog.object(SyncLog.json(fields))
        XCTAssertEqual(SyncLog.json(any: object["pinned"]!), "1")
        XCTAssertEqual(SyncLog.json(any: object["date"]!), "\"2026-12-05\"")
        XCTAssertEqual(SyncLog.json(any: object["at"]!), SyncLog.json(1_733_000_000.5))
    }
}
