import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `TextField` and `Search`: the text reaches the script's change and submit handlers next to the handler id, and stays view state.
@MainActor
final class DashboardInputTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-input-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.stepDeadline = 2
        return api
    }

    private func find(_ type: String, in node: DashboardNode) -> DashboardNode? {
        if node.type == type { return node }
        for child in node.children ?? [] { if let found = find(type, in: child) { return found } }
        return nil
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.text].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private let searchScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.query = ""; this.submitted = []; this.rows = ["Fix the login test", "Review the sidebar", "Print the release notes", "Prune old branches"]; }
          render(ctx) {
            const shown = this.rows.filter((r) => r.toLowerCase().includes(this.query.toLowerCase()));
            return Column([
              Search({ placeholder: "Filter", value: this.query, onChange: (value, cx) => { this.query = value; cx.notify(); },
                       onSubmit: (value, cx) => { this.submitted.push(value); cx.notify(); } }),
              Text("submitted " + this.submitted.length + ": " + this.submitted.join("|")),
              List(shown.map((r) => ({ title: r }))),
            ]);
          }
        }
        """

    private func titles(_ view: RemoteDashboardView) throws -> [String] {
        try XCTUnwrap(find("list", in: try XCTUnwrap(view.root, view.error ?? "no view"))).children?.compactMap(\.text) ?? []
    }

    // MARK: S1

    func testTypingFiltersTheListAndSavesNothing() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Search", script: searchScript))
        let storage = api.store.paths.storage(made.id)
        let savedBefore = try? Data(contentsOf: storage)
        var view = try await api.view(made.id)
        let search = try XCTUnwrap(find("search", in: try XCTUnwrap(view.root)))
        XCTAssertEqual(search.placeholder, "Filter")
        XCTAssertEqual(search.value, "")
        XCTAssertEqual(try titles(view).count, 4)

        for typed in ["p", "pr"] {
            let result = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(search.action), value: typed))
            XCTAssertNil(result.error)
            view = try await api.view(made.id)
            XCTAssertEqual(try XCTUnwrap(find("search", in: try XCTUnwrap(view.root))).value, typed)
        }
        XCTAssertEqual(try titles(view), ["Print the release notes", "Prune old branches"])
        XCTAssertEqual(api.store.data(made.id) as NSDictionary, [:] as NSDictionary)
        XCTAssertEqual(try? Data(contentsOf: storage), savedBefore, "typing wrote to storage.json")
        api.close(made.id)
    }

    // MARK: S2

    func testSubmitRunsOnceWithTheText() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Search", script: searchScript))
        var view = try await api.view(made.id)
        let search = try XCTUnwrap(find("search", in: try XCTUnwrap(view.root)))
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(search.submit), value: "release"))
        XCTAssertNil(result.error)
        view = try await api.view(made.id)
        let shown = texts(try XCTUnwrap(view.root))
        XCTAssertTrue(shown.contains("submitted 1: release"), "\(shown)")
        api.close(made.id)
    }

    // MARK: S3 (the script side: a redraw does not lose what the person typed)

    func testAChangeFromAnOlderViewStillReachesTheScript() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Search", script: searchScript))
        let first = try await api.view(made.id)
        let handler = try XCTUnwrap(find("search", in: try XCTUnwrap(first.root))?.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: handler, value: "p"))
        let second = try await api.view(made.id)
        XCTAssertNotEqual(find("search", in: try XCTUnwrap(second.root))?.action, handler, "a render gives new ids")
        // The phone typed the next character before the second view came back, so it still sends the id of the first.
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler, value: "pr"))
        XCTAssertNil(result.error)
        let filtered = try await api.view(made.id)
        XCTAssertEqual(try titles(filtered).count, 2)
        api.close(made.id)
    }

    func testAnOlderButtonStillDoesNotRun() async throws {
        let script = """
            export default class extends Dashboard {
              init(ctx, cx) { this.n = 0; }
              render(ctx) { return Column([Text(String(this.n)), Button({ label: "+", onClick: (cx) => { this.n += 1; cx.notify(); } })]); }
            }
            """
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Counter", script: script))
        let first = try await api.view(made.id)
        let handler = try XCTUnwrap(find("button", in: try XCTUnwrap(first.root))?.action)
        // The view must change for the ids to change: a view that draws the same again keeps its ids (#1146).
        let pressed = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNil(pressed.error)
        _ = try await api.view(made.id)
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNotNil(result.error)
        api.close(made.id)
    }

    func testAnInputThatSetsNoValueShowsAnEmptyField() async throws {
        let script = "export default class extends Dashboard { render() { return Column([TextField({ placeholder: 'Name' })]); } }"
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Form", script: script))
        let shown = try await api.view(made.id)
        let field = try XCTUnwrap(find("textfield", in: try XCTUnwrap(shown.root)))
        XCTAssertEqual(field.value, "")
        XCTAssertNil(field.action)
        XCTAssertNil(field.submit)
        api.close(made.id)
    }

    // MARK: S4 (the phone's route)

    func testThePhoneSendsTheTextWithTheHandlerId() async throws {
        let rig = try ContractRig()
        let remote = RemoteDashboards(api: rig.api)
        let made = try rig.api.dashboards.create(CreateDashboardRequest(title: "Search", script: searchScript))
        let view = try await remote.view(made.id)
        let tree = try XCTUnwrap(view["root"] as? [String: Any])
        let search = try XCTUnwrap((tree["children"] as? [[String: Any]])?.first)
        XCTAssertEqual(search["type"] as? String, "search")
        XCTAssertEqual(search["placeholder"] as? String, "Filter")
        let submit = try XCTUnwrap(search["submit"] as? String)
        let result = try await remote.click(made.id, ["handler": submit, "value": "phone"])
        XCTAssertNil(result["error"] as? String)
        let after = try await remote.view(made.id)
        let texts = ((after["root"] as? [String: Any])?["children"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        XCTAssertTrue(texts.contains("submitted 1: phone"), "\(texts)")
        rig.api.dashboards.close(made.id, session: DashboardsAPI.remoteSession)
    }

    func testATextOverTheLimitIsRefused() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Search", script: searchScript))
        let view = try await api.view(made.id)
        let handler = try XCTUnwrap(find("search", in: try XCTUnwrap(view.root))?.action)
        let long = String(repeating: "a", count: DashboardClickRequest.maxValueLength + 1)
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler, value: long))
        XCTAssertNotNil(result.error)
        api.close(made.id)
    }

    // MARK: S5

    func testAnObjectDashboardWithoutInputsDrawsAsBefore() async throws {
        let script = "export default { view(ctx) { return Column([Text('Hi'), Button({ label: 'Go', onClick: { chat: true } })]); } };"
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Plain", script: script))
        let view = try await api.view(made.id)
        let root = try XCTUnwrap(view.root)
        XCTAssertEqual(root.children?.map(\.type), ["text", "button"])
        let encoded = String(decoding: try JSONEncoder().encode(root), as: UTF8.self)
        XCTAssertFalse(encoded.contains("placeholder"))
        XCTAssertFalse(encoded.contains("submit"))
    }

    func testAnObjectDashboardKeepsTheTextOnlyWhenItSavesIt() async throws {
        let script = """
            export default { view(ctx) { return Column([
              TextField({ value: ctx.data.name ?? "", onChange: (value) => { if (value.endsWith("!")) ironpet.setData({ name: value }); } }),
            ]); } };
            """
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Form", script: script))
        let shown = try await api.view(made.id)
        let field = try XCTUnwrap(find("textfield", in: try XCTUnwrap(shown.root)))
        let handler = try XCTUnwrap(field.action)
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: handler, value: "Ada"))
        XCTAssertEqual(api.store.data(made.id) as NSDictionary, [:] as NSDictionary, "a change that does not call setData saves nothing")
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: handler, value: "Ada!"))
        XCTAssertEqual(api.store.data(made.id)["name"] as? String, "Ada!")
        let redrawn = try await api.view(made.id)
        let after = try XCTUnwrap(find("textfield", in: try XCTUnwrap(redrawn.root)))
        XCTAssertEqual(after.value, "Ada!")
    }
}
