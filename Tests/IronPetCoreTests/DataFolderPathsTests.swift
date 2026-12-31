import XCTest
import IronPetKit
@testable import IronPetCore

/// #1377 item 10: scripts that came from another computer name its home folder. The server rewrites those paths to its own data folder
/// at start, keeps the approvals valid and logs nothing to sync.
@MainActor
final class DataFolderPathsTests: XCTestCase {
    private var root: URL!
    private let oldScript = "/Users/olduser/.ironpet/scripts/claude-usage.sh"
    private let oldAutomationScript = "/Users/olduser/.ironpet/scripts/x.sh"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-datafolder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: root)
    }

    private var newScript: String { root.path + "/scripts/claude-usage.sh" }
    private var newAutomationScript: String { root.path + "/scripts/x.sh" }

    private func touch(_ path: String) throws {
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path))
    }

    // MARK: Text

    func testOnlyAPathWhoseOldFileIsMissingAndNewFileExistsIsRewritten() async throws {
        try touch(newScript)
        let text = "run \(oldScript) --flag and \(oldAutomationScript) and ~/.ironpet/scripts/claude-usage.sh"
        let fixed = DataFolderPaths.rewritten(text, root: root)
        XCTAssertEqual(fixed, "run \(newScript) --flag and \(oldAutomationScript) and ~/.ironpet/scripts/claude-usage.sh",
                       "x.sh has no copy here, and a ~ path has no home folder to replace")
        XCTAssertEqual(DataFolderPaths.rewritten(fixed, root: root), fixed, "a second run changes nothing")
        XCTAssertEqual(DataFolderPaths.rewritten(text, root: root, exists: { _ in true }), text, "an old file that exists is left alone")
    }

    func testAPathInAJSONStringWithEscapedSlashesKeepsItsEscaping() async throws {
        try touch(newScript)
        let escaped = oldScript.replacingOccurrences(of: "/", with: "\\/")
        let fixed = DataFolderPaths.rewritten("{\"run\":\"\(escaped) --x\"}", root: root)
        XCTAssertEqual(fixed, "{\"run\":\"\(newScript.replacingOccurrences(of: "/", with: "\\/")) --x\"}")
    }

    // MARK: S6

    /// S6: the dashboard's manifest, `main.js` and approval, and the automation's command, name the new paths. The dashboard stays
    /// approved, the automation needs no new approval, and the change log gets no entry for the rewrite.
    func testTheRewriteKeepsApprovalsAndLogsNothing() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: database)
        let dashboards = root.appendingPathComponent("dashboards")

        let first = DashboardStore(paths: DashboardPaths(root: dashboards), watch: false)
        let script = "export default { view() { const r = ironpet.run(\"\(oldScript)\", []); return Column([Text(r.stdout)]); } };"
        try first.create(id: "usage", manifest: DashboardManifest(title: "Usage", capabilities: .init(run: [oldScript])), script: script)
        try first.approve("usage")
        first.flush()
        await BackgroundIO.waitForAll()

        let automation = Automation(id: "tail", name: "Tail", trigger: .init(type: "stream", command: oldAutomationScript),
                                    action: .init(type: "bubble", title: "Line", body: "{line}"), createdBy: "claude")
        let file = AutomationFile(automations: [automation])
        try JSONEncoder().encode(file).write(to: root.appendingPathComponent("automations.json"))
        // The store reads the hand-written file once, as the server did before the folder moved, and logs the automation.
        let paths = AutomationPaths(file: root.appendingPathComponent("automations.json"), directory: root.appendingPathComponent("automations"))
        _ = AutomationStore(paths: paths, defaults: { [] }, watch: false)
        let state = AutomationState(database: database)
        state.setApproved("tail", AutomationState.hash(try XCTUnwrap(automation.riskText)))
        await BackgroundIO.waitForAll()
        let before = try database.read { try SyncLog.changes($0) }
        let logged = before.count
        XCTAssertGreaterThan(logged, 0)

        try touch(newScript)
        try touch(newAutomationScript)
        let result = DataFolderPaths.rewrite(root: root, database: database)
        XCTAssertEqual(result.files, 4, "manifest.json, main.js, approvals.json and automations.json")
        XCTAssertEqual(result.automationApprovals, 1)
        XCTAssertGreaterThan(result.loggedValues, 0)

        func read(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        for name in ["dashboards/usage/manifest.json", "dashboards/usage/main.js", "dashboards/approvals.json"] {
            let text = try read(name)
            let plain = text.replacingOccurrences(of: "\\/", with: "/")
            XCTAssertTrue(plain.contains(newScript), name)
            XCTAssertFalse(plain.contains("olduser"), name)
        }
        let automationsText = try read("automations.json").replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(automationsText.contains(newAutomationScript))
        XCTAssertFalse(automationsText.contains("olduser"))

        let second = DashboardStore(paths: DashboardPaths(root: dashboards), watch: false)
        XCTAssertEqual(second.dashboard("usage")?.manifest.capabilities.run, [newScript])
        XCTAssertTrue(second.dashboard("usage")?.script.contains(newScript) == true)
        XCTAssertEqual(second.allowed("usage"), ["run:\(newScript)"], "the dashboard stays approved")
        XCTAssertTrue(second.undecided("usage").isEmpty)

        let store = AutomationStore(paths: paths, defaults: { [] }, watch: false)
        XCTAssertNil(store.error)
        let rewritten = try XCTUnwrap(store.automations.first { $0.id == "tail" })
        XCTAssertEqual(rewritten.trigger.command, newAutomationScript)
        XCTAssertEqual(state.approved("tail"), AutomationState.hash(try XCTUnwrap(rewritten.riskText)), "no new approval is asked for")

        second.flush()
        await BackgroundIO.waitForAll()
        let after = try database.read { try SyncLog.changes($0) }
        XCTAssertEqual(after.count, logged, "the rewrite adds nothing to the change log: \(after.dropFirst(logged).map { "\($0.recordType)/\($0.recordID).\($0.field)=\($0.value.prefix(60))" })")

        XCTAssertTrue(DataFolderPaths.rewrite(root: root, database: database).isEmpty, "it is idempotent")
    }

    func testAFolderWithNothingToFixIsLeftAlone() async throws {
        XCTAssertTrue(DataFolderPaths.rewrite(root: root).isEmpty)
    }
}
