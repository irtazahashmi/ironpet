import XCTest
import IronPetKit
@testable import IronPetCore

/// Runs and log lines that another Mac appended to an automation reach this Mac's history (#751).
@MainActor
final class SyncAutomationRunsApplyTests: XCTestCase {
    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func automationChanges(_ database: Database) throws -> [Change] {
        try database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.automation }
    }

    private func count(_ database: Database, _ sql: String) throws -> Int {
        Int(try database.read { try $0.rows(sql).first?.first as? Int64 } ?? 0)
    }

    /// Mac B records a run and a log line, and Mac A applies what B logged.
    private func rig() throws -> (a: Database, b: Database, state: AutomationState, batch: [Change]) {
        let a = try fresh(), b = try fresh()
        let state = AutomationState(database: b)
        state.record("watch-ci", AutomationState.Run(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "Build green"))
        state.addLog("watch-ci", date: Date(timeIntervalSince1970: 1_700_000_001), duration: 1.5, outcome: "ok", summary: "Polled", detail: "40 passed")
        return (a, b, state, try automationChanges(b))
    }

    func testARunFromAnotherMacShowsInHistoryWithItsNodeAndIsNotLoggedAgain() async throws {
        let (a, b, _, batch) = try rig()
        try a.write { try SyncLog.apply($0, batch) }

        let history = AutomationState(database: a).history("watch-ci")
        XCTAssertEqual(history.map(\.output), ["Build green"])
        XCTAssertEqual(history.first?.node, try node(b))
        let logs = AutomationState(database: a).logs(automation: "watch-ci")
        XCTAssertEqual(logs.map(\.summary), ["Polled"])
        XCTAssertEqual(logs.first?.node, try node(b))
        XCTAssertTrue(try automationChanges(a).filter { $0.nodeID == (try node(a)) }.isEmpty, "applying another Mac's rows adds no change of its own")
        XCTAssertEqual(try count(a, "SELECT COUNT(*) FROM sync_dirty"), 0)
    }

    func testTheIncomingRunKeepsItsRef() async throws {
        let (a, b, _, batch) = try rig()
        try a.write { try SyncLog.apply($0, batch) }
        let ref = try XCTUnwrap(batch.first { $0.field == "runs" }?.entry)
        let key = try XCTUnwrap(try a.read { try $0.rows("SELECT key FROM record_refs WHERE ref = ?", [ref]).first?.first as? String })
        XCTAssertEqual(AutomationState(database: a).history("watch-ci").last?.id.map(String.init), key)
        _ = b
    }

    func testApplyingTheSameRunTwiceKeepsOne() async throws {
        let (a, _, _, batch) = try rig()
        try a.write { try SyncLog.apply($0, batch) }
        try a.write { try SyncLog.apply($0, batch) }
        XCTAssertEqual(try count(a, "SELECT COUNT(*) FROM automation_runs"), 1)
        XCTAssertEqual(try count(a, "SELECT COUNT(*) FROM automation_logs"), 1)
    }

    func testTheRowReadsRanOnTheOtherMac() async throws {
        let named = SessionDevices(thisNode: "node-a", thisName: "MacBook Pro", devices: [], peers: [], tokens: [],
                                   named: [SyncedDevice(node: "node-b", name: "Mac mini", kind: .mac)], now: Date())
        XCTAssertEqual(named.ranOn(node: "node-b"), "Ran on Mac mini")
        XCTAssertEqual(named.ranOn(node: "node-z"), "Ran on Another device")
        XCTAssertNil(named.ranOn(node: "node-a"))
        XCTAssertNil(named.ranOn(node: nil))
    }
}
