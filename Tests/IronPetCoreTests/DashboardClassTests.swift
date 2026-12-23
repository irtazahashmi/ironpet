import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Class dashboards: `export default class extends Dashboard { init(ctx, cx) {...}; render(ctx) {...} }`.
@MainActor
final class DashboardClassTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-class-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI(host: DashboardRuntime.Host = DashboardRuntime.Host()) -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.host = host
        api.stepDeadline = 0.5
        api.minTimerMilliseconds = 50
        return api
    }

    private func wait(_ seconds: TimeInterval = 3, until condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.text, node.value, node.label].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private func actions(_ node: DashboardNode) -> [(label: String, action: String)] {
        let own = node.action.map { [(node.label ?? node.text ?? "", $0)] } ?? []
        return own + (node.children ?? []).flatMap(actions)
    }

    private func tap(_ api: DashboardsAPI, _ id: String, _ view: RemoteDashboardView, _ label: String) async throws {
        let root = try XCTUnwrap(view.root, view.error ?? "no view")
        let handler = try XCTUnwrap(actions(root).first { $0.label == label }?.action, "no button \(label)")
        let result = try await api.click(DashboardClickRequest(id: id, handler: handler))
        XCTAssertNil(result.error)
    }

    // MARK: S1

    func testATimerRedrawsWhileOpenAndStopsWhenClosed() async throws {
        var reads = 0
        let lock = NSLock()
        let host = DashboardRuntime.Host(read: { _ in lock.lock(); reads += 1; lock.unlock(); return [] })
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) {
                this.n = 0;
                cx.timer.every(50, (cx) => { this.n += 1; ironpet.inbox(); cx.notify(); });
              }
              render(ctx) { return Column([Stat({ label: "n", value: String(this.n) })]); }
            }
            """
        let instance = DashboardInstance(script: script, allowed: ["read:inbox"], host: host, stepDeadline: 2, minTimerMilliseconds: 50)
        let changes = Counter()
        instance.onChange { changes.increment() }
        try await instance.start(data: [:])
        await wait { changes.value >= 3 }
        XCTAssertGreaterThanOrEqual(changes.value, 3)
        let value = try await instance.render(data: [:]).root.children?.first?.value.flatMap(Int.init)
        XCTAssertGreaterThanOrEqual(value ?? 0, 3)
        instance.close()
        try? await Task.sleep(for: .milliseconds(150))
        lock.lock(); let atClose = reads; lock.unlock()
        try? await Task.sleep(for: .milliseconds(300))
        lock.lock(); let later = reads; lock.unlock()
        XCTAssertEqual(atClose, later, "the timer kept running after close")
    }

    func testATimerShorterThanTheMinimumRunsAtTheMinimum() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; cx.timer.every(5, (cx) => { this.n += 1; cx.notify(); }); }
              render(ctx) { return Text(String(this.n)); }
            }
            """
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2)
        try await instance.start(data: [:])
        try? await Task.sleep(for: .milliseconds(400))
        let rendered = try await instance.render(data: [:])
        instance.close()
        XCTAssertEqual(rendered.root.text, "0")
    }

    func testAfterRunsOnce() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; cx.timer.after(50, (cx) => { this.n += 1; cx.notify(); }); }
              render(ctx) { return Text(String(this.n)); }
            }
            """
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2, minTimerMilliseconds: 50)
        let changes = Counter()
        instance.onChange { changes.increment() }
        try await instance.start(data: [:])
        await wait { changes.value >= 1 }
        try? await Task.sleep(for: .milliseconds(300))
        let rendered = try await instance.render(data: [:])
        instance.close()
        XCTAssertEqual(rendered.root.text, "1")
    }

    // MARK: S2

    private let listScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.open = null; }
          render(ctx) {
            if (this.open) {
              return Column([Heading("Detail " + this.open), Button({ label: "Back", onClick: (cx) => { this.open = null; cx.notify(); } })]);
            }
            return Column([Heading("List"), List([
              { title: "Alpha", onClick: (cx) => { this.open = "a"; cx.notify(); } },
              { title: "Beta", onClick: (cx) => { this.open = "b"; cx.notify(); } },
            ])]);
          }
        }
        """

    func testClickingARowShowsTheDetailAndBackReturnsWithoutSavingAnything() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "List", script: listScript))
        let before = api.store.data(made.id) as NSDictionary
        var view = try await api.view(made.id)
        XCTAssertTrue(texts(try XCTUnwrap(view.root)).contains("List"))
        try await tap(api, made.id, view, "Beta")
        view = try await api.view(made.id)
        XCTAssertTrue(texts(try XCTUnwrap(view.root)).contains("Detail b"))
        try await tap(api, made.id, view, "Back")
        view = try await api.view(made.id)
        XCTAssertTrue(texts(try XCTUnwrap(view.root)).contains("List"))
        XCTAssertEqual(api.store.data(made.id) as NSDictionary, before)
        api.close(made.id)
    }

    func testATapOnAnOlderViewDoesNotRunAnotherViewsHandler() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "List", script: listScript))
        let first = try await api.view(made.id)
        let handler = try XCTUnwrap(actions(try XCTUnwrap(first.root)).first { $0.label == "Alpha" }?.action)
        // The view must change for the ids to change: a view that draws the same again keeps its ids (#1146).
        let opened = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNil(opened.error)
        let detail = try await api.view(made.id)
        XCTAssertTrue(texts(try XCTUnwrap(detail.root)).contains("Detail a"))
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNotNil(result.error)
        api.close(made.id)
    }

    func testAClickOnADashboardThatIsNotOpenSaysSo() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "List", script: listScript))
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: "g1h0"))
        XCTAssertNotNil(result.error)
    }

    // MARK: S3

    func testASpawnedStepAwaitsAHostCallAndTheListRenders() async throws {
        let host = DashboardRuntime.Host(read: { name in name == "inbox" ? [["id": "1", "title": "Reply to Sam"]] : [] })
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) {
                this.items = null;
                cx.spawn(async (cx) => { this.items = await ironpet.inbox(); cx.notify(); });
              }
              render(ctx) {
                if (!this.items) return Text("Loading");
                return List(this.items.map(i => ({ title: i.title })));
              }
            }
            """
        let instance = DashboardInstance(script: script, allowed: ["read:inbox"], host: host, stepDeadline: 2)
        let changes = Counter()
        instance.onChange { changes.increment() }
        try await instance.start(data: [:])
        await wait { changes.value >= 1 }
        let rendered = try await instance.render(data: [:])
        instance.close()
        XCTAssertEqual(rendered.root.children?.first?.text, "Reply to Sam")
    }

    // MARK: S4

    func testNewDataRendersWithTheInstancesFieldsAndWithoutInitAgain() async throws {
        let api = makeAPI()
        let script = """
            let inits = 0;
            export default class extends Dashboard {
              init(ctx, cx) { inits += 1; this.open = null; }
              render(ctx) {
                return Column([Text("inits " + inits), Text("open " + this.open), Text("total " + (ctx.data.total ?? 0)),
                  Button({ label: "Open", onClick: (cx) => { this.open = "row-7"; cx.notify(); } })]);
              }
            }
            """
        let made = try api.create(CreateDashboardRequest(title: "Board", script: script))
        var view = try await api.view(made.id)
        try await tap(api, made.id, view, "Open")
        try api.post(id: made.id, patch: ["total": 9], agent: .default)
        view = try await api.view(made.id)
        let shown = texts(try XCTUnwrap(view.root))
        XCTAssertTrue(shown.contains("inits 1"), "\(shown)")
        XCTAssertTrue(shown.contains("open row-7"), "\(shown)")
        XCTAssertTrue(shown.contains("total 9"), "\(shown)")
        api.close(made.id)
    }

    // MARK: S5

    func testAnEndlessLoopInATimerStopsAtTheLimitAndShowsAnError() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { cx.timer.after(50, () => { for (;;) {} }); }
              render(ctx) { return Text("ok"); }
            }
            """
        let instance = DashboardInstance(script: script, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 0.3, minTimerMilliseconds: 50)
        try await instance.start(data: [:])
        await wait { instance.failure != nil }
        instance.close()
        XCTAssertEqual(instance.failure, "the script ran too long and was stopped")
    }

    func testAnEndlessLoopInRenderAndInInitStopsAtTheLimit() async throws {
        let rendering = DashboardInstance(script: "export default class extends Dashboard { render(ctx) { for (;;) {} } }", allowed: [],
                                          host: DashboardRuntime.Host(), stepDeadline: 0.3)
        try await rendering.start(data: [:])
        do { _ = try await rendering.render(data: [:]); XCTFail("render should stop") } catch {
            XCTAssertEqual(error.localizedDescription, "the script ran too long and was stopped")
        }
        rendering.close()
        let starting = DashboardInstance(script: "export default class extends Dashboard { init() { for (;;) {} } render(ctx) { return Text('x'); } }", allowed: [],
                                         host: DashboardRuntime.Host(), stepDeadline: 0.3)
        do { try await starting.start(data: [:]); XCTFail("init should stop") } catch {
            XCTAssertEqual(error.localizedDescription, "the script ran too long and was stopped")
        }
        starting.close()
    }

    func testAnEndlessAsyncStepAndAnEndlessHandlerStopAtTheLimit() async throws {
        let spawned = DashboardInstance(script: """
            export default class extends Dashboard {
              init(ctx, cx) { cx.spawn(async () => { for (;;) { await ironpet.inbox(); } }); }
              render(ctx) { return Text("x"); }
            }
            """, allowed: ["read:inbox"], host: DashboardRuntime.Host(), stepDeadline: 0.3)
        try? await spawned.start(data: [:])
        await wait { spawned.failure != nil }
        XCTAssertNotNil(spawned.failure)
        spawned.close()

        let handler = DashboardInstance(script: """
            export default class extends Dashboard {
              render(ctx) { return Button({ label: "Go", onClick: () => { for (;;) {} } }); }
            }
            """, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 0.3)
        try await handler.start(data: [:])
        let rendered = try await handler.render(data: [:])
        do { _ = try await handler.click(handler: try XCTUnwrap(rendered.root.action)); XCTFail("the handler should stop") } catch {
            XCTAssertEqual(error.localizedDescription, "the script ran too long and was stopped")
        }
        handler.close()
    }

    func testAFailedDashboardShowsTheErrorOnceAndTheNextViewStartsItAgain() async throws {
        let api = makeAPI()
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; cx.timer.after(50, () => { throw new Error("boom"); }); }
              render(ctx) { return Text("fine"); }
            }
            """
        let made = try api.create(CreateDashboardRequest(title: "Broken", script: script))
        var view = try await api.view(made.id)
        XCTAssertEqual(view.root?.text, "fine")
        try? await Task.sleep(for: .milliseconds(400))
        view = try await api.view(made.id)
        XCTAssertTrue(view.error?.hasPrefix("Error: boom") == true, "\(view.error ?? "")")
        XCTAssertEqual(api.openInstances, 0)
        view = try await api.view(made.id)
        XCTAssertEqual(view.root?.text, "fine")
        api.close(made.id)
    }

    // MARK: Lifecycle

    func testClosingStopsTheInstanceAndTwoSessionsGetTwoInstances() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "List", script: listScript))
        _ = try await api.view(made.id)
        let phone = try await api.view(made.id, session: DashboardsAPI.remoteSession)
        XCTAssertEqual(api.openInstances, 2)
        try await tap(api, made.id, phone, "Alpha")
        XCTAssertNil(api.store.data(made.id)["open"])
        api.close(made.id)
        XCTAssertEqual(api.openInstances, 1)
        api.closeAll(session: DashboardsAPI.remoteSession)
        XCTAssertEqual(api.openInstances, 0)
    }

    func testEditingTheScriptStartsANewInstance() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "T", script: "export default class extends Dashboard { render(ctx) { return Text('one'); } }"))
        var view = try await api.view(made.id)
        XCTAssertEqual(view.root?.text, "one")
        try api.update(UpdateDashboardRequest(id: made.id, script: "export default class extends Dashboard { render(ctx) { return Text('two'); } }"))
        view = try await api.view(made.id)
        XCTAssertEqual(view.root?.text, "two")
        XCTAssertEqual(api.openInstances, 1)
        api.close(made.id)
    }

    // MARK: S6

    func testAnObjectFormDashboardRendersAsBeforeAndKeepsItsCountWhileClosed() async throws {
        let api = makeAPI(host: DashboardRuntime.Host(read: { _ in [["id": "1"], ["id": "2"]] }))
        let script = """
            export default {
              view(ctx) { return Column([Stat({ label: "Inbox", value: String(ironpet.inbox().length) }), Button({ label: "Go", onClick: () => ironpet.setData({ went: true }) })]); },
              count(ctx) { return ironpet.inbox().length; },
            };
            """
        let made = try api.create(CreateDashboardRequest(title: "Inbox", count: true, capabilities: DashboardCapabilities(read: ["inbox"]), script: script))
        try api.approve(made.id)
        let view = try await api.view(made.id)
        XCTAssertEqual(view.root?.children?.first?.value, "2")
        XCTAssertEqual(actions(try XCTUnwrap(view.root)).first?.action, "h0")
        XCTAssertEqual(api.openInstances, 0, "an object dashboard keeps no instance")
        await api.refreshCounts()
        XCTAssertEqual(api.list().first { $0.id == made.id }?.count, 2)
        try await tap(api, made.id, view, "Go")
        XCTAssertEqual(api.store.data(made.id)["went"] as? Bool, true)
    }

    func testAClassDashboardIsNotRunOnceForTheCount() async throws {
        let rendered = try? await DashboardRuntime.render(script: listScript, data: [:], allowed: [], host: DashboardRuntime.Host())
        XCTAssertNil(rendered)
        XCTAssertNil(DashboardRuntime.check(listScript))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}
