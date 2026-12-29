import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// A store that watches its file logs what it reads into `SyncFiles.shared`, whichever log that is when the poll fires (#1340). A store
/// whose owner is done with it stops watching, so it never writes into the log of the next setup in the same process.
@MainActor
final class AutomationStoreWatchTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("automation-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func automation(_ id: String) -> Automation {
        Automation(id: id, name: id, enabled: true, trigger: .init(type: "interval", minutes: 20, clock: "wall"),
                   action: .init(type: "bubble", title: id, body: "Now."), createdBy: "user", agentId: "agent_default")
    }

    private func loggedIDs(_ files: SyncFiles) -> [String] {
        let rows = (try? files.database.read { try $0.rows("SELECT DISTINCT record_id FROM sync_changes WHERE record_type = ?", [SyncLog.automation]) }) ?? []
        return rows.compactMap { $0[0] as? String }
    }

    func testAStoppedStoreDoesNotLogItsFileIntoTheNextLog() async throws {
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let clock = FakeJobClock()
        let store = AutomationStore(paths: paths, watch: true, power: PowerState(source: FakePowerSource()), clock: clock)
        XCTAssertEqual(clock.pending.count, 1, "a watching store has one poll waiting")

        // The next setup's log, while the earlier store is still alive.
        let next = SyncFiles(database: try Database(path: nil, migrations: AppMigrations.all))
        SyncFiles.shared = next

        store.stopWatching()
        XCTAssertNil(store.pollInterval)
        XCTAssertTrue(clock.pending.isEmpty, "stopping cancels the poll")

        // Something else changes the file, which a running poll would read and log.
        let encoder = JSONEncoder()
        try encoder.encode(AutomationFile(automations: [automation("left-over")])).write(to: paths.file)
        clock.advance(10)
        XCTAssertEqual(loggedIDs(next), [], "nothing of the earlier store reached the next log")
    }

    func testAWatchingStoreLogsTheFileItReadsIntoTheLogThatIsCurrent() async throws {
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let clock = FakeJobClock()
        let store = AutomationStore(paths: paths, watch: true, power: PowerState(source: FakePowerSource()), clock: clock)
        let current = SyncFiles(database: try Database(path: nil, migrations: AppMigrations.all))
        SyncFiles.shared = current
        try JSONEncoder().encode(AutomationFile(automations: [automation("edited")])).write(to: paths.file)
        clock.advance(10)
        XCTAssertEqual(loggedIDs(current), ["edited"], "a poll logs into whatever log is current, which is why a stopped host must end it")
        store.stopWatching()
    }
}
