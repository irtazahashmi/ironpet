import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `canGoBack()` and `back(cx)` on a class dashboard.
@MainActor
final class DashboardBackTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-back-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.host = DashboardRuntime.Host()
        api.stepDeadline = 0.5
        api.minTimerMilliseconds = 50
        return api
    }

    private func nodes(_ node: DashboardNode) -> [DashboardNode] { [node] + (node.children ?? []).flatMap(nodes) }

    private func texts(_ view: RemoteDashboardView) -> [String] {
        view.root.map { nodes($0).compactMap { $0.text ?? $0.label } } ?? []
    }

    private func action(_ view: RemoteDashboardView, _ label: String) throws -> String {
        let root = try XCTUnwrap(view.root, view.error ?? "no view")
        return try XCTUnwrap(nodes(root).first { ($0.label ?? $0.text) == label && $0.action != nil }?.action, "no \(label)")
    }

    private let detailScript = """
        export default class extends Dashboard {
          init() { this.open = null; }
          canGoBack() { return this.open != null; }
          back(cx) { this.open = null; cx.notify(); }
          render() {
            if (this.open != null) return Column([Text("Detail " + this.open)]);
            return Column([List([{ title: "Alpha", onClick: (cx) => { this.open = "a"; cx.notify(); } }])]);
          }
        }
        """

    // MARK: S1

    func testBackRunsTheScriptsBackWhileItCanGoBackAndWritesNothing() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Back", script: detailScript))
        let list = try await api.view(made.id)
        XCTAssertNotEqual(list.canGoBack, true)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try action(list, "Alpha")))
        let detail = try await api.view(made.id)
        XCTAssertEqual(detail.canGoBack, true)
        XCTAssertTrue(texts(detail).contains("Detail a"))
        let result = try await api.back(made.id)
        XCTAssertNil(result.error)
        let after = try await api.view(made.id)
        XCTAssertNotEqual(after.canGoBack, true)
        XCTAssertNotNil(try? action(after, "Alpha"))
        XCTAssertTrue(api.store.data(made.id).isEmpty)
        api.close(made.id)
    }

    func testBackNotifiesTheOwnerSoClientsDrawAgain() async throws {
        let instance = DashboardInstance(script: detailScript, allowed: [], host: DashboardRuntime.Host(), stepDeadline: 2)
        let changed = expectation(description: "back notified")
        changed.assertForOverFulfill = false
        instance.onChange { changed.fulfill() }
        try await instance.start(data: [:])
        try await instance.back()
        await fulfillment(of: [changed], timeout: 2)
        instance.close()
    }

    // MARK: S2

    func testWithoutCanGoBackOrInAnObjectDashboardBackIsANoOp() async throws {
        let api = makeAPI()
        let scripts = [
            "export default class extends Dashboard { render() { return Text('plain'); } }",
            "export default { view(ctx) { return Text('object'); } }",
            "export default class extends Dashboard { canGoBack() { return true; } render() { return Text('half'); } }",
        ]
        for (index, script) in scripts.enumerated() {
            let made = try api.create(CreateDashboardRequest(title: "No back \(index)", script: script))
            let view = try await api.view(made.id)
            XCTAssertNil(view.error)
            XCTAssertEqual(view.canGoBack == true, index == 2, "script \(index)")
            let result = try await api.back(made.id)
            XCTAssertNil(result.error, "script \(index)")
            let after = try await api.view(made.id)
            XCTAssertNil(after.error, "script \(index)")
            api.close(made.id)
        }
    }

    func testBackOnADashboardThatIsNotOpenDoesNothing() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Closed", script: detailScript))
        let result = try await api.back(made.id)
        XCTAssertNil(result.error)
        XCTAssertEqual(api.openInstances, 0)
    }

    // MARK: S3

    func testAnEndlessBackStopsAtTheLimitAndShowsTheError() async throws {
        let script = """
            export default class extends Dashboard {
              canGoBack() { return true; }
              back(cx) { for (;;) {} }
              render() { return Text("x"); }
            }
            """
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Loop", script: script))
        let view = try await api.view(made.id)
        XCTAssertEqual(view.canGoBack, true)
        let result = try await api.back(made.id)
        XCTAssertEqual(result.error, "the script ran too long and was stopped")
        let after = try await api.view(made.id)
        // The failure is shown once, like a failed click, and the next view starts the dashboard again.
        XCTAssertEqual(after.error, "the script ran too long and was stopped")
        api.close(made.id)
    }

    func testBackAsksTheSameThroughTheRemoteSession() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Remote", script: detailScript))
        var view = try await api.view(made.id, session: DashboardsAPI.remoteSession)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try action(view, "Alpha")), session: DashboardsAPI.remoteSession)
        view = try await api.view(made.id, session: DashboardsAPI.remoteSession)
        XCTAssertEqual(view.canGoBack, true)
        _ = try await api.back(made.id, session: DashboardsAPI.remoteSession)
        view = try await api.view(made.id, session: DashboardsAPI.remoteSession)
        XCTAssertNotEqual(view.canGoBack, true)
        api.close(made.id, session: DashboardsAPI.remoteSession)
    }

    func testTheViewEncodesCanGoBackOnlyWhenTrue() throws {
        let summary = RemoteDashboard(id: "x", title: "X", icon: "star", color: "blue")
        let off = try JSONEncoder().encode(RemoteDashboardView(dashboard: summary))
        XCTAssertFalse(String(decoding: off, as: UTF8.self).contains("can_go_back"))
        let on = try JSONEncoder().encode(RemoteDashboardView(dashboard: summary, canGoBack: true))
        XCTAssertTrue(String(decoding: on, as: UTF8.self).contains(#""can_go_back":true"#))
        let decoded = try JSONDecoder().decode(RemoteDashboardView.self, from: on)
        XCTAssertEqual(decoded.canGoBack, true)
    }
}
