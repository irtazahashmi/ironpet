import XCTest
import IronPetKit
@testable import IronPetCore

/// Two devices that were used apart, then paired (#705, #795): an automation id both created, and agents with the same setup, exist
/// once afterwards, and a second sync merges nothing again.
@MainActor
final class SyncMergeDuplicatesTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-merge-dup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }
    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }
    private func use(_ database: Database) { SyncFiles.shared = SyncFiles(database: database) }

    private func paths(_ name: String) -> AutomationPaths {
        AutomationPaths(file: dir.appendingPathComponent("\(name)/automations.json"), directory: dir.appendingPathComponent("\(name)/automations"))
    }

    private func brief(title: String, enabled: Bool = true) -> Automation {
        Automation(id: "daily", name: "Daily brief", enabled: enabled, trigger: .init(type: "interval", minutes: 60, clock: "wall"),
                   action: .init(type: "bubble", title: title, body: "Good morning."), createdBy: "user", agentId: "agent_default")
    }

    /// One pairing: each side applies what the other held before either applied anything, then both apply the rest, as the exchange does.
    private func pair(_ a: Database, _ storeA: AutomationStore?, _ b: Database, _ storeB: AutomationStore?) throws {
        for _ in 0..<2 {
            let fromA = try changes(a), fromB = try changes(b)
            use(a)
            try a.write { try SyncLog.apply($0, fromB) }
            storeA?.applySynced()
            use(b)
            try b.write { try SyncLog.apply($0, fromA) }
            storeB?.applySynced()
        }
    }

    private func addAgent(_ database: Database, id: String, name: String, instructions: String = "Review diffs.", model: String? = "sonnet",
                          created: Double) throws {
        try database.write { db in
            let number = ((try db.rows("SELECT MAX(number) FROM agents").first?.first as? Int64) ?? 1) + 1
            try db.execute("""
                INSERT INTO agents(id, number, name, pet, agent_cli, model, cli_models, instructions, permissions, legacy_imported, created, updated, enabled)
                VALUES(?, ?, ?, NULL, 'claude', ?, '{}', ?, '{}', 1, ?, ?, 1)
                """, [id, number, name, model, instructions, created, created])
            try SyncLog.record(db, now: Date(timeIntervalSince1970: created))
        }
    }

    private func agentIDs(_ database: Database) throws -> [String] {
        try database.read { try $0.rows("SELECT id FROM agents WHERE id NOT LIKE '%agent_default' ORDER BY id").compactMap { $0[0] as? String } }
    }

    // MARK: S1 automations

    func testAnAutomationBothDevicesCreatedKeepsOneWholeDefinitionAndOneHost() async throws {
        let a = try fresh(), b = try fresh()
        use(a)
        let storeA = AutomationStore(paths: paths("a"), watch: false)
        try storeA.replace([brief(title: "From A")], agent: .default)
        Thread.sleep(forTimeInterval: 0.05)
        use(b)
        let storeB = AutomationStore(paths: paths("b"), watch: false)
        try storeB.replace([brief(title: "From B")], agent: .default)
        // A changes one field after B made its own: the field-by-field rule would mix this edit with B's definition.
        Thread.sleep(forTimeInterval: 0.05)
        use(a)
        try storeA.replace([brief(title: "From A", enabled: false)], agent: .default)

        try pair(a, storeA, b, storeB)

        let onA = try XCTUnwrap(storeA.automations.first), onB = try XCTUnwrap(storeB.automations.first)
        XCTAssertEqual(storeA.automations.count, 1)
        XCTAssertEqual(storeB.automations.count, 1)
        XCTAssertEqual(onA.action, onB.action)
        XCTAssertEqual(onA.enabled, onB.enabled)
        XCTAssertEqual(onA.host, onB.host)
        XCTAssertEqual(onA.action.title, "From A", "the definition with the latest change wins whole")
        XCTAssertFalse(onA.enabled)
        XCTAssertEqual(onA.host, try node(a))
    }

    // MARK: S2 agents

    func testAgentsWithTheSameSetupMergeIntoTheLowerIdAndThreadsMoveToIt() async throws {
        let a = try fresh(), b = try fresh()
        try addAgent(a, id: "agent_bbbb", name: "Reviewer", created: 1_000)
        try addAgent(b, id: "agent_aaaa", name: "Reviewer", created: 1_001)
        try addAgent(a, id: "agent_other", name: "Writer", created: 1_002)
        try addAgent(b, id: "agent_writer2", name: "Writer", instructions: "Write.", created: 1_003)
        // A thread on each Mac, named for its own Reviewer.
        for (database, thread, agent) in [(a, "thread-a", "agent_bbbb"), (b, "thread-b", "agent_aaaa")] {
            let owner = try node(database)
            try database.write { db in
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.chatThread, id: thread, fields: [("agent_id", agent), ("owner", owner)]),
                                agent: .default)
            }
        }

        try pair(a, nil, b, nil)

        for database in [a, b] {
            XCTAssertEqual(try agentIDs(database), ["agent_aaaa", "agent_other", "agent_writer2"], "one Reviewer, and the different Writers stay apart")
            let threads = try database.read { try $0.rows("SELECT record_id, value FROM sync_versions WHERE record_type = ? AND field = 'agent_id' ORDER BY 1",
                                                          [SyncLog.chatThread]) }.map { "\($0[0] ?? "")=\($0[1] ?? "")" }
            XCTAssertEqual(threads, ["thread-a=\"agent_aaaa\"", "thread-b=\"agent_aaaa\""])
        }
    }

    func testAnAutomationThatNamesAMergedAgentMovesToTheSurvivor() async throws {
        let a = try fresh(), b = try fresh()
        try addAgent(a, id: "agent_bbbb", name: "Reviewer", created: 1_000)
        try addAgent(b, id: "agent_aaaa", name: "Reviewer", created: 1_001)
        try a.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.automation, id: "watch", fields: [("agentId", "agent_bbbb")]), agent: .default)
        }

        try pair(a, nil, b, nil)

        for database in [a, b] {
            let named = try database.read { try $0.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = 'watch' AND field = 'agentId'",
                                                        [SyncLog.automation]) }.map { $0[0] as? String }
            XCTAssertEqual(named, ["\"agent_aaaa\""])
        }
    }

    // MARK: S3 repeat

    func testSyncingAgainAfterTheMergeMergesAndDuplicatesNothing() async throws {
        let a = try fresh(), b = try fresh()
        use(a)
        let storeA = AutomationStore(paths: paths("a"), watch: false)
        try storeA.replace([brief(title: "From A")], agent: .default)
        use(b)
        let storeB = AutomationStore(paths: paths("b"), watch: false)
        try storeB.replace([brief(title: "From B")], agent: .default)
        try addAgent(a, id: "agent_bbbb", name: "Reviewer", created: 1_000)
        try addAgent(b, id: "agent_aaaa", name: "Reviewer", created: 1_001)

        try pair(a, storeA, b, storeB)
        let counts = (try changes(a).count, try changes(b).count)
        let agents = try agentIDs(a), automations = storeA.automations

        try pair(a, storeA, b, storeB)
        try pair(a, storeA, b, storeB)

        XCTAssertEqual(try changes(a).count, counts.0)
        XCTAssertEqual(try changes(b).count, counts.1)
        XCTAssertEqual(try agentIDs(a), agents)
        XCTAssertEqual(try agentIDs(b), agents)
        XCTAssertEqual(storeA.automations, automations)
        XCTAssertEqual(storeB.automations.count, 1)
    }

    func testAgentsOfAnotherNodesAgentOneAreNotMerged() async throws {
        let a = try fresh(), b = try fresh()
        try pair(a, nil, b, nil)
        XCTAssertEqual(try agentIDs(a), [])
        XCTAssertEqual(try agentIDs(b), [])
    }

    func testAThreadFileOfThisMacMovesToTheSurvivingAgent() async throws {
        let before = ThreadStore.directory
        defer { ThreadStore.directory = before }
        let a = try fresh(), b = try fresh()
        try addAgent(a, id: "agent_bbbb", name: "Reviewer", created: 1_000)
        try addAgent(b, id: "agent_aaaa", name: "Reviewer", created: 1_001)
        ThreadStore.directory = dir.appendingPathComponent("threads-a")
        use(a)
        ThreadStore.save(ChatThread(id: "thread-a", title: "Review", workspace: "", updatedAt: Date(), items: [], agent: "claude",
                                    agentId: "agent_bbbb", owner: try node(a)))

        try pair(a, nil, b, nil)
        use(a)
        XCTAssertEqual(ThreadStore.applySynced(), ["thread-a"])

        XCTAssertEqual(ThreadStore.load("thread-a")?.agentId, "agent_aaaa", "the thread file of this Mac names the surviving agent")
        XCTAssertEqual(ThreadStore.applySynced(), [], "a second pass changes nothing")
    }
}
