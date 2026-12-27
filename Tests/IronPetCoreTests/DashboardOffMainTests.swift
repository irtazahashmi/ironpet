import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// #1245: a dashboard reload, a synced change and a storage save log and prune in the sync log off the main thread.
@MainActor
final class DashboardOffMainTests: XCTestCase {
    private var root: URL!
    private var database: Database!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboards-off-main-\(UUID().uuidString)")
        database = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: database)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: root)
    }

    private let script = "export default class extends Dashboard { render(ctx) { return Text('x'); } }"

    private func makeStore(_ name: String = "a", count: Int = 0) async throws -> DashboardStore {
        let store = DashboardStore(paths: DashboardPaths(root: root.appendingPathComponent(name)), watch: false)
        for i in 0..<count { try store.create(id: String(format: "d-%02d", i), manifest: DashboardManifest(title: "Dashboard \(i)"), script: script) }
        await store.waitForLog()
        return store
    }

    private func loggedIDs(after: Int64) throws -> Set<String> {
        Set(try database.read { try SyncLog.changes($0, after: after) }.filter { $0.recordType == SyncLog.dashboard }.map(\.recordID))
    }

    private func sequence() throws -> Int64 {
        try database.read { try $0.rows("SELECT sequence FROM sync_clock WHERE id = 1").first?.first as? Int64 ?? 0 }
    }

    // MARK: S1

    func testThePollLogsOnlyTheDashboardThatChangedAndNeverOnTheMainThread() async throws {
        let store = try await makeStore(count: 30)
        let before = try sequence()
        let file = store.paths.script("d-07")
        try Data((script + "\n// edited").utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)

        let calls = await MainThreadIOProbe.record {
            await store.reloadInBackground()
            await store.waitForLog()
        }
        XCTAssertTrue(calls.isEmpty, "\(calls)")
        XCTAssertEqual(store.dashboard("d-07")?.script, script + "\n// edited")
        XCTAssertEqual(try loggedIDs(after: before), ["d-07"])
    }

    // MARK: S2

    func testAForcedReloadOfThirtyDashboardsLogsInOneTransactionOffTheMainThread() async throws {
        let store = try await makeStore(count: 30)
        let commits = CommitCount()
        database.observeCommits { commits.increment() }
        let calls = await MainThreadIOProbe.record {
            store.reload(force: true)
            await store.waitForLog()
        }
        XCTAssertTrue(calls.isEmpty, "\(calls)")
        XCTAssertEqual(commits.value, 1, "one transaction for the batch")
    }

    // MARK: S3

    func testASyncedChangeIsWrittenAndPrunedOffTheMainThread() async throws {
        let other = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: other)
        let theirs = try await makeStore("theirs", count: 3)
        try theirs.merge("d-01", ["n": 4])
        await theirs.waitForLog()
        let batch = try other.read { try SyncLog.changes($0) }.filter { $0.field != "host" }

        SyncFiles.shared = SyncFiles(database: database)
        let ours = DashboardStore(paths: DashboardPaths(root: root.appendingPathComponent("ours")), watch: false)
        try database.write { try SyncLog.apply($0, batch) }
        let calls = await MainThreadIOProbe.record {
            await ours.applySynced()
            await ours.waitForLog()
        }
        XCTAssertTrue(calls.isEmpty, "\(calls)")
        XCTAssertEqual(ours.dashboards.map(\.id), ["d-00", "d-01", "d-02"])
        XCTAssertEqual(ours.data("d-01")["n"] as? Int, 4)
        XCTAssertEqual(ours.dashboard("d-02")?.manifest.title, "Dashboard 2")
        XCTAssertTrue(try database.read { try $0.rows("SELECT 1 FROM sync_files_pending") }.isEmpty, "the marks are cleared")
    }

    // MARK: Races

    func testALocalChangeMadeWhileASyncedOneIsReadIsNotWrittenOver() async throws {
        let other = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: other)
        let theirs = try await makeStore("theirs", count: 1)
        let first = try other.read { try SyncLog.changes($0) }.filter { $0.field != "host" }

        SyncFiles.shared = SyncFiles(database: database)
        let ours = DashboardStore(paths: DashboardPaths(root: root.appendingPathComponent("ours")), watch: false)
        try database.write { try SyncLog.apply($0, first) }
        await ours.applySynced()
        XCTAssertEqual(ours.dashboard("d-00")?.manifest.title, "Dashboard 0")

        SyncFiles.shared = SyncFiles(database: other)
        try theirs.update("d-00", manifest: DashboardManifest(title: "Theirs"))
        await theirs.waitForWrites()
        let second = Array(try other.read { try SyncLog.changes($0) }.filter { $0.field != "host" })

        SyncFiles.shared = SyncFiles(database: database)
        try database.write { try SyncLog.apply($0, second) }
        // The local edit comes after the other node's, in the log's order, and lands after the merged fields were read.
        ours.beforeSyncedWrite = {
            Thread.sleep(forTimeInterval: 0.02)
            try? ours.update("d-00", manifest: DashboardManifest(title: "Local"))
        }
        await ours.applySynced()
        await ours.waitForWrites()
        let onDisk = try JSONDecoder().decode(DashboardManifest.self, from: Data(contentsOf: ours.paths.manifest("d-00")))
        XCTAssertEqual(onDisk.title, "Local", "the file keeps the local edit")
        XCTAssertEqual(ours.dashboard("d-00")?.manifest.title, "Local")
        let merged = try XCTUnwrap(SyncFiles.shared?.merged(SyncLog.dashboard, "d-00"))
        XCTAssertEqual(merged.value("title") as? String, "Local")
    }

    func testAPushThatLandsWhileTheFilesAreWrittenKeepsItsPendingMark() async throws {
        let other = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: other)
        let theirs = try await makeStore("theirs", count: 1)
        let first = try other.read { try SyncLog.changes($0) }.filter { $0.field != "host" }
        SyncFiles.shared = SyncFiles(database: database)
        let log = try XCTUnwrap(SyncFiles.shared)
        try database.write { try SyncLog.apply($0, first) }
        let seen = log.foreignVersions(SyncLog.dashboard, ["d-00"])
        XCTAssertFalse(seen["d-00", default: [:]].isEmpty)

        // The next push arrives after the fields were read and before the mark is dropped.
        SyncFiles.shared = SyncFiles(database: other)
        try theirs.update("d-00", manifest: DashboardManifest(title: "Newer"))
        await theirs.waitForWrites()
        let second = try other.read { try SyncLog.changes($0) }.filter { $0.field != "host" }
        SyncFiles.shared = log
        try database.write { try SyncLog.apply($0, second) }

        log.enqueueApplied(SyncLog.dashboard, seen: seen)
        database.waitForPendingWrites()
        XCTAssertEqual(log.pendingIDs(SyncLog.dashboard), ["d-00"], "the second push still has to reach the file")
        log.enqueueApplied(SyncLog.dashboard, seen: log.foreignVersions(SyncLog.dashboard, ["d-00"]))
        database.waitForPendingWrites()
        XCTAssertEqual(log.pendingIDs(SyncLog.dashboard), [], "a record with no newer change loses its mark")
    }

    // MARK: S4 and S5

    func testThreeQuickSavesLeaveTheLastInTheFileAndTheLog() async throws {
        let store = try await makeStore(count: 1)
        for n in 1...3 { try store.setData("d-00", ["n": n]) }
        await BackgroundIO.waitForAll()
        let onDisk = try JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.storage("d-00"))) as? [String: Any]
        XCTAssertEqual(onDisk?["n"] as? Int, 3)
        let merged = try XCTUnwrap(SyncFiles.shared?.merged(SyncLog.dashboard, "d-00"))
        XCTAssertEqual((merged.value("storage") as? [String: Any])?["n"] as? Int, 3)
    }

    func testASaveIsThereWhenTheStoreOpensAgainAfterQuit() async throws {
        let store = try await makeStore(count: 1)
        try store.setData("d-00", ["saved": true])
        try store.approve("d-00")
        await BackgroundIO.waitForAll()
        let again = DashboardStore(paths: store.paths, watch: false)
        XCTAssertEqual(again.data("d-00")["saved"] as? Bool, true)
        let merged = try XCTUnwrap(SyncFiles.shared?.merged(SyncLog.dashboard, "d-00"))
        XCTAssertEqual((merged.value("storage") as? [String: Any])?["saved"] as? Bool, true)
    }
}

private final class CommitCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
