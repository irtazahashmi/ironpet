import XCTest
import IronPetKit
@testable import IronPetCore

/// #706: the last view a Mac rendered for a dashboard is a field of the dashboard's record in the change log, and the standalone phone
/// applies it into `standalone_dashboards`, so the phone shows it read-only with the Mac off. A view over the 512 KB tree limit is
/// never logged.
@MainActor
final class SyncDashboardViewTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-dashboard-view-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func macDatabase() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func changes(_ database: Database) throws -> [Change] {
        BackgroundIO.waitForAll()
        return try database.read { try SyncLog.changes($0) }
    }

    private func phone() -> PhoneCacheDatabase { PhoneCacheDatabase(directory: dir.appendingPathComponent("phone", isDirectory: true)) }

    /// A Mac with one dashboard logged, as the dashboard store logs it.
    private func macWithDashboard() throws -> (database: Database, log: SyncFiles) {
        let database = try macDatabase()
        let log = SyncFiles(database: database)
        SyncFiles.shared = log
        let store = DashboardStore(paths: DashboardPaths(root: dir.appendingPathComponent("mac/dashboards")), watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", icon: "chart.bar", color: "green"), script: "function render() { return 'one' }")
        store.flush()
        return (database, log)
    }

    private func view(_ changes: [Change]) -> [Change] { changes.filter { $0.recordType == SyncLog.dashboard && $0.field == "view" } }

    private func tree(_ text: String) -> DashboardNode {
        DashboardNode(type: "column", children: [DashboardNode(type: "text", text: text), DashboardNode(type: "button", label: "Go", action: "go")])
    }

    // MARK: S2, the Mac's log write and the phone's apply

    func testARenderedViewIsAFieldOfTheDashboardRecordAndTheSamePhoneTableHoldsIt() async throws {
        let (mac, log) = try macWithDashboard()
        XCTAssertTrue(view(try changes(mac)).isEmpty, "no view is logged before a render")

        let at = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(log.dashboardView("work", root: tree("Build is green"), at: at))
        let logged = view(try changes(mac))
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(try changes(mac).contains { $0.recordID == "work" && $0.field == "viewed_at" })

        let phone = phone()
        try phone.apply(try changes(mac))
        let local = CachedDashboards(database: phone)
        XCTAssertEqual(try local.list().map(\.title), ["Work"])
        XCTAssertEqual(try local.list().first?.icon, "chart.bar")
        let shown = try XCTUnwrap(try local.view("work"))
        XCTAssertEqual(shown.root, tree("Build is green"))
        XCTAssertEqual(shown.updated, at)
        XCTAssertNil(shown.error)
    }

    func testTheSameViewAgainAddsNothingToTheLogAndANewOneReplacesIt() async throws {
        let (mac, log) = try macWithDashboard()
        log.dashboardView("work", root: tree("one"))
        let first = try changes(mac).count
        log.dashboardView("work", root: tree("one"), at: Date().addingTimeInterval(60))
        XCTAssertEqual(try changes(mac).count, first, "a render that drew the same view logs nothing")

        log.dashboardView("work", root: tree("two"))
        let phone = phone()
        try phone.apply(try changes(mac))
        XCTAssertEqual(try CachedDashboards(database: phone).view("work")?.root, tree("two"))
    }

    /// #1156: the main actor only enqueues. The writes run on one background queue, in the order they were enqueued.
    func testQueuedViewsAreWrittenOffTheMainThreadAndInOrder() async throws {
        let (mac, log) = try macWithDashboard()
        final class Seen: @unchecked Sendable { var onMain: [Bool] = []; let lock = NSLock() }
        let seen = Seen()
        for text in ["one", "two", "three"] {
            log.enqueueDashboardView("work", root: tree(text)) { _ in
                seen.lock.lock(); seen.onMain.append(Thread.isMainThread); seen.lock.unlock()
            }
        }
        log.waitForDashboardViews()
        XCTAssertEqual(seen.onMain, [false, false, false])
        let phone = phone()
        try phone.apply(try changes(mac))
        XCTAssertEqual(try CachedDashboards(database: phone).view("work")?.root, tree("three"), "the log ends with the last view enqueued")
    }

    func testADashboardTheLogDoesNotHoldGetsNoView() async throws {
        let database = try macDatabase()
        let log = SyncFiles(database: database)
        XCTAssertTrue(log.dashboardView("ghost", root: tree("x")))
        XCTAssertTrue(view(try changes(database)).isEmpty)
    }

    func testADeletedDashboardLeavesThePhone() async throws {
        let (mac, log) = try macWithDashboard()
        log.dashboardView("work", root: tree("one"))
        let phone = phone()
        try phone.apply(try changes(mac))
        XCTAssertEqual(try CachedDashboards(database: phone).list().count, 1)
        try mac.write { try SyncLog.logDelete($0, SyncLog.dashboard, "work", agent: nil) }
        try phone.apply(try changes(mac))
        XCTAssertTrue(try CachedDashboards(database: phone).list().isEmpty)
        XCTAssertNil(try CachedDashboards(database: phone).view("work"))
    }

    // MARK: S4, the size limit

    func testAViewOverTheTreeLimitIsNotLoggedAndTheDashboardStillListsWithNoSavedView() async throws {
        let (mac, log) = try macWithDashboard()
        let big = DashboardNode(type: "text", text: String(repeating: "x", count: DashboardRuntime.maxTreeBytes + 1))
        XCTAssertTrue(log.dashboardView("work", root: big))
        XCTAssertTrue(view(try changes(mac)).isEmpty, "a view over the limit is not in the record")
        XCTAssertTrue(try changes(mac).allSatisfy { $0.value.utf8.count <= DashboardRuntime.maxTreeBytes }, "nothing over 512 KB enters the log")

        let phone = phone()
        try phone.apply(try changes(mac))
        let local = CachedDashboards(database: phone)
        XCTAssertEqual(try local.list().map(\.id), ["work"], "the dashboard still lists")
        let shown = try XCTUnwrap(try local.view("work"))
        XCTAssertNil(shown.root)
        XCTAssertEqual(shown.error, CachedDashboards.noView)
    }

    func testAViewThatGrowsOverTheLimitClearsTheOneLoggedBefore() async throws {
        let (mac, log) = try macWithDashboard()
        log.dashboardView("work", root: tree("small"))
        log.dashboardView("work", root: DashboardNode(type: "text", text: String(repeating: "x", count: DashboardRuntime.maxTreeBytes + 1)))
        let phone = phone()
        try phone.apply(try changes(mac))
        XCTAssertEqual(try CachedDashboards(database: phone).view("work")?.error, CachedDashboards.noView, "an older view is not shown as the current one")
    }
}
