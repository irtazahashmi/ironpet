import XCTest
import IronPetKit
@testable import IronPetCore

/// The change log of `automations.json` and the dashboard folders (#637): per-field `set`s with the agent that wrote them, the user for a
/// hand edit, and deletes with a tombstone.
@MainActor
final class SyncStoreLogTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-stores-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// A database with the file log attached, as the app sets it up at launch.
    private func logged() throws -> Database {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: database)
        return database
    }

    /// The automation and dashboard changes. A fresh database also holds the baseline of agent 1, which these tests leave out.
    private func changes(_ database: Database, after: Int64 = 0) throws -> [Change] {
        BackgroundIO.waitForAll()
        return try database.read { try SyncLog.changes($0, after: after) }.filter { $0.recordType != SyncLog.agent }
    }

    private func sequence(_ database: Database) throws -> Int64 {
        BackgroundIO.waitForAll()
        return try database.read { try $0.rows("SELECT sequence FROM sync_clock WHERE id = 1").first?.first as? Int64 ?? 0 }
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func version(_ database: Database, _ type: String, _ id: String, _ field: String) throws -> FieldVersion? {
        try database.read { try SyncLog.version($0, type, id, field) }
    }

    private var automationPaths: AutomationPaths {
        AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
    }

    private func automation(_ id: String, minutes: Double = 45, agentId: String? = "agent_two") -> Automation {
        Automation(id: id, name: "Stretch \(id)", enabled: true, trigger: .init(type: "interval", minutes: minutes, clock: "wall"),
                   action: .init(type: "bubble", title: "Stretch", body: "Stand up."), agentId: agentId)
    }

    /// Writes `automations.json` the way a hand edit does, with a modification time the store has not seen.
    private func writeByHand(_ list: [Automation], at date: Date = Date().addingTimeInterval(5)) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(AutomationFile(automations: list)).write(to: automationPaths.file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: automationPaths.file.path)
    }

    private var dashboardRoot: URL { dir.appendingPathComponent("dashboards") }

    private let script = "function render(data) { return [{ type: 'text', text: 'hi' }] }"

    private func assertDeleted(_ database: Database, _ type: String, _ id: String, agent: String?, file: StaticString = #filePath,
                               line: UInt = #line) throws {
        let deletes = try changes(database).filter { $0.recordType == type && $0.recordID == id && $0.op == .delete }
        XCTAssertEqual(deletes.count, 1, "one delete", file: file, line: line)
        let delete = try XCTUnwrap(deletes.first, file: file, line: line)
        XCTAssertEqual(delete.field, "", file: file, line: line)
        XCTAssertEqual(delete.agentID, agent, file: file, line: line)
        let tombstone = try XCTUnwrap(try version(database, type, id, ""), file: file, line: line)
        let fields = try database.read {
            try $0.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field <> ''", [type, id])
        }.compactMap { ($0[0] as? String).flatMap(FieldVersion.init) }
        XCTAssertFalse(fields.isEmpty, file: file, line: line)
        XCTAssertTrue(fields.allSatisfy { $0 < tombstone }, "the tombstone is above every field version", file: file, line: line)
    }

    // MARK: S1

    func testTheFirstLoadLogsOneBaselineSetPerFieldAndASecondLoadNothing() async throws {
        try writeByHand([automation("water"), automation("stretch", agentId: nil)])
        let database = try logged()
        let store = AutomationStore(paths: automationPaths, watch: false)
        XCTAssertEqual(store.automations.count, 2)

        let log = try changes(database)
        let node = try node(database)
        XCTAssertEqual(log.count, 2 * SyncFiles.automationFields.count)
        XCTAssertTrue(log.allSatisfy { $0.op == .set && $0.recordType == SyncLog.automation && $0.nodeID == node })
        XCTAssertFalse(log.contains { $0.field == "createdBy" }, "createdBy decides approval and stays on this device")
        for id in ["water", "stretch"] {
            XCTAssertEqual(Set(log.filter { $0.recordID == id }.map(\.field)), Set(SyncFiles.automationFields), id)
        }
        XCTAssertTrue(log.filter { $0.recordID == "water" }.allSatisfy { $0.agentID == "agent_two" }, "the baseline is the owner's")
        XCTAssertTrue(log.filter { $0.recordID == "stretch" }.allSatisfy { $0.agentID == "\(node)/agent_default" }, "no owner is agent 1")
        let trigger = try XCTUnwrap(log.first { $0.recordID == "water" && $0.field == "trigger" })
        XCTAssertEqual(trigger.value, #"{"clock":"wall","minutes":45,"type":"interval"}"#, "an object field is logged as JSON")

        let before = try sequence(database)
        store.reload(force: true)
        _ = AutomationStore(paths: automationPaths, watch: false)
        XCTAssertEqual(try sequence(database), before, "a second load logs nothing")
    }

    // MARK: S2

    func testAnAgentChangingTheScheduleLogsOneSetWithItsId() async throws {
        let database = try logged()
        try writeByHand([automation("water")])
        let store = AutomationStore(paths: automationPaths, watch: false)
        let versions = try SyncFiles.automationFields.map { try version(database, SyncLog.automation, "water", $0) }
        let before = try sequence(database)

        try store.update("water", agent: AgentID("agent_x")) { $0.trigger.minutes = 30 }
        store.reload(force: true)
        store.reload()

        let log = try changes(database, after: before)
        XCTAssertEqual(log.count, 1, "\(log.map(\.field))")
        XCTAssertEqual(log.first?.op, .set)
        XCTAssertEqual(log.first?.field, "trigger")
        XCTAssertEqual(log.first?.agentID, "agent_x")
        XCTAssertEqual(log.first?.value, #"{"clock":"wall","minutes":30,"type":"interval"}"#)
        for (field, old) in zip(SyncFiles.automationFields, versions) where field != "trigger" {
            XCTAssertEqual(try version(database, SyncLog.automation, "water", field), old, field)
        }
        XCTAssertGreaterThan(try XCTUnwrap(try version(database, SyncLog.automation, "water", "trigger")), try XCTUnwrap(versions[SyncFiles.automationFields.firstIndex(of: "trigger")!]))

        // `replace` is logged the same way.
        try store.replace([automation("water", minutes: 30), automation("tea")], agent: AgentID("agent_x"))
        let added = try changes(database, after: before + 1)
        XCTAssertEqual(Set(added.map(\.recordID)), ["tea"])
        XCTAssertTrue(added.allSatisfy { $0.agentID == "agent_x" && $0.op == .set })
    }

    func testAToolCallIsLoggedWithTheCallingAgentAndSettingsAsTheUser() async throws {
        XCTAssertEqual(AutomationService.author(by: "agent:mcp", agent: "agent_x"), AgentID("agent_x"))
        XCTAssertEqual(AutomationService.author(by: "agent:cli", agent: nil), .default)
        XCTAssertNil(AutomationService.author(by: "user", agent: "agent_x"))
    }

    func testThePhoneAndTheCLIPauseAndDeleteAsAgentOne() async throws {
        let database = try logged()
        try writeByHand([automation("water"), automation("tea")])
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: AutomationStore(paths: automationPaths, watch: false), engine: engine, database: database)
        let api = AutomationsAPI(service: service)
        let node = try node(database)
        let before = try sequence(database)

        // `RemoteAutomations` and `RPCDispatcher` pass agent 1; the app passes nothing.
        try api.setEnabled("water", false, agent: .default)
        try api.setEnabled("tea", false)
        try api.delete("tea", agent: .default)

        let log = try changes(database, after: before)
        XCTAssertEqual(log.first { $0.recordID == "water" }?.agentID, "\(node)/agent_default")
        XCTAssertEqual(log.first { $0.recordID == "tea" && $0.op == .set }.map { $0.agentID }, .some(nil), "the app's toggle is the user's")
        XCTAssertEqual(log.first { $0.recordID == "tea" && $0.op == .delete }?.agentID, "\(node)/agent_default")
    }

    // MARK: S3

    func testAHandEditIsLoggedAsTheUser() async throws {
        let database = try logged()
        try writeByHand([automation("water")])
        let store = AutomationStore(paths: automationPaths, watch: false)
        let before = try sequence(database)

        var edited = automation("water")
        edited.name = "Drink water"
        try writeByHand([edited], at: Date().addingTimeInterval(60))
        store.reload()

        let log = try changes(database, after: before)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.first?.field, "name")
        XCTAssertEqual(log.first?.value, #""Drink water""#)
        XCTAssertNil(log.first?.agentID, "a hand edit has no agent: it is the user's")
        XCTAssertEqual(store.automations.first?.name, "Drink water")
    }

    func testTheStoresOwnWriteIsNotLoggedAgainAsTheUser() async throws {
        let database = try logged()
        try writeByHand([automation("water")])
        let store = AutomationStore(paths: automationPaths, watch: false)
        let before = try sequence(database)
        try store.update("water", agent: AgentID("agent_x")) { $0.enabled = false }
        store.reload()
        store.reload(force: true)
        let log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["enabled"])
        XCTAssertEqual(log.map(\.agentID), ["agent_x"])
    }

    // MARK: S4

    func testARemovedAutomationIsDeletedWithATombstone() async throws {
        let database = try logged()
        try writeByHand([automation("water"), automation("tea"), automation("eyes")])
        let store = AutomationStore(paths: automationPaths, watch: false)

        try store.replace(store.automations.filter { $0.id != "water" }, agent: AgentID("agent_x"))
        try assertDeleted(database, SyncLog.automation, "water", agent: "agent_x")

        try writeByHand([automation("eyes")], at: Date().addingTimeInterval(60))
        store.reload()
        try assertDeleted(database, SyncLog.automation, "tea", agent: nil)
        store.reload(force: true)
        XCTAssertEqual(try changes(database).filter { $0.op == .delete }.count, 2, "each automation is deleted once")

        // Added back by hand: every field is set again, above the tombstone.
        let before = try sequence(database)
        try writeByHand([automation("eyes"), automation("tea")], at: Date().addingTimeInterval(120))
        store.reload()
        let back = try changes(database, after: before)
        XCTAssertEqual(back.count, SyncFiles.automationFields.count)
        XCTAssertTrue(back.allSatisfy { $0.recordID == "tea" && $0.agentID == nil })
    }

    // MARK: S5

    func testCreatingAndUpdatingADashboardLogsItsFieldsWithTheAgent() async throws {
        let database = try logged()
        let store = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script, agent: AgentID("agent_x"))

        let created = try changes(database)
        XCTAssertEqual(Set(created.map(\.field)), Set(SyncFiles.manifestFields + ["script", "storage"]))
        XCTAssertTrue(created.allSatisfy { $0.recordType == SyncLog.dashboard && $0.recordID == "work" && $0.op == .set && $0.agentID == "agent_x" })
        XCTAssertEqual(created.first { $0.field == "script" }?.value, SyncLog.json(script))
        XCTAssertEqual(created.first { $0.field == "storage" }?.value, "null")

        var before = try sequence(database)
        var manifest = DashboardManifest(title: "Work")
        manifest.color = "teal"
        try store.update("work", manifest: manifest, script: script + "\n", agent: AgentID("agent_y"))
        var log = try changes(database, after: before)
        XCTAssertEqual(Set(log.map(\.field)), ["color", "script"])
        XCTAssertTrue(log.allSatisfy { $0.agentID == "agent_y" })

        before = try sequence(database)
        try store.merge("work", ["count": 3, "items": ["a"]], agent: AgentID("agent_z"))
        store.reload(force: true)
        log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["storage"])
        XCTAssertEqual(log.first?.value, #"{"count":3,"items":["a"]}"#)
        XCTAssertEqual(log.first?.agentID, "agent_z")
    }

    func testADashboardToolCallIsLoggedWithTheCallingAgent() async throws {
        let database = try logged()
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false))
        // The API runs the script once to check it, so it must be a real dashboard script.
        let script = "export default { view(ctx) { return Column([]); } };"
        let created = DashboardMCP.call("dashboards_create", ["id": "work", "title": "Work", "script": script], api: api, agent: AgentID("agent_x"))
        guard case .success = created else { return XCTFail("\(created)") }
        guard case .success = DashboardMCP.call("dashboards_post", ["id": "work", "data": ["count": 1]], api: api,
                                                agent: AgentID("agent_x")) else { return XCTFail() }
        let log = try changes(database).filter { $0.recordType == SyncLog.dashboard }
        XCTAssertFalse(log.isEmpty)
        XCTAssertTrue(log.allSatisfy { $0.agentID == "agent_x" }, "\(log.map(\.agentID))")
    }

    func testApprovalsAreNotLogged() async throws {
        let database = try logged()
        let store = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        var manifest = DashboardManifest(title: "Work")
        manifest.capabilities.network = ["api.github.com"]
        try store.create(id: "work", manifest: manifest, script: script)
        let before = try sequence(database)
        try store.approve("work")
        try store.deny("work")
        store.reload(force: true)
        XCTAssertEqual(try sequence(database), before)
        XCTAssertFalse(try changes(database).contains { $0.recordID.contains("approval") || $0.field.contains("approv") })
    }

    // MARK: S6

    func testAHandEditOrDeleteOfAFolderIsTheUsersAndAnInvalidFolderWaits() async throws {
        let database = try logged()
        let paths = DashboardPaths(root: dashboardRoot)
        let store = DashboardStore(paths: paths, watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script, agent: AgentID("agent_x"))

        var before = try sequence(database)
        try Data((script + "\n// edited").utf8).write(to: paths.script("work"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: paths.script("work").path)
        store.reload()
        var log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["script"])
        XCTAssertEqual(log.map(\.agentID), [nil])

        // A folder that does not validate logs nothing, then its fields once it does.
        let folder = paths.folder("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"icon": "star"}"#.utf8).write(to: paths.manifest("notes"))
        before = try sequence(database)
        store.reload()
        XCTAssertNotNil(store.problems["notes"])
        XCTAssertEqual(try sequence(database), before, "an invalid folder logs nothing")
        try Data(#"{"title": "Notes"}"#.utf8).write(to: paths.manifest("notes"))
        try Data(script.utf8).write(to: paths.script("notes"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: paths.manifest("notes").path)
        store.reload()
        log = try changes(database, after: before)
        XCTAssertEqual(Set(log.map(\.field)), Set(SyncFiles.manifestFields + ["script", "storage"]))
        XCTAssertTrue(log.allSatisfy { $0.recordID == "notes" && $0.agentID == nil })

        try FileManager.default.removeItem(at: folder)
        store.reload()
        try assertDeleted(database, SyncLog.dashboard, "notes", agent: nil)
        try store.delete("work", agent: AgentID("agent_x"))
        try assertDeleted(database, SyncLog.dashboard, "work", agent: "agent_x")
        store.reload(force: true)
        XCTAssertEqual(try changes(database).filter { $0.op == .delete }.count, 2)
    }

    // MARK: S7

    func testTheLogCatchesUpWithWritesItMissed() async throws {
        let database = try logged()
        let files = try XCTUnwrap(SyncFiles.shared)
        try writeByHand([automation("water")])
        let automations = AutomationStore(paths: automationPaths, watch: false)
        let dashboards = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        try dashboards.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script)

        // The app quits between the file and the log: here, the log is not attached while the stores write.
        SyncFiles.shared = nil
        try automations.update("water", agent: AgentID("agent_x")) { $0.name = "Drink water" }
        try automations.replace(automations.automations + [automation("tea")], agent: AgentID("agent_x"))
        try dashboards.update("work", script: script + "\n", agent: AgentID("agent_x"))
        try dashboards.create(id: "notes", manifest: DashboardManifest(title: "Notes"), script: script)
        dashboards.flush()
        try FileManager.default.removeItem(at: DashboardPaths(root: dashboardRoot).folder("notes"))
        let before = try sequence(database)

        // The next launch.
        SyncFiles.shared = files
        _ = AutomationStore(paths: automationPaths, watch: false)
        _ = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        let log = try changes(database, after: before)
        XCTAssertEqual(log.filter { $0.recordID == "water" }.map(\.field), ["name"])
        XCTAssertEqual(log.filter { $0.recordID == "tea" }.count, SyncFiles.automationFields.count)
        XCTAssertEqual(log.filter { $0.recordID == "work" }.map(\.field), ["script"])
        XCTAssertTrue(log.allSatisfy { $0.recordID != "notes" }, "a dashboard made and removed while the log was away was never logged")

        let after = try sequence(database)
        _ = AutomationStore(paths: automationPaths, watch: false)
        _ = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        XCTAssertEqual(try sequence(database), after, "no duplicate entries")
    }

    func testAFailedLogStepIsRetriedOnTheNextReload() async throws {
        let database = try logged()
        try writeByHand([automation("water")])
        let store = AutomationStore(paths: automationPaths, watch: false)
        let before = try sequence(database)

        // The log's transaction fails while the store writes.
        try database.write { try $0.execute("CREATE TRIGGER fail_log BEFORE INSERT ON sync_changes BEGIN SELECT RAISE(ABORT, 'full'); END") }
        try store.update("water", agent: AgentID("agent_x")) { $0.note = "after lunch" }
        XCTAssertEqual(try sequence(database), before)
        try database.write { try $0.execute("DROP TRIGGER fail_log") }

        var signals = 0
        let token = store.changes.observe { signals += 1 }
        store.reload()
        let log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["note"])
        XCTAssertEqual(log.map(\.agentID), ["agent_x"], "the retry keeps the author of the write")
        XCTAssertEqual(signals, 0, "a retry of the log alone changes nothing in the store")
        token.cancel()
        store.reload()
        XCTAssertEqual(try changes(database, after: before).count, 1, "no duplicate entries")
    }

    func testAMissedChangeKeepsItsAuthorWhenAnotherAgentWritesFirst() async throws {
        let database = try logged()
        try writeByHand([automation("water")])
        let store = AutomationStore(paths: automationPaths, watch: false)
        let before = try sequence(database)

        try database.write { try $0.execute("CREATE TRIGGER fail_log BEFORE INSERT ON sync_changes BEGIN SELECT RAISE(ABORT, 'full'); END") }
        try store.update("water", agent: AgentID("agent_x")) { $0.note = "after lunch" }
        try database.write { try $0.execute("DROP TRIGGER fail_log") }
        try store.update("water", agent: AgentID("agent_y")) { $0.name = "Drink water" }

        let log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["note", "name"])
        XCTAssertEqual(log.map(\.agentID), ["agent_x", "agent_y"])
        store.reload(force: true)
        XCTAssertEqual(try changes(database, after: before).count, 2, "no duplicate entries")
    }

    func testAFailedDashboardLogStepIsRetriedWithItsAgent() async throws {
        let database = try logged()
        let store = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script, agent: AgentID("agent_x"))
        try store.create(id: "notes", manifest: DashboardManifest(title: "Notes"), script: script, agent: AgentID("agent_x"))
        let before = try sequence(database)

        try database.write { try $0.execute("CREATE TRIGGER fail_log BEFORE INSERT ON sync_changes BEGIN SELECT RAISE(ABORT, 'full'); END") }
        try store.update("work", script: script + "\n", agent: AgentID("agent_y"))
        await store.waitForLog()
        try store.delete("notes", agent: AgentID("agent_y"))
        await store.waitForLog()
        XCTAssertEqual(try sequence(database), before)
        try database.write { try $0.execute("DROP TRIGGER fail_log") }

        store.reload()
        await store.waitForLog()
        let log = try changes(database, after: before)
        XCTAssertEqual(log.filter { $0.recordID == "work" }.map(\.field), ["script"])
        XCTAssertTrue(log.allSatisfy { $0.agentID == "agent_y" }, "\(log.map(\.agentID))")
        try assertDeleted(database, SyncLog.dashboard, "notes", agent: "agent_y")
        let after = try sequence(database)
        store.reload()
        store.reload(force: true)
        await store.waitForLog()
        XCTAssertEqual(try sequence(database), after, "no duplicate entries")
    }

    func testAMissedDashboardChangeKeepsItsAuthorWhenAnotherAgentWritesFirst() async throws {
        let database = try logged()
        let store = DashboardStore(paths: DashboardPaths(root: dashboardRoot), watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script, agent: AgentID("agent_x"))
        let before = try sequence(database)

        try database.write { try $0.execute("CREATE TRIGGER fail_log BEFORE INSERT ON sync_changes BEGIN SELECT RAISE(ABORT, 'full'); END") }
        try store.update("work", script: script + "\n", agent: AgentID("agent_x"))
        await store.waitForLog()
        try database.write { try $0.execute("DROP TRIGGER fail_log") }
        try store.merge("work", ["count": 1], agent: AgentID("agent_y"))
        await store.waitForLog()

        let log = try changes(database, after: before)
        XCTAssertEqual(log.map(\.field), ["script", "storage"])
        XCTAssertEqual(log.map(\.agentID), ["agent_x", "agent_y"])
        store.reload(force: true)
        XCTAssertEqual(try changes(database, after: before).count, 2, "no duplicate entries")
    }

    // MARK: Migration

    func testAgentIDTakesNullAfterMigration611() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let notNull = try database.read { try $0.rows("SELECT \"notnull\" FROM pragma_table_info('sync_changes') WHERE name = 'agent_id'") }
        XCTAssertEqual(notNull.first?.first as? Int64, 0)
    }
}
