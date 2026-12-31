import XCTest
import IronPetKit
@testable import IronPetCore

/// The job host (#753): the one Mac that runs the background jobs, kept as a synced setting. Two Macs with their own databases pair,
/// exchange their change logs as `SyncApplyTests` does, and each asks `JobHostAPI` whether it runs the jobs.
@MainActor
final class JobHostTests: XCTestCase {
    private struct Mac {
        let database: Database
        let api: JobHostAPI
        var node: String { NodeIdentity.nodeID(in: database)! }
    }

    private func mac(_ name: String) throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        return Mac(database: database, api: JobHostAPI(database: database, thisName: { name }))
    }

    /// Two Macs that paired to each other, as each one's peer registry has it.
    private func pair() throws -> (Mac, Mac) {
        let a = try mac("Mac A"), b = try mac("Mac B")
        try SyncPeerStore(database: a.database).recordSuccess(
            SyncPeerRecord(nodeID: b.node, name: "Mac B", kind: .mac, direction: .inbound, deviceID: "dev-b"), at: Date())
        try SyncPeerStore(database: b.database).recordSuccess(
            SyncPeerRecord(nodeID: a.node, name: "Mac A", kind: .mac, direction: .outbound, deviceID: "dev-a",
                           endpoint: URL(string: "https://a.local:8443")), at: Date())
        return (a, b)
    }

    private func sync(_ a: Mac, _ b: Mac) throws {
        let fromA = try a.database.read { try SyncLog.changes($0) }, fromB = try b.database.read { try SyncLog.changes($0) }
        try a.database.write { try SyncLog.apply($0, fromB) }
        try b.database.write { try SyncLog.apply($0, fromA) }
    }

    /// S1: with the host recorded as A, only A runs the jobs.
    func testOnlyTheRecordedHostRunsJobs() async throws {
        let (a, b) = try pair()
        XCTAssertTrue(a.api.setHost(a.node))
        try sync(a, b)
        XCTAssertEqual(a.api.hostNode, a.node)
        XCTAssertEqual(b.api.hostNode, a.node)
        XCTAssertTrue(a.api.runsJobs)
        XCTAssertFalse(b.api.runsJobs)
    }

    /// S2: the user sets B on A. Once B applies it, B runs the jobs and A stops, whichever Mac was the host before.
    func testChangingTheHostMovesTheJobs() async throws {
        let (a, b) = try pair()
        XCTAssertTrue(a.api.setHost(a.node))
        try sync(a, b)
        XCTAssertTrue(a.api.setHost(b.node))
        XCTAssertFalse(b.api.runsJobs, "B runs nothing until it has the change")
        try sync(a, b)
        XCTAssertTrue(b.api.runsJobs)
        XCTAssertFalse(a.api.runsJobs)
    }

    /// The later write wins when each Mac records a different host.
    func testTheLaterWriteWins() async throws {
        let (a, b) = try pair()
        XCTAssertTrue(a.api.setHost(a.node))
        try sync(a, b)
        XCTAssertTrue(b.api.setHost(b.node))
        try sync(a, b)
        XCTAssertEqual(a.api.hostNode, b.node)
        XCTAssertEqual(b.api.hostNode, b.node)
    }

    /// S3: with nothing recorded, both Macs pick the lower node id, and exactly one of them runs the jobs.
    func testWithoutARecordTheLowestNodeIsHost() async throws {
        let (a, b) = try pair()
        let lowest = min(a.node, b.node)
        XCTAssertEqual(a.api.hostNode, lowest)
        XCTAssertEqual(b.api.hostNode, lowest)
        XCTAssertEqual([a, b].filter(\.api.runsJobs).map(\.node), [lowest])
    }

    func testAMacWithNoPeersIsItsOwnHost() async throws {
        let a = try mac("Mac A")
        XCTAssertTrue(a.api.runsJobs)
    }

    /// The gate each job asks is `IronPetAPI.runsJobs`, which follows the job host: writing style learning is due on the host only.
    func testWritingStyleLearningIsDueOnTheHostOnly() async throws {
        let (a, b) = try pair()
        XCTAssertTrue(a.api.setHost(a.node))
        try sync(a, b)
        XCTAssertTrue(WritingStyleLearning.isDue(lastRun: nil, runsJobs: a.api.runsJobs))
        XCTAssertFalse(WritingStyleLearning.isDue(lastRun: nil, runsJobs: b.api.runsJobs))
    }

    func testResolveRule() async {
        XCTAssertEqual(JobHost.resolve(recorded: nil, macs: ["node_b", "node_a"]), "node_a")
        XCTAssertEqual(JobHost.resolve(recorded: "node_b", macs: ["node_b", "node_a"]), "node_b")
        XCTAssertEqual(JobHost.resolve(recorded: "node_z", macs: ["node_a"]), "node_a", "a recorded host no known Mac matches is ignored")
        XCTAssertEqual(JobHost.resolve(recorded: "node_z", macs: ["node_b", "node_a"]), "node_a", "the lowest known node runs the jobs instead")
        XCTAssertNil(JobHost.resolve(recorded: nil, macs: []))
        XCTAssertTrue(JobHost.isHost("node_a", recorded: nil, macs: ["node_b", "node_a"]))
        XCTAssertFalse(JobHost.isHost("node_b", recorded: nil, macs: ["node_b", "node_a"]))
    }

    /// A host's device record can arrive after its `job_host` record, so a record made less than an hour ago keeps an unknown host.
    func testAnUnknownHostIsIgnoredOnceItsRecordIsAnHourOld() async {
        let now = Date()
        XCTAssertEqual(JobHost.resolve(recorded: "node_z", recordedAt: now.addingTimeInterval(-60), macs: ["node_a"], now: now), "node_z")
        XCTAssertFalse(JobHost.isStale(recorded: "node_z", recordedAt: now.addingTimeInterval(-60), macs: ["node_a"], now: now))
        XCTAssertEqual(JobHost.resolve(recorded: "node_z", recordedAt: now.addingTimeInterval(-3601), macs: ["node_a"], now: now), "node_a")
        XCTAssertTrue(JobHost.isStale(recorded: "node_z", recordedAt: now.addingTimeInterval(-3601), macs: ["node_a"], now: now))
        XCTAssertFalse(JobHost.isStale(recorded: "node_a", recordedAt: now.addingTimeInterval(-9999), macs: ["node_a"], now: now))
        XCTAssertFalse(JobHost.isStale(recorded: nil, macs: ["node_a"]))
    }

    /// S1 and S2: a recorded host that no known server matches runs nothing, the lowest known node runs the jobs, and the picker lists
    /// only computers with names and says the host is gone.
    func testAStaleHostFallsBackAndTheChoicesNameEveryComputer() async throws {
        // The record is made first, on a log with no later version, so its time is the one given.
        let a = try mac("Mac A"), b = try mac("Mac B")
        let gone = "node_0000000000000fff"
        try a.database.write { try JobHost.record($0, node: gone) }
        // Age the record: its version is a clock value, so a version two hours old says it was made two hours ago.
        let old = FieldVersion(wallMs: Int64(Date().addingTimeInterval(-2 * 3600).timeIntervalSince1970 * 1000), counter: 0, node: a.node)
        try a.database.write { try $0.execute("UPDATE sync_versions SET version = ? WHERE record_type = ? AND record_id = ?", [old.description, SyncLog.setting, JobHost.recordID]) }
        try SyncPeerStore(database: a.database).recordSuccess(
            SyncPeerRecord(nodeID: b.node, name: "Mac B", kind: .mac, direction: .inbound, deviceID: "dev-b"), at: Date())
        XCTAssertEqual(a.api.hostNode, min(a.node, b.node))
        XCTAssertEqual(a.api.runsJobs, a.node == min(a.node, b.node))
        XCTAssertEqual(a.api.staleHost, gone)
        let choices = a.api.choices()
        XCTAssertEqual(Set(choices.map(\.node)), [a.node, b.node], "the unknown node is not listed")
        XCTAssertFalse(choices.contains { $0.name == gone || $0.name.hasPrefix("node_") })
        XCTAssertEqual(choices.filter(\.isHost).map(\.node), [min(a.node, b.node)])
        XCTAssertNil(b.api.staleHost, "a Mac that never saw the record has nothing to say")
    }

    func testAFreshRecordOfAnUnknownHostIsNotStaleYet() async throws {
        let a = try mac("Mac A")
        try a.database.write { try JobHost.record($0, node: "node_0000000000000fff") }
        XCTAssertNil(a.api.staleHost)
        XCTAssertEqual(a.api.hostNode, "node_0000000000000fff")
    }

    /// A phone never becomes the host by default, and a node this Mac does not know cannot be chosen.
    func testChoicesListMacsOnlyAndMarkTheHost() async throws {
        let (a, b) = try pair()
        try SyncPeerStore(database: a.database).recordSuccess(
            SyncPeerRecord(nodeID: "node_0000phone", name: "Ana's iPhone", kind: .phone, direction: .inbound, deviceID: "dev-phone"), at: Date())
        XCTAssertEqual(Set(a.api.choices().map(\.node)), [a.node, b.node])
        XCTAssertEqual(a.api.choices().first?.isThisMac, true)
        XCTAssertEqual(a.api.choices().filter(\.isHost).map(\.node), [min(a.node, b.node)])
        XCTAssertFalse(a.api.setHost("node_0000phone"))
        XCTAssertNil(try a.database.read { try JobHost.recorded($0) })
    }
}
