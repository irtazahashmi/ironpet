import XCTest
import IronPetKit
@testable import IronPetCore

/// The change log exchange (#660): vectors, pages that resume where a cut-off request stopped, the types that are not sent yet, and the
/// checks on a pushed batch. The Mac is a full `ironpet.db`; the phone is a log with its own node, as the standalone iPhone keeps.
@MainActor
final class SyncExchangeTests: XCTestCase {
    // MARK: Helpers

    private func macDatabase() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func phoneDatabase() throws -> Database {
        try Database(path: nil, migrations: NodeIdentity.migrations + [.init(561, "sync", sql: SyncLog.schema)])
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    /// `count` dashboards with one field each, so each is one change.
    private func log(_ database: Database, _ count: Int, type: String = SyncLog.dashboard, value: (Int) -> String = { "Board \($0)" }) throws {
        try database.write { db in
            for index in 0..<count {
                try SyncLog.log(db, SyncLog.Snapshot(type: type, id: "\(type)-\(index)", fields: [("title", value(index))]), agent: nil)
            }
        }
    }

    private func vector(_ database: Database) throws -> SyncVector { try database.read { try SyncExchange.vector($0) } }

    private func page(_ database: Database, since: SyncVector, limit: Int, maxBytes: Int = SyncExchange.maxPageBytes) throws -> SyncPage {
        try database.read { try SyncExchange.page($0, since: since, limit: limit, maxBytes: maxBytes) }
    }

    @discardableResult
    private func keep(_ database: Database, _ changes: [Change]) throws -> Int {
        try database.write { (try SyncLog.merge($0, changes))?.recorded.count ?? 0 }
    }

    private func exchanged(_ database: Database) throws -> [Change] {
        try database.read { try SyncLog.changes($0) }.filter { !SyncExchange.unsentTypes.contains($0.recordType) }
    }

    /// The phone pulls pages until the Mac has no more, keeping each one. Returns the pages.
    private func pullAll(from mac: Database, into phone: Database, limit: Int) throws -> [SyncPage] {
        var pages: [SyncPage] = []
        repeat {
            let page = try page(mac, since: try vector(phone), limit: limit)
            try keep(phone, page.changes)
            XCTAssertEqual(try vector(phone).filter { page.vector[$0.key] != nil }, page.vector, "the page's vector is what the phone now has")
            pages.append(page)
            XCTAssertLessThan(pages.count, 100, "the pages never end")
        } while pages.last?.more == true && pages.count < 100
        return pages
    }

    // MARK: Scenario 1: 500 changes in pages

    func testFiveHundredChangesArriveInPagesAndTheVectorsMatch() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(mac, 500)
        let wanted = try exchanged(mac)
        XCTAssertGreaterThanOrEqual(wanted.count, 500)

        let pages = try pullAll(from: mac, into: phone, limit: 64)

        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertTrue(pages.dropLast().allSatisfy { $0.changes.count == 64 && $0.more })
        let received = pages.flatMap(\.changes)
        XCTAssertEqual(received.map(\.id), wanted.map(\.id), "every change once, in the Mac's log order")
        XCTAssertEqual(received, wanted)
        let macVector = try vector(mac)
        XCTAssertEqual(try vector(phone).filter { $0.key != (try? node(phone)) }, macVector)
        XCTAssertEqual(pages.last?.have, macVector)
        XCTAssertEqual(try page(mac, since: try vector(phone), limit: 64).changes, [], "nothing is left")
    }

    // MARK: Scenario 2: a cut-off request resumes

    func testACutOffExchangeResumesWithNoChangeTwiceOrSkipped() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase(), other = try phoneDatabase()
        try log(mac, 150)
        // The Mac also holds changes of a second node, so pages cross from one node to the next.
        try log(other, 90, type: SyncLog.inboxItem)
        XCTAssertEqual(try keep(mac, try exchanged(other)), 90)
        let wanted = try exchanged(mac)

        var received: [Change] = []
        var since = try vector(phone)
        for _ in 0..<3 {
            let page = try page(mac, since: since, limit: 40)
            try keep(phone, page.changes)
            received += page.changes
            since = try vector(phone)
        }
        // The fourth answer is lost on the way: the phone never sees it.
        _ = try page(mac, since: since, limit: 40)

        let rest = try pullAll(from: mac, into: phone, limit: 40)
        received += rest.flatMap(\.changes)

        XCTAssertEqual(Set(received.map(\.id)).count, received.count, "no change arrives twice")
        XCTAssertEqual(Set(received.map(\.id)), Set(wanted.map(\.id)), "no change is skipped")
        XCTAssertEqual(try vector(phone).filter { $0.key != (try? node(phone)) }, try vector(mac))
    }

    func testAPageCutAtTheByteLimitStillMakesProgress() async throws {
        let mac = try macDatabase()
        try log(mac, 6, value: { String(repeating: "\($0)", count: 4000) })
        let first = try page(mac, since: [:], limit: 100, maxBytes: 9000)
        XCTAssertTrue(first.more)
        XCTAssertGreaterThanOrEqual(first.changes.count, 1)
        XCTAssertLessThan(first.changes.count, try exchanged(mac).count)
        let alone = try page(mac, since: [:], limit: 100, maxBytes: 10)
        XCTAssertEqual(alone.changes.count, 1, "a change larger than the limit goes alone")
        XCTAssertTrue(alone.more)
    }

    func testAPageOfRowsThatDoNotReadBackStillMovesTheVector() async throws {
        let mac = try macDatabase()
        try log(mac, 3)
        let macNode = try node(mac)
        try mac.write { try $0.execute("UPDATE sync_changes SET version = 'broken' WHERE node_id = ? AND sequence <= 2", [macNode]) }
        let first = try page(mac, since: [:], limit: 2)
        XCTAssertEqual(first.changes, [])
        XCTAssertEqual(first.vector[macNode], 2, "the rows that do not read back are passed over")
        XCTAssertTrue(first.more)
        let second = try page(mac, since: first.vector, limit: 2)
        XCTAssertEqual(second.changes.first?.id, Change.id(node: macNode, sequence: 3))
    }

    // MARK: Scenario 3: screen text stays home, and chats are in their own stream

    func testScreenRowsAreNotSentOrCountedAndMeetingRowsAre() async throws {
        let mac = try macDatabase()
        try log(mac, 3)
        let sentVector = try vector(mac)
        try log(mac, 2, type: SyncLog.chatThread)
        try log(mac, 2, type: SyncLog.meeting)
        try log(mac, 2, type: SyncLog.screen)
        XCTAssertEqual(try database(mac, countOf: [SyncLog.chatThread, SyncLog.meeting, SyncLog.screen]), 6)

        let page = try page(mac, since: [:], limit: 1000)
        XCTAssertFalse(page.more)
        XCTAssertTrue(page.changes.allSatisfy { !SyncExchange.unsentTypes.contains($0.recordType) })
        XCTAssertEqual(SyncExchange.unsentTypes, [SyncLog.screen], "meetings are exchanged since sync step 7a")
        XCTAssertEqual(page.changes.filter { $0.recordType == SyncLog.meeting }.count, 2)
        XCTAssertNotEqual(try vector(mac), sentVector, "the vector counts the meeting rows")
        XCTAssertEqual(page.vector, try vector(mac))
    }

    private func database(_ database: Database, countOf types: [String]) throws -> Int {
        try database.read { try SyncLog.changes($0) }.filter { types.contains($0.recordType) }.count
    }

    // MARK: Push

    func testAPushIsKeptOnceAndRaisesTheVector() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 5, type: SyncLog.inboxItem)
        let api = SyncAPI(database: mac)
        let have = try api.vector()
        let batch = try page(phone, since: have, limit: 1000)
        let push = SyncPush(since: have, changes: batch.changes)

        let result = try await api.push(push)
        XCTAssertEqual(result.accepted, 5)
        XCTAssertEqual(result.have[try node(phone)], 5)
        let again = try await api.push(push)
        XCTAssertEqual(again.accepted, 0, "the same batch again adds nothing")
        XCTAssertEqual(try exchanged(mac).filter { $0.nodeID == (try? node(phone)) }, batch.changes)
    }

    func testAPushThatWouldLeaveAGapIsAConflict() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 6, type: SyncLog.inboxItem)
        let node = try node(phone)
        let tail = try page(phone, since: [node: 3], limit: 1000).changes
        do {
            _ = try await SyncAPI(database: mac).push(SyncPush(since: [node: 3], changes: tail))
            XCTFail("a batch past what the Mac has is refused")
        } catch {
            XCTAssertEqual((error as? APIError)?.code, .conflict)
        }
        XCTAssertEqual(try exchanged(mac).filter { $0.nodeID == node }, [], "nothing of the batch is kept")
    }

    func testAMalformedPushIsRefused() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 2, type: SyncLog.inboxItem)
        let changes = try page(phone, since: [:], limit: 10).changes
        let own = try node(mac)
        let api = SyncAPI(database: mac)
        func refused(_ push: SyncPush, _ text: String, line: UInt = #line) async {
            do {
                _ = try await api.push(push)
                XCTFail("the push is refused", line: line)
            } catch {
                XCTAssertEqual((error as? APIError)?.code, .invalid, line: line)
                XCTAssertTrue((error as? APIError)?.message.contains(text) == true, "\(error)", line: line)
            }
        }
        func edit(_ change: Change, id: String? = nil, type: String? = nil, field: String? = nil, op: Change.Op? = nil, node: String? = nil,
                  value: String? = nil) -> Change {
            Change(id: id ?? change.id, recordType: type ?? change.recordType, recordID: change.recordID, field: field ?? change.field,
                   op: op ?? change.op, entry: change.entry, value: value ?? change.value, version: change.version, nodeID: node ?? change.nodeID,
                   agentID: change.agentID)
        }
        await refused(SyncPush(since: [:], changes: changes.reversed()), "out of order")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], type: SyncLog.screen)]), "not exchanged")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], type: SyncLog.chatThread)]), "in the chats stream")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], id: "\(own):1", node: own)]), "change of this node")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], id: "nonsense")]), "not a change id")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], op: .delete)]), "delete with a field")
        await refused(SyncPush(since: ["phone": 1], changes: []), "not a node id")
        await refused(SyncPush(since: [:], changes: [edit(changes[0], value: "not json")]), "not JSON")
        let first = try XCTUnwrap(changes[0].sequence)
        await refused(SyncPush(since: [:], changes: [edit(changes[0], id: "\(changes[0].nodeID):0\(first)")]), "not a change id")
        // A batch may not make the Mac's vector name more nodes than a request may.
        let many = (0...SyncExchange.maxNodes).map { index in
            let node = "node_many\(index)"
            return Change(id: Change.id(node: node, sequence: 1), recordType: SyncLog.inboxItem, recordID: "inbox_\(index)", field: "title",
                          op: .set, value: "\"Item\"", version: FieldVersion(wallMs: 1, counter: 0, node: node), nodeID: node, agentID: nil)
        }
        await refused(SyncPush(since: [:], changes: many), "more than \(SyncExchange.maxNodes) nodes")
        // A bare `node_` would be kept and then make every later vector invalid.
        let bare = Change(id: "node_:1", recordType: SyncLog.inboxItem, recordID: "inbox_bare", field: "title", op: .set, value: "\"Item\"",
                          version: FieldVersion(wallMs: 1, counter: 0, node: "node_"), nodeID: "node_", agentID: nil)
        await refused(SyncPush(since: [:], changes: [bare]), "not a change id")
        XCTAssertEqual(try exchanged(mac).filter { $0.nodeID != own }, [])
    }

    func testForgetEverythingBlanksTheMemoryPagesAPhonePushed() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 1, type: SyncLog.memoryPage, value: { "Secret page \($0)" })
        let pushed = try page(phone, since: [:], limit: 10).changes.filter { $0.recordType == SyncLog.memoryPage }
        XCTAssertFalse(pushed.isEmpty)
        let accepted = try await SyncAPI(database: mac).push(SyncPush(since: [:], changes: pushed)).accepted
        XCTAssertEqual(accepted, pushed.count)
        try mac.write { try SyncLog.forgetMemoryValues($0) }
        let kept = try mac.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.memoryPage }
        XCTAssertEqual(kept.map(\.id), pushed.map(\.id), "the changes stay, by id")
        XCTAssertTrue(kept.allSatisfy { $0.value == "null" }, "\(kept.map(\.value))")
    }

    func testADatabaseWithoutAChangeLogIsUnavailable() async throws {
        let bare = try Database(path: nil, migrations: NodeIdentity.migrations)
        XCTAssertThrowsError(try SyncAPI(database: bare).vector()) { XCTAssertEqual(($0 as? APIError)?.code, .unavailable) }
        do {
            _ = try await SyncAPI(database: bare).push(SyncPush(since: [:], changes: []))
            XCTFail("a push needs a change log")
        } catch {
            XCTAssertEqual((error as? APIError)?.code, .unavailable)
        }
    }

    // MARK: Wire

    func testAChangeCrossesTheWireUnchangedWithSnakeCaseKeys() async throws {
        let change = Change(id: "node_ab:7", recordType: SyncLog.inboxItem, recordID: "item-1", field: "title", op: .set, value: #""Hi""#,
                            version: FieldVersion(wallMs: 1_800_000_000_000, counter: 2, node: "node_ab"), nodeID: "node_ab", agentID: nil)
        let data = try WireJSON.makeEncoder().encode(change)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "record_type", "record_id", "field", "op", "entry", "value", "version", "node_id", "agent_id"])
        XCTAssertEqual(object["version"] as? String, "001800000000000.0000000002.node_ab")
        XCTAssertEqual(try WireJSON.makeDecoder().decode(Change.self, from: data), change)
        XCTAssertEqual(change.sequence, 7)
        XCTAssertNil(Change(id: "node_cd:7", recordType: "", recordID: "", field: "", op: .delete, value: "null",
                            version: change.version, nodeID: "node_ab", agentID: nil).sequence)
    }
}
