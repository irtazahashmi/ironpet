import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Actions on a list item: the script side. The Mac menu and the iPhone swipe draw the `actions` of the `item` node.
@MainActor
final class DashboardItemActionsTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-actions-\(UUID().uuidString)")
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

    private let classScript = """
        export default class extends Dashboard {
          init(ctx, cx) { this.log = []; }
          render(ctx) {
            return Column([
              Text("log: " + this.log.join(",")),
              List([
                { title: "Write the docs", actions: [
                  { label: "Done", tone: "good", symbol: "checkmark", onClick: (cx) => { this.log.push("done"); cx.notify(); } },
                  { label: "Delete", tone: "bad", symbol: "trash", onClick: (cx) => { this.log.push("delete"); cx.notify(); } },
                  { tone: "bad" },
                ] },
                { title: "Plain row" },
              ]),
            ]);
          }
        }
        """

    private let objectScript = """
        export default {
          view(ctx) {
            return List([{ title: "A", actions: [{ label: "Mark", onClick: { setData: { marked: true } } }] }]);
          },
        };
        """

    // MARK: S1 and S2 (the script side: the node carries the actions and each handler runs)

    func testItemCarriesItsActionsAndChoosingDeleteRunsItsHandler() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Actions", script: classScript))
        var view = try await api.view(made.id)
        let items = try XCTUnwrap(find("list", in: try XCTUnwrap(view.root, view.error ?? "no view"))).children ?? []
        let actions = try XCTUnwrap(items[0].actions)
        XCTAssertEqual(actions.map(\.label), ["Done", "Delete"], "an action without a label is skipped")
        XCTAssertEqual(actions.map(\.tone), ["good", "bad"])
        XCTAssertEqual(actions.map(\.symbol), ["checkmark", "trash"])
        let delete = try XCTUnwrap(actions[1].action)
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: delete))
        XCTAssertNil(result.error)
        view = try await api.view(made.id)
        let shown = texts(try XCTUnwrap(view.root))
        XCTAssertTrue(shown.contains("log: delete"), "\(shown)")
        api.close(made.id)
    }

    func testObjectFormActionRunsLikeAButtonClick() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Actions", script: objectScript))
        let view = try await api.view(made.id)
        let item = try XCTUnwrap(find("item", in: try XCTUnwrap(view.root, view.error ?? "no view")))
        let handler = try XCTUnwrap(item.actions?.first?.action)
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNil(result.error)
        XCTAssertEqual(api.store.data(made.id)["marked"] as? Bool, true)
        api.close(made.id)
    }

    // MARK: S3

    func testItemWithoutActionsHasNoActionsKey() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Actions", script: classScript))
        let view = try await api.view(made.id)
        let items = try XCTUnwrap(find("list", in: try XCTUnwrap(view.root))).children ?? []
        XCTAssertNil(items[1].actions)
        let json = String(decoding: try JSONEncoder().encode(items[1]), as: UTF8.self)
        XCTAssertFalse(json.contains("actions"), json)
        api.close(made.id)
    }

    func testOlderNodeJSONWithoutActionsStillDecodes() throws {
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"item","text":"x"}"#.utf8))
        XCTAssertNil(node.actions)
        let withActions = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"item","actions":[{"label":"Go","tone":"bad","action":"h1"}]}"#.utf8))
        XCTAssertEqual(withActions.actions, [DashboardItemAction(label: "Go", tone: "bad", action: "h1")])
    }
}
