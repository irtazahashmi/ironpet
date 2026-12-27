import XCTest
import IronPetKit
@testable import IronPetCore

/// #1146: an open dashboard draws again only when its own view changed.
@MainActor
final class DashboardStableViewTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-stable-view-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> (api: DashboardsAPI, bus: APIEventBus) {
        let bus = APIEventBus()
        let store = DashboardStore(paths: DashboardPaths(root: root), watch: false)
        store.events = bus
        let api = DashboardsAPI(store: store)
        api.host = DashboardRuntime.Host()
        api.stepDeadline = 1
        return (api, bus)
    }

    private func actions(_ node: DashboardNode) -> [(label: String, action: String)] {
        let own = node.action.map { [(node.label ?? node.text ?? "", $0)] } ?? []
        return own + (node.children ?? []).flatMap(actions)
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.text, node.value, node.label].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(250)) }

    private let counter = """
        export default class extends Dashboard {
          init(ctx, cx) { this.n = 0; }
          render(ctx) {
            return Column([
              Text("n=" + this.n),
              Button({ label: "Plus", onClick: (cx) => { this.n += 1; cx.notify(); } }),
              Button({ label: "Nothing", onClick: (cx) => { cx.notify(); } }),
            ]);
          }
        }
        """

    // MARK: S2, the same view

    func testARenderThatChangedNothingReturnsTheSameIds() async throws {
        let instance = DashboardInstance(script: counter, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2, minTimerMilliseconds: 50)
        try await instance.start(data: [:])
        let first = try await instance.render(data: [:])
        let second = try await instance.render(data: [:])
        XCTAssertEqual(first, second)
        XCTAssertEqual(actions(first.root).map(\.action), actions(second.root).map(\.action))
        instance.close()
    }

    func testANotifyThatChangedNothingPublishesNothingAndLogsNothing() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        SyncFiles.shared = SyncFiles(database: database)
        let (api, bus) = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: counter))
        let first = try await api.view(made.id)
        SyncFiles.shared?.waitForDashboardViews()
        await BackgroundIO.waitForAll()
        let rows = try database.read { try SyncLog.changes($0) }.count

        var events = 0, signals = 0, changes = 0
        let subscription = bus.subscribe { if $0.kind == .dashboardsChanged { events += 1 } }
        let token = api.viewChanges(made.id).observe { signals += 1 }
        let other = api.changes.observe { changes += 1 }
        defer { subscription.cancel(); withExtendedLifetime((token, other)) {} }

        let nothing = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Nothing" }?.action)
        for _ in 0..<3 {
            let result = try await api.click(DashboardClickRequest(id: made.id, handler: nothing))
            XCTAssertNil(result.error)
            await settle()
        }
        XCTAssertEqual(events, 0, "a notify that changed nothing publishes no event")
        XCTAssertEqual(signals, 0)
        XCTAssertEqual(changes, 0)
        let again = try await api.view(made.id)
        SyncFiles.shared?.waitForDashboardViews()
        await BackgroundIO.waitForAll()
        XCTAssertEqual(again.root, first.root, "the tree is the one the client has")
        XCTAssertEqual(try database.read { try SyncLog.changes($0) }.count, rows, "the change log got no new row")

        let plus = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Plus" }?.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: plus))
        await settle()
        XCTAssertEqual(events, 1)
        XCTAssertEqual(signals, 1)
        let changed = try await api.view(made.id)
        SyncFiles.shared?.waitForDashboardViews()
        XCTAssertTrue(texts(try XCTUnwrap(changed.root)).contains("n=1"))
        let logged = try database.read { try SyncLog.changes($0) }.filter { $0.field == "view" }.compactMap(\.value)
        XCTAssertTrue(logged.contains { $0.contains("n=1") }, "a changed view is logged")
        api.close(made.id)
    }

    func testTheViewAfterANotifyDrawsOnceMore() async throws {
        let (api, _) = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: counter))
        let first = try await api.view(made.id)
        let plus = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Plus" }?.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: plus))
        await settle()
        let second = try await api.view(made.id)
        let third = try await api.view(made.id)
        XCTAssertEqual(second.root, third.root)
        XCTAssertNotEqual(first.root, second.root)
        api.close(made.id)
    }

    func testAChangeToCanGoBackIsAChange() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.deep = false; }
              canGoBack() { return this.deep; }
              back(cx) { this.deep = false; cx.notify(); }
              render(ctx) { return Column([Text("same"), Button({ label: "Deeper", onClick: (cx) => { this.deep = true; cx.notify(); } })]); }
            }
            """
        let (api, _) = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Back", script: script))
        let first = try await api.view(made.id)
        XCTAssertNil(first.canGoBack)
        var signals = 0
        let token = api.viewChanges(made.id).observe { signals += 1 }
        defer { withExtendedLifetime(token) {} }
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Deeper" }?.action)))
        await settle()
        XCTAssertEqual(signals, 1, "the tree is the same but the page can go back now")
        let second = try await api.view(made.id)
        XCTAssertEqual(second.canGoBack, true)
        api.close(made.id)
    }

    // MARK: S3, ids and the input window

    func testATapOnTheFirstViewWorksAfterAViewThatChangedNothing() async throws {
        let (api, _) = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: counter))
        let first = try await api.view(made.id)
        _ = try await api.view(made.id)
        let plus = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Plus" }?.action)
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: plus))
        XCTAssertNil(result.error)
        api.close(made.id)
    }

    func testAChangedViewAdvancesTheIdsAndTheOldOnesAreRefused() async throws {
        let (api, _) = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: counter))
        let first = try await api.view(made.id)
        let plus = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Plus" }?.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: plus))
        let second = try await api.view(made.id)
        XCTAssertNotEqual(actions(try XCTUnwrap(second.root)).map(\.action), actions(try XCTUnwrap(first.root)).map(\.action))
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: plus))
        XCTAssertTrue(result.error?.contains("this button no longer exists") == true, "\(String(describing: result.error))")
        api.close(made.id)
    }

    func testInputIdsOfTheLastEightRendersStillWorkAcrossUnchangedRenders() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.text = ""; this.n = 0; }
              render(ctx) {
                return Column([Text("text=" + this.text + " n=" + this.n), TextField({ value: this.text, onChange: (v, cx) => { this.text = v; cx.notify(); } }),
                               Button({ label: "Bump", onClick: (cx) => { this.n += 1; cx.notify(); } })]);
              }
            }
            """
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2, minTimerMilliseconds: 50)
        try await instance.start(data: [:])
        func field(_ r: DashboardRuntime.Rendered) -> String? { r.root.children?.first { $0.type == "textfield" }?.action }
        func bump(_ r: DashboardRuntime.Rendered) -> String? { r.root.children?.first { $0.type == "button" }?.action }
        func text(_ r: DashboardRuntime.Rendered) -> String? { r.root.children?.first?.text }
        let first = try await instance.render(data: [:])
        let oldField = try XCTUnwrap(field(first))
        // Many renders that change nothing keep the ids and lose no input id.
        for _ in 0..<12 { _ = try await instance.render(data: [:]) }
        let same = try await instance.render(data: [:])
        XCTAssertEqual(field(same), oldField)
        _ = try await instance.click(handler: oldField, value: "ab")
        let typed = try await instance.render(data: [:])
        XCTAssertEqual(text(typed), "text=ab n=0")
        // Seven changed renders later the first id is still inside the window of eight.
        var current = try XCTUnwrap(field(typed))
        let firstOfRun = current
        for _ in 0..<7 {
            let view = try await instance.render(data: [:])
            _ = try await instance.click(handler: try XCTUnwrap(bump(view)))
            let after = try await instance.render(data: [:])
            current = try XCTUnwrap(field(after))
        }
        _ = try await instance.click(handler: firstOfRun, value: "still works")
        let last = try await instance.render(data: [:])
        XCTAssertEqual(text(last), "text=still works n=7")
        instance.close()
    }

    func testTextThatLooksLikeAnIdIsNotRewritten() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; }
              render(ctx) {
                return Column([Text("g2h1"), Text("g1h0"), Text("n=" + this.n), Button({ label: "g2h0", onClick: (cx) => { this.n += 1; cx.notify(); } })]);
              }
            }
            """
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2, minTimerMilliseconds: 50)
        try await instance.start(data: [:])
        let first = try await instance.render(data: [:])
        let again = try await instance.render(data: [:])
        XCTAssertEqual(first, again)
        XCTAssertEqual(again.root.children?.map { $0.text ?? $0.label }, ["g2h1", "g1h0", "n=0", "g2h0"], "user text stays as it was")
        let handler = try XCTUnwrap(first.root.children?.last?.action)
        _ = try await instance.click(handler: handler)
        let changed = try await instance.render(data: [:])
        XCTAssertEqual(changed.root.children?.map { $0.text ?? $0.label }, ["g2h1", "g1h0", "n=1", "g2h0"])
        XCTAssertNotEqual(changed.root.children?.last?.action, handler)
        instance.close()
    }

    // MARK: S1, the per-dashboard signal

    func testAChangeToOneDashboardFiresItsSignalAndNotAnothers() throws {
        let (api, _) = makeAPI()
        let script = "export default { view(ctx) { return Column([Text('hi')]); } };"
        try api.create(CreateDashboardRequest(id: "a", title: "A", script: script))
        try api.create(CreateDashboardRequest(id: "b", title: "B", script: script))
        var a = 0, b = 0
        let tokenA = api.viewChanges("a").observe { a += 1 }
        let tokenB = api.viewChanges("b").observe { b += 1 }
        defer { withExtendedLifetime((tokenA, tokenB)) {} }

        try api.post(id: "b", patch: ["n": 1])
        XCTAssertEqual(a, 0, "a post to B does not touch A's page")
        XCTAssertGreaterThan(b, 0)

        b = 0
        try api.store.setData("b", ["n": 2])
        XCTAssertEqual(a, 0)
        XCTAssertGreaterThan(b, 0)

        // A storage.json edited by hand.
        b = 0
        api.store.flush()
        let storageB = api.store.paths.storage("b")
        try Data(#"{"n":3}"#.utf8).write(to: storageB)
        // Windows NTFS mtime ticks every ~15.6 ms, so a same-size write right after setData can keep the same timestamp.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: storageB.path)
        api.store.reload()
        XCTAssertEqual(a, 0)
        XCTAssertGreaterThan(b, 0)

        b = 0
        api.sourceChanged("inbox")
        XCTAssertEqual(b, 0, "B does not read the inbox")
    }

    func testADeleteFiresEveryDashboardsSignal() throws {
        let (api, _) = makeAPI()
        let script = "export default { view(ctx) { return Column([Text('hi')]); } };"
        try api.create(CreateDashboardRequest(id: "a", title: "A", script: script))
        try api.create(CreateDashboardRequest(id: "b", title: "B", script: script))
        var a = 0, b = 0
        let tokenA = api.viewChanges("a").observe { a += 1 }
        let tokenB = api.viewChanges("b").observe { b += 1 }
        defer { withExtendedLifetime((tokenA, tokenB)) {} }
        try api.delete("b")
        XCTAssertGreaterThan(a, 0, "the list changed")
        XCTAssertGreaterThan(b, 0)
    }

    func testAnApprovalAndASourceItReadsFireOnlyItsSignal() throws {
        let (api, _) = makeAPI()
        let script = "export default { view(ctx) { return Column([Text('hi')]); } };"
        try api.create(CreateDashboardRequest(id: "a", title: "A", capabilities: DashboardCapabilities(prompt: true), script: script))
        try api.create(CreateDashboardRequest(id: "b", title: "B", script: script))
        var a = 0, b = 0
        let tokenA = api.viewChanges("a").observe { a += 1 }
        let tokenB = api.viewChanges("b").observe { b += 1 }
        defer { withExtendedLifetime((tokenA, tokenB)) {} }
        try api.approve("a")
        XCTAssertGreaterThan(a, 0)
        XCTAssertEqual(b, 0)
    }
}
