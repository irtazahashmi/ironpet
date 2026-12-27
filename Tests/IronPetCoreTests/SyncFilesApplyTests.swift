import XCTest
import IronPetKit
@testable import IronPetCore

/// Peer sync of the files on the Mac (#658): changes another node made to automations and dashboards are written into
/// `automations.json` and the dashboard folders without being logged again, an automation runs only on its host, and approvals stay
/// on the device that gave them.
@MainActor
final class SyncFilesApplyTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-files-apply-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func changes(_ database: Database) throws -> [Change] {
        BackgroundIO.waitForAll()
        return try database.read { try SyncLog.changes($0) }
    }

    /// Makes `database` the change log the stores write to, as the app does at launch.
    private func use(_ database: Database) { SyncFiles.shared = SyncFiles(database: database) }

    private func automationPaths(_ name: String) -> AutomationPaths {
        AutomationPaths(file: dir.appendingPathComponent("\(name)/automations.json"), directory: dir.appendingPathComponent("\(name)/automations"))
    }

    private func dashboardPaths(_ name: String) -> DashboardPaths { DashboardPaths(root: dir.appendingPathComponent("\(name)/dashboards")) }

    private func automation(_ id: String, command: String? = nil, createdBy: String = "user") -> Automation {
        Automation(id: id, name: "Stretch \(id)", enabled: true, trigger: .init(type: "interval", minutes: 45, clock: "wall"),
                   action: command.map { .init(type: "shell", command: $0) } ?? .init(type: "bubble", title: "Stretch", body: "Stand up."),
                   createdBy: createdBy, agentId: "agent_default")
    }

    private func service(_ store: AutomationStore, _ database: Database) -> AutomationService {
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        return AutomationService(store: store, engine: engine, database: database)
    }

    /// Applies every change `from` holds to `to`, the way a push does: the merge in one write, then the files.
    private func apply(_ from: Database, to: Database, automations: AutomationStore? = nil, dashboards: DashboardStore? = nil) async throws {
        use(to)
        let batch = try changes(from)
        try to.write { try SyncLog.apply($0, batch) }
        automations?.applySynced()
        await dashboards?.applySynced()
    }

    /// The changes `database` logged as its own.
    private func own(_ database: Database) throws -> [Change] {
        let node = try node(database)
        return try changes(database).filter { $0.nodeID == node }
    }

    /// The automations in the file as it is on disk.
    private func onDisk(_ paths: AutomationPaths) throws -> [Automation] {
        let parsed = AutomationValidator.parse(try Data(contentsOf: paths.file))
        XCTAssertEqual(parsed.errors, [])
        return parsed.automations
    }

    /// Every file under `url` with its bytes, and the log's rows.
    private func state(_ urls: [URL], _ database: Database) throws -> [String] {
        var out: [String] = []
        for url in urls {
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for file in files.sorted(by: { $0.path < $1.path }) {
                guard let data = try? Data(contentsOf: file) else { continue }
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                out.append("\(file.lastPathComponent)|\(data.base64EncodedString())|\(attributes[.modificationDate] ?? "")")
            }
        }
        return out + (try database.read { db in
            try ["SELECT id FROM sync_changes ORDER BY id", "SELECT record_type, record_id, field, version, value FROM sync_versions ORDER BY 1, 2, 3",
                 "SELECT record_type, record_id FROM sync_files_pending ORDER BY 1, 2"]
                .flatMap { try db.rows($0).map { $0.map { "\($0 ?? "nil")" }.joined(separator: "|") } }
        })
    }

    // MARK: Automations

    func testAnAutomationFromAnotherNodeIsHostedThereAndDoesNotRunHere() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        let theirs = AutomationStore(paths: automationPaths("other"), watch: false)
        try theirs.replace([automation("tea")], agent: .default)
        XCTAssertEqual(theirs.automations.first?.host, try node(other))

        use(mac)
        let store = AutomationStore(paths: automationPaths("mac"), watch: false)
        let service = service(store, mac)
        let before = try own(mac)
        try await apply(other, to: mac, automations: store)

        let tea = try XCTUnwrap(try onDisk(store.paths).first { $0.id == "tea" })
        XCTAssertEqual(tea.host, try node(other))
        XCTAssertEqual(tea.name, "Stretch tea")
        XCTAssertEqual(tea.createdBy, "remote:\(try node(other))", "an automation from another node is not the user's own here")
        XCTAssertEqual(store.automations, try onDisk(store.paths))
        XCTAssertFalse(service.engine.automations.contains { $0.id == "tea" }, "the runner leaves an automation hosted elsewhere")
        XCTAssertEqual(try own(mac).map(\.id), before.map(\.id), "the applied change is not logged again as the Mac's")
        do {
            _ = try await AutomationsAPI(service: service).runNow("tea")
            XCTFail("an automation hosted elsewhere does not run here on request either")
        } catch let error as APIError {
            XCTAssertEqual(error.code, .conflict)
        }

        // The other node deletes it: the delete is final here too.
        use(other)
        try theirs.replace([], agent: .default)
        try await apply(other, to: mac, automations: store)
        XCTAssertEqual(try onDisk(store.paths).map(\.id), [])
        XCTAssertEqual(try own(mac).map(\.id), before.map(\.id))
    }

    func testAnAutomationCreatedHereIsHostedHereAndRuns() async throws {
        let mac = try fresh()
        use(mac)
        let store = AutomationStore(paths: automationPaths("mac"), watch: false)
        let service = service(store, mac)
        try store.replace([automation("water")], agent: .default)

        XCTAssertEqual(try onDisk(store.paths).first?.host, try node(mac))
        XCTAssertEqual(service.engine.automations.map(\.id), ["water"])
        let host = try own(mac).filter { $0.recordType == SyncLog.automation && $0.field == "host" }
        XCTAssertEqual(host.map(\.value), ["\"\(try node(mac))\""], "the host is logged, so other nodes know where it runs")
    }

    func testExistingAutomationsAreHostedOnThisMacWhenTheAppUpdates() async throws {
        let mac = try fresh()
        let paths = automationPaths("mac")
        try FileManager.default.createDirectory(at: paths.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(AutomationFile(automations: [automation("water"), automation("eyes")])).write(to: paths.file)

        // As at launch: the store reads its file before the change log is open, and again once it is.
        let store = AutomationStore(paths: paths, watch: false)
        XCTAssertEqual(store.automations.map(\.host), [nil, nil])
        use(mac)
        store.reload(force: true)

        XCTAssertEqual(try onDisk(paths).map(\.host), [try node(mac), try node(mac)])
        XCTAssertEqual(store.automations.map(\.host), [try node(mac), try node(mac)])
        XCTAssertEqual(service(store, mac).engine.automations.map(\.id), ["water", "eyes"], "they keep running")
    }

    func testARemoteChangeLeavesTheMacsApprovalsAsTheyWere() async throws {
        let mac = try fresh(), other = try fresh()
        use(mac)
        let store = AutomationStore(paths: automationPaths("mac"), watch: false)
        let service = service(store, mac)
        try store.replace([automation("backup", command: "rsync -a ~/notes /Volumes/b", createdBy: "agent:ghost")], agent: .default)
        XCTAssertTrue(service.needsApproval(try XCTUnwrap(store.automations.first)))
        service.approve("backup")
        let approved = service.engine.state.approved("backup")
        XCTAssertNotNil(approved)

        // The other node has the automation, and sends approval state the Mac must not take: `createdBy` "user" skips approval.
        use(other)
        let macChanges = try changes(mac)
        try other.write { try SyncLog.apply($0, macChanges) }
        let otherNode = try node(other)
        let sequence = try other.read { try $0.rows("SELECT sequence FROM sync_clock").first?.first as? Int64 } ?? 0
        let version = FieldVersion(wallMs: Int64(Date().timeIntervalSince1970 * 1000) + 60_000, counter: 0, node: otherNode)
        func change(_ n: Int64, _ field: String, _ value: String) -> Change {
            Change(id: Change.id(node: otherNode, sequence: sequence + n), recordType: SyncLog.automation, recordID: "backup", field: field,
                   op: .set, value: value, version: FieldVersion(wallMs: version.wallMs, counter: Int(n), node: otherNode), nodeID: otherNode,
                   agentID: nil)
        }
        let approvalState = [change(1, "createdBy", "\"user\""), change(2, "approved", "true"), change(3, "capabilities", "{\"run\":[\"rm\"]}")]
        use(mac)
        try mac.write { try SyncLog.apply($0, approvalState) }
        store.applySynced()
        var backup = try XCTUnwrap(store.automations.first)
        XCTAssertEqual(backup.createdBy, "agent:ghost")
        XCTAssertEqual(try onDisk(store.paths).first?.createdBy, "agent:ghost")
        XCTAssertEqual(service.engine.state.approved("backup"), approved)
        XCTAssertFalse(service.needsApproval(backup))

        // A new command from the other node is that node's, and waits for the user here; the approval given here stays as it was.
        let command = #"{"command":"rm -rf ~/notes","type":"shell"}"#
        try mac.write { try SyncLog.apply($0, [change(4, "action", command)]) }
        store.applySynced()
        backup = try XCTUnwrap(store.automations.first)
        XCTAssertEqual(backup.action.command, "rm -rf ~/notes")
        XCTAssertEqual(backup.createdBy, "remote:\(otherNode)")
        XCTAssertTrue(service.needsApproval(backup))
        XCTAssertEqual(service.engine.state.approved("backup"), approved)
    }

    // MARK: Dashboards

    private let manifest = DashboardManifest(title: "Work", icon: "chart.bar", color: "blue",
                                             capabilities: DashboardCapabilities(run: ["gh pr list"]))

    func testADashboardEditedOnAnotherNodeShowsHereAndIsNotLoggedAgain() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        let theirs = DashboardStore(paths: dashboardPaths("other"), watch: false)
        try theirs.create(id: "work", manifest: manifest, script: "function render() { return 'one' }")

        use(mac)
        let store = DashboardStore(paths: dashboardPaths("mac"), watch: false)
        let before = try own(mac)
        try await apply(other, to: mac, dashboards: store)
        XCTAssertEqual(store.dashboard("work")?.manifest.title, "Work")
        XCTAssertEqual(store.dashboard("work")?.script, "function render() { return 'one' }")

        use(other)
        var edited = manifest
        edited.title = "Work today"
        try theirs.update("work", manifest: edited, script: "function render() { return 'two' }")
        try theirs.setData("work", ["count": 3, "note": "a/b"])
        try await apply(other, to: mac, dashboards: store)

        XCTAssertEqual(store.dashboard("work")?.manifest.title, "Work today")
        XCTAssertEqual(store.dashboard("work")?.script, "function render() { return 'two' }")
        XCTAssertEqual(store.data("work")["count"] as? Int, 3)
        XCTAssertEqual(store.data("work")["note"] as? String, "a/b")
        XCTAssertEqual(try own(mac).map(\.id), before.map(\.id), "the applied change is not logged again as the Mac's")
        store.reload(force: true)
        XCTAssertEqual(try own(mac).map(\.id), before.map(\.id), "a later read of the folders logs nothing either")

        use(other)
        try theirs.delete("work")
        try await apply(other, to: mac, dashboards: store)
        XCTAssertNil(store.dashboard("work"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.folder("work").path))
        XCTAssertEqual(try own(mac).map(\.id), before.map(\.id))
    }

    func testADashboardsCapabilitiesFromAnotherNodeWaitForTheUserHere() async throws {
        let mac = try fresh(), other = try fresh()
        use(mac)
        let store = DashboardStore(paths: dashboardPaths("mac"), watch: false)
        try store.create(id: "work", manifest: manifest, script: "")
        try store.approve("work")
        await BackgroundIO.waitForAll()
        let approvals = try Data(contentsOf: store.paths.approvals)

        use(other)
        let theirs = DashboardStore(paths: dashboardPaths("other"), watch: false)
        try await apply(mac, to: other, dashboards: theirs)
        XCTAssertTrue(theirs.allowed("work").isEmpty, "the Mac's approval does not reach the other node")
        var wider = manifest
        wider.capabilities.network = ["api.github.com"]
        use(other)
        try theirs.update("work", manifest: wider)
        try await apply(other, to: mac, dashboards: store)

        XCTAssertEqual(store.dashboard("work")?.manifest.capabilities.network, ["api.github.com"])
        XCTAssertEqual(try Data(contentsOf: store.paths.approvals), approvals)
        XCTAssertEqual(store.allowed("work"), ["run:gh pr list"])
        XCTAssertEqual(store.undecided("work"), ["network:api.github.com"])
    }

    // MARK: Twice, and after a restart

    func testTheSameBatchAppliedTwiceChangesNothing() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        try AutomationStore(paths: automationPaths("other"), watch: false).replace([automation("tea"), automation("water")], agent: .default)
        try DashboardStore(paths: dashboardPaths("other"), watch: false).create(id: "work", manifest: manifest, script: "render()")

        use(mac)
        let automations = AutomationStore(paths: automationPaths("mac"), watch: false)
        let dashboards = DashboardStore(paths: dashboardPaths("mac"), watch: false)
        try await apply(other, to: mac, automations: automations, dashboards: dashboards)
        XCTAssertEqual(automations.automations.map(\.id), ["tea", "water"])
        XCTAssertNotNil(dashboards.dashboard("work"))
        let once = try state([automationPaths("mac").file, dashboardPaths("mac").root], mac)

        try await apply(other, to: mac, automations: automations, dashboards: dashboards)
        XCTAssertEqual(try state([automationPaths("mac").file, dashboardPaths("mac").root], mac), once)
    }

    func testChangesMergedBeforeTheAppQuitAreWrittenAtTheNextLaunch() async throws {
        let mac = try fresh(), other = try fresh()
        use(other)
        try AutomationStore(paths: automationPaths("other"), watch: false).replace([automation("tea")], agent: .default)
        try DashboardStore(paths: dashboardPaths("other"), watch: false).create(id: "work", manifest: manifest, script: "render()")

        // The merge commits, and the app quits before the files are written.
        try await apply(other, to: mac)
        let pending = try mac.read { try $0.rows("SELECT record_type, record_id FROM sync_files_pending ORDER BY 1, 2") }
        XCTAssertEqual(pending.map { "\($0[0] ?? "")/\($0[1] ?? "")" }, ["automation/tea", "dashboard/work"])

        let automations = AutomationStore(paths: automationPaths("mac"), watch: false)
        let dashboards = DashboardStore(paths: dashboardPaths("mac"), watch: false)
        automations.applySynced()
        await dashboards.applySynced()
        XCTAssertEqual(try onDisk(automations.paths).map(\.id), ["tea"])
        XCTAssertEqual(dashboards.dashboard("work")?.script, "render()")
        XCTAssertTrue(try mac.read { try $0.rows("SELECT 1 FROM sync_files_pending") }.isEmpty)
    }
}
