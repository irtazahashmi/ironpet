import XCTest
import IronPetKit
@testable import IronPetCore

/// The summary of a first sync (#796): what came from the other device, what both had and was merged, and that the user sees it once.
@MainActor
final class SyncPairingSummaryTests: XCTestCase {
    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func addAgent(_ database: Database, id: String, name: String, created: Double) throws {
        try database.write { db in
            let number = ((try db.rows("SELECT MAX(number) FROM agents").first?.first as? Int64) ?? 1) + 1
            try db.execute("""
                INSERT INTO agents(id, number, name, pet, agent_cli, model, cli_models, instructions, permissions, legacy_imported, created, updated, enabled)
                VALUES(?, ?, ?, NULL, 'claude', 'sonnet', '{}', 'Review diffs.', '{}', 1, ?, ?, 1)
                """, [id, number, name, created, created])
            try SyncLog.record(db, now: Date(timeIntervalSince1970: created))
        }
    }

    private func page(_ database: Database, id: String, name: String) throws {
        try database.write { db in
            try db.execute("INSERT INTO memory_entities(id, type, name, mentions, ref, sources) VALUES(?, 'person', ?, 1, ?, 'chat:a')", [id, name, "page_" + name.lowercased()])
            try SyncLog.record(db, now: Date())
        }
    }

    private func pull(_ database: Database, _ batch: [Change]) throws -> SyncSummary {
        let local = MacSyncLocal(database: database)
        let applied = try local.applyTracked(batch, now: Date())
        var summary = SyncSummary(created: applied.created, joined: applied.joined)
        summary.merged.agents = applied.merged.agents
        summary.merged.automations = applied.merged.automations
        summary.settle()
        return summary
    }

    func testTheSummaryCountsWhatIsNewAndWhatBothDevicesHad() async throws {
        let a = try fresh(), b = try fresh()
        try addAgent(a, id: "agent_a1", name: "Reviewer", created: 1_000)
        try page(a, id: "person:cooking", name: "Cooking")
        try addAgent(b, id: "agent_b1", name: "Reviewer", created: 2_000)
        try addAgent(b, id: "agent_b2", name: "Writer", created: 2_001)
        try page(b, id: "person:cooking", name: "Cooking")
        try page(b, id: "person:chess", name: "Chess")
        let fromB = try b.read { try SyncLog.changes($0) }

        let summary = try pull(a, fromB)

        // Writer is new, Reviewer was on both and became one, the cooking page was on both, and chess is new (plus its fact page rows).
        XCTAssertEqual(summary.added["agents"], 1)
        XCTAssertEqual(summary.merged.agents, 1)
        XCTAssertEqual(summary.added["pages"], 1)
        XCTAssertEqual(summary.merged.pages, 1)
        XCTAssertFalse(summary.merged.pet)
        XCTAssertEqual(summary.addedLines, ["1 agent", "1 memory page"])
        XCTAssertEqual(summary.mergedLines, ["1 memory page", "1 agent"])
    }

    func testAnApplyOfTheSameChangesAgainSaysNothing() async throws {
        let a = try fresh(), b = try fresh()
        try page(b, id: "person:chess", name: "Chess")
        let fromB = try b.read { try SyncLog.changes($0) }
        XCTAssertFalse(try pull(a, fromB).isEmpty)
        XCTAssertTrue(try pull(a, fromB).isEmpty)
    }

    func testTheUserSeesTheSummaryOnceAndALaterSyncDoesNotJoinIt() async throws {
        let database = try fresh()
        let peers = SyncPeerStore(database: database)
        let start = Date(timeIntervalSince1970: 10_000)
        peers.openSummary(nodeID: "node_phone", at: start)
        peers.addToSummary(SyncSummary(added: ["inbox": 3]), nodeID: "node_phone", at: start.addingTimeInterval(5))
        peers.addToSummary(SyncSummary(added: ["inbox": 2], merged: .init(pet: true)), nodeID: "node_phone", at: start.addingTimeInterval(9))
        // Past the window: a later change is not part of the first sync.
        peers.addToSummary(SyncSummary(added: ["inbox": 100]), nodeID: "node_phone", at: start.addingTimeInterval(SyncPeerStore.summaryWindow + 1))

        let unseen = peers.unseenSummaries()
        XCTAssertEqual(unseen.map(\.nodeID), ["node_phone"])
        XCTAssertEqual(unseen.first?.summary.added["inbox"], 5)
        XCTAssertEqual(unseen.first?.summary.mergedLines, ["the pet"])

        peers.markSummarySeen(nodeID: "node_phone")
        XCTAssertTrue(peers.unseenSummaries().isEmpty)
        // Opening it again for the same peer starts nothing: it was shown.
        peers.openSummary(nodeID: "node_phone", at: start.addingTimeInterval(1_000))
        XCTAssertTrue(peers.unseenSummaries().isEmpty)
    }

    func testRemovingAPeerDropsItsSummary() async throws {
        let database = try fresh()
        let peers = SyncPeerStore(database: database)
        try peers.upsert(SyncPeerRecord(nodeID: "node_phone", name: "Phone", kind: .phone, direction: .inbound, deviceID: "dev"))
        peers.openSummary(nodeID: "node_phone")
        peers.addToSummary(SyncSummary(added: ["chats": 1]), nodeID: "node_phone")
        peers.remove(nodeID: "node_phone")
        XCTAssertTrue(peers.unseenSummaries().isEmpty)
        peers.openSummary(nodeID: "node_phone")
        peers.addToSummary(SyncSummary(added: ["chats": 2]), nodeID: "node_phone")
        XCTAssertEqual(peers.unseenSummaries().first?.summary.added["chats"], 2)
    }

    /// S1: a push from the phone fills the summary the Devices row of that phone shows, and the row stops showing it once seen.
    func testAPushFromAPhoneShowsOnItsDevicesRowUntilSeen() async throws {
        let mac = try fresh(), phone = try fresh()
        try page(mac, id: "person:cooking", name: "Cooking")
        try page(phone, id: "person:cooking", name: "Cooking")
        try page(phone, id: "person:chess", name: "Chess")
        let api = SyncAPI(database: mac)
        let peers = SyncPeerStore(database: mac)
        let device = RemoteDevice(id: "tok", name: "iPhone", created: Date(), nodeID: "node_phone", kind: .phone)
        peers.openSummary(nodeID: "node_phone")
        _ = try await api.push(SyncPush(since: try api.vector(), changes: try phone.read { try SyncLog.changes($0) }), from: "node_phone")

        let row = try XCTUnwrap(PairedDevices.rows(devices: [device], peers: [], summaries: peers.unseenSummaries(), now: Date()).first)
        XCTAssertEqual(row.summary?.added["pages"], 1)
        XCTAssertEqual(row.summary?.merged.pages, 1)

        peers.markSummarySeen(nodeID: "node_phone")
        XCTAssertNil(PairedDevices.rows(devices: [device], peers: [], summaries: peers.unseenSummaries(), now: Date()).first?.summary)
    }

    /// A page whose changes arrive in two batches counts once, as new or as merged, not once per batch.
    func testARecordSplitAcrossTwoBatchesCountsOnce() async throws {
        let a = try fresh(), b = try fresh()
        try page(a, id: "person:cooking", name: "Cooking")
        try page(b, id: "person:cooking", name: "Cooking")
        try page(b, id: "person:chess", name: "Chess")
        let all = try b.read { try SyncLog.changes($0) }
        let cooking = all.filter { $0.recordID == "person:cooking" }
        XCTAssertGreaterThan(cooking.count, 1)
        let chess = all.filter { $0.recordID == "person:chess" }
        XCTAssertGreaterThan(chess.count, 1)
        // Each page's first change in one batch, the rest in the next.
        let first = [cooking[0], chess[0]], rest = Array(cooking.dropFirst()) + Array(chess.dropFirst())
        var total = try pull(a, first)
        total.add(try pull(a, rest))
        XCTAssertEqual(total.merged.pages, 1)
        XCTAssertEqual(total.added["pages"], 1)
    }
}
