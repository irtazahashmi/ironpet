import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// #1156: a dashboard's saved data is read and parsed once per change, and an instance's context gets it once per change.
@MainActor
final class DashboardDataCacheTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-data-cache-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: root)
    }

    private let script = """
        export default class extends Dashboard {
          render(ctx) { return Text("n=" + (ctx.data.n ?? 0)); }
        }
        """

    private func makeStore(_ name: String = "a") throws -> DashboardStore {
        let store = DashboardStore(paths: DashboardPaths(root: root.appendingPathComponent(name)), watch: false)
        try store.create(id: "work", manifest: DashboardManifest(title: "Work"), script: script)
        return store
    }

    // MARK: S1

    func testAnUnchangedFileIsReadOnce() throws {
        let store = try makeStore()
        try store.setData("work", ["n": 1])
        _ = store.data("work")
        let reads = store.storageReads
        let first = store.snapshot("work")
        let second = store.snapshot("work")
        XCTAssertEqual(store.storageReads, reads, "the read after the write was the last one")
        XCTAssertEqual(first.version, second.version)
        XCTAssertEqual(second.data["n"] as? Int, 1)
    }

    func testTwoRendersWithoutAChangePushTheDataOnce() async throws {
        let store = try makeStore()
        try store.setData("work", ["n": 1])
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host())
        defer { instance.close() }
        let saved = store.snapshot("work")
        try await instance.start(data: saved.data, version: saved.version)
        let before = store.storageReads
        let one = try await instance.render(data: store.snapshot("work").data, version: store.snapshot("work").version)
        let two = try await instance.render(data: store.snapshot("work").data, version: store.snapshot("work").version)
        XCTAssertEqual(one.root.text, "n=1")
        XCTAssertEqual(two.root.text, "n=1")
        XCTAssertEqual(instance.dataPushes, 0, "start put the data there and nothing changed since")
        XCTAssertEqual(store.storageReads, before)
    }

    func testARenderWithoutAVersionAlwaysPushesAndLeavesNoStaleVersion() async throws {
        let store = try makeStore()
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host())
        defer { instance.close() }
        let saved = store.snapshot("work")
        try await instance.start(data: saved.data, version: saved.version)
        let overlay = try await instance.render(data: ["n": 9])
        XCTAssertEqual(overlay.root.text, "n=9")
        let after = try await instance.render(data: saved.data, version: saved.version)
        XCTAssertEqual(after.root.text, "n=0", "the overlay did not stand in for the saved data")
        XCTAssertEqual(instance.dataPushes, 2)
    }

    // MARK: S2, one test per route

    private func renderedN(_ store: DashboardStore, _ instance: DashboardInstance) async throws -> String? {
        let saved = store.snapshot("work")
        return try await instance.render(data: saved.data, version: saved.version).root.text
    }

    private func started(_ store: DashboardStore) async throws -> DashboardInstance {
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host())
        let saved = store.snapshot("work")
        try await instance.start(data: saved.data, version: saved.version)
        return instance
    }

    func testSetDataShowsOnTheNextRender() async throws {
        let store = try makeStore()
        let instance = try await started(store)
        defer { instance.close() }
        let first = try await renderedN(store, instance)
        XCTAssertEqual(first, "n=0")
        try store.setData("work", ["n": 2])
        let second = try await renderedN(store, instance)
        XCTAssertEqual(second, "n=2")
    }

    func testMergeShowsOnTheNextRender() async throws {
        let store = try makeStore()
        let instance = try await started(store)
        defer { instance.close() }
        _ = try await renderedN(store, instance)
        try store.merge("work", ["n": 3])
        let shown = try await renderedN(store, instance)
        XCTAssertEqual(shown, "n=3")
    }

    func testAHandEditShowsWithoutWaitingForTheWatcher() async throws {
        let store = try makeStore()
        try store.setData("work", ["n": 1])
        let instance = try await started(store)
        defer { instance.close() }
        _ = try await renderedN(store, instance)
        await store.waitForWrites()
        // A different size, as a hand edit usually is, and the watcher has not run.
        try Data(#"{"n": 42}"#.utf8).write(to: store.paths.storage("work"), options: .atomic)
        let shown = try await renderedN(store, instance)
        XCTAssertEqual(shown, "n=42")
        store.reload()
        let again = try await renderedN(store, instance)
        XCTAssertEqual(again, "n=42")
    }

    func testAHandEditOfTheSameSizeShowsAfterTheReload() throws {
        let store = try makeStore()
        try store.setData("work", ["n": 1])
        XCTAssertEqual(store.data("work")["n"] as? Int, 1)
        store.flush()
        let storage = store.paths.storage("work")
        try Data(#"{"n":2}"#.utf8).write(to: storage, options: .atomic)
        // Windows NTFS mtime ticks every ~15.6 ms, so a same-size write right after setData can keep the same timestamp.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: storage.path)
        store.reload()
        XCTAssertEqual(store.data("work")["n"] as? Int, 2)
    }

    func testASyncedChangeShowsOnTheNextRender() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let other = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: other)
        let theirs = try makeStore("theirs")
        try theirs.setData("work", ["n": 5])
        theirs.flush()
        let batch = try other.read { try SyncLog.changes($0) }

        SyncFiles.shared = SyncFiles(database: mac)
        let ours = DashboardStore(paths: DashboardPaths(root: root.appendingPathComponent("ours")), watch: false)
        try mac.write { try SyncLog.apply($0, batch.filter { $0.field != "host" }) }
        await ours.applySynced()
        XCTAssertEqual(ours.data("work")["n"] as? Int, 5)

        SyncFiles.shared = SyncFiles(database: other)
        try theirs.setData("work", ["n": 6])
        theirs.flush()
        let next = try other.read { try SyncLog.changes($0) }
        SyncFiles.shared = SyncFiles(database: mac)
        try mac.write { try SyncLog.apply($0, next.filter { $0.field != "host" }) }
        await ours.applySynced()
        XCTAssertEqual(ours.data("work")["n"] as? Int, 6)
    }

    // MARK: S3

    func testDecodeRenderedKeepsItsFailureMessages() {
        let big = #"{"tree":{"type":"text","text":"\#(String(repeating: "x", count: DashboardRuntime.maxTreeBytes))"}}"#
        XCTAssertThrowsError(try DashboardRuntime.decodeRendered(big, logs: [], allowed: [])) {
            XCTAssertEqual(($0 as? DashboardRuntime.Failure)?.message, "the view is larger than \(DashboardRuntime.maxTreeBytes / 1024) KiB")
        }
        for text in ["{}", "[]", "not json", #"{"tree":"text"}"#, #"{"tree":null}"#, #"{"tree":{"nothing":1}}"#] {
            XCTAssertThrowsError(try DashboardRuntime.decodeRendered(text, logs: [], allowed: []), text) {
                XCTAssertEqual(($0 as? DashboardRuntime.Failure)?.message, "the view returned something that is not a component", text)
            }
        }
    }

    func testDecodeRenderedReadsCountAndCanGoBack() throws {
        let rendered = try DashboardRuntime.decodeRendered(#"{"tree":{"type":"text","text":"a"},"count":3,"canGoBack":true}"#, logs: [], allowed: [])
        XCTAssertEqual(rendered.root.text, "a")
        XCTAssertEqual(rendered.count, 3)
        XCTAssertTrue(rendered.canGoBack)
        let plain = try DashboardRuntime.decodeRendered(#"{"tree":{"type":"text","text":"a"},"count":null}"#, logs: [], allowed: [])
        XCTAssertNil(plain.count)
        XCTAssertFalse(plain.canGoBack)
    }
}
