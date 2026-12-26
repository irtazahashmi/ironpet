import XCTest
import IronPetKit
@testable import IronPetCore

/// The last run of each automation comes from a cache that every writer of runs keeps current (#1220).
@MainActor
final class AutomationLastRunCacheTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-lastrun-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func automation(_ id: String) -> Automation {
        Automation(id: id, name: "Stretch \(id)", enabled: true, trigger: .init(type: "interval", minutes: 45, clock: "wall"),
                   action: .init(type: "bubble", title: "Stretch", body: "Stand up."))
    }

    private func rig(_ ids: [String], database: Database? = nil) throws -> (AutomationService, AutomationsAPI, AutomationState, Database) {
        let database = try database ?? Database(path: nil, migrations: AppMigrations.all)
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let encoder = JSONEncoder()
        try encoder.encode(AutomationFile(automations: ids.map(automation))).write(to: paths.file)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: AutomationStore(paths: paths, watch: false), engine: engine, database: database)
        let state = AutomationState(database: database, prefill: false)
        engine.state = state
        return (service, AutomationsAPI(service: service), state, database)
    }

    private func fresh(_ state: AutomationState, _ id: String) -> AutomationState.Run? { state.history(id, limit: 1).last }

    func testWarmCacheAnswersSummaryAndStatusWithoutQueriesOrWrites() async throws {
        let ids = (0..<40).map { "auto\($0)" }
        let (service, api, state, database) = try rig(ids)
        for id in ids { for n in 0..<5 { state.record(id, .init(date: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)), outcome: "ok", output: "run \(n)")) } }
        state.warmLastRuns()
        _ = state.records.refs(.auto, ids)

        let commits = Counter(), queries = Counter()
        database.observeCommits { commits.bump() }
        state.onHistoryQuery = { queries.bump() }
        for _ in 0..<10 {
            for a in service.store.automations {
                // What `RemoteAutomations.list` calls per automation.
                XCTAssertEqual(try api.status(a.id).lastRun?.output, "run 4")
                XCTAssertNotNil(api.ref(a.id))
                XCTAssertEqual((service.summary(a)["lastRun"] as? [String: String])?["output"], "run 4")
            }
        }
        XCTAssertEqual(queries.count, 0)
        XCTAssertEqual(commits.count, 0)
    }

    func testARecordedRunReplacesTheCachedOne() async throws {
        let (_, api, state, _) = try rig(["x"])
        state.warmLastRuns()
        XCTAssertNil(try api.status("x").lastRun)
        state.record("x", .init(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "one"))
        XCTAssertEqual(state.lastRun("x"), fresh(state, "x"))
        for n in 0..<(AutomationState.historyLimit + 3) {
            state.record("x", .init(date: Date(timeIntervalSince1970: 1_700_000_100 + Double(n)), outcome: "ok", output: "n\(n)"))
        }
        XCTAssertEqual(state.lastRun("x"), fresh(state, "x"))
        XCTAssertEqual(try api.status("x").lastRun?.output, "n\(AutomationState.historyLimit + 2)")
    }

    func testARunThatArrivesThroughSyncShowsAfterApplySynced() async throws {
        let b = try Database(path: nil, migrations: AppMigrations.all)
        let remote = AutomationState(database: b, prefill: false)
        remote.record("x", .init(date: Date(timeIntervalSince1970: 1_700_000_500), outcome: "ok", output: "from b"))
        let batch = try b.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.automation }

        let (service, api, state, a) = try rig(["x"])
        state.record("x", .init(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "local"))
        state.warmLastRuns()
        XCTAssertEqual(state.lastRun("x")?.output, "local")
        try a.write { try SyncLog.apply($0, batch) }
        api.applySynced()
        XCTAssertEqual(state.lastRun("x")?.output, "from b")
        XCTAssertEqual(state.lastRun("x"), fresh(state, "x"))
        XCTAssertEqual((service.summary(service.store.automations[0])["lastRun"] as? [String: String])?["output"], "from b")
    }

    func testPruneAndForgetDropTheCachedRun() async throws {
        let (_, _, state, _) = try rig(["old", "gone"])
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        state.record("old", .init(date: now.addingTimeInterval(-40 * 86_400), outcome: "ok", output: "stale"))
        state.record("gone", .init(date: now, outcome: "ok", output: "fresh"))
        state.warmLastRuns()
        XCTAssertEqual(state.lastRun("old")?.output, "stale")

        state.prune(now: now)
        XCTAssertNil(state.lastRun("old"))
        XCTAssertEqual(state.lastRun("old"), fresh(state, "old"))
        XCTAssertEqual(state.lastRun("gone"), fresh(state, "gone"))

        state.forget("gone")
        XCTAssertNil(state.lastRun("gone"))
        XCTAssertEqual(state.lastRun("gone"), fresh(state, "gone"))
    }

    func testAMissBeforeTheFillReadsOnceForThatAutomation() async throws {
        let (_, _, state, _) = try rig(["x"])
        state.record("x", .init(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "one"))
        let queries = Counter()
        state.onHistoryQuery = { queries.bump() }
        XCTAssertEqual(state.lastRun("x")?.output, "one")
        XCTAssertEqual(state.lastRun("x")?.output, "one")
        XCTAssertEqual(queries.count, 0, "record stored the run it wrote")
        state.reloadLastRuns()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(state.lastRun("x")?.output, "one")
        XCTAssertEqual(queries.count, 1)
    }
}
