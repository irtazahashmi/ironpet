import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The check circle of a list item: the script side. The Mac and the iPhone draw the `check` of the `item` node.
@MainActor
final class DashboardItemCheckTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-check-\(UUID().uuidString)")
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
                { title: "A", check: { checked: false, onClick: (cx) => { this.log.push("check"); cx.notify(); } },
                  onClick: (cx) => { this.log.push("row"); cx.notify(); } },
                { title: "B" },
                { title: "C", check: "yes" },
                { title: "D", check: null },
                { title: "E", check: 3 },
                { title: "F", check: { checked: true } },
              ]),
            ]);
          }
        }
        """

    private let objectScript = """
        export default {
          view(ctx) {
            return List([{ title: "A", check: { checked: true, onClick: { setData: { done: true } } } }, { title: "B", check: [] }]);
          },
        };
        """

    private func items(_ api: DashboardsAPI, _ id: String) async throws -> [DashboardNode] {
        let view = try await api.view(id)
        return try XCTUnwrap(find("list", in: try XCTUnwrap(view.root, view.error ?? "no view"))).children ?? []
    }

    // MARK: S1

    func testItemCarriesItsCheckAndOtherValuesGiveNone() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Check", script: classScript))
        let list = try await items(api, made.id)
        XCTAssertEqual(list[0].check?.checked, false)
        XCTAssertNotNil(list[0].check?.action)
        XCTAssertNotEqual(list[0].check?.action, list[0].action)
        XCTAssertNil(list[1].check)
        for index in 2...4 { XCTAssertNil(list[index].check, "item \(index)") }
        XCTAssertEqual(list[5].check?.checked, true)
        XCTAssertNil(list[5].check?.action, "a check without onClick has no handler")
        let json = String(decoding: try JSONEncoder().encode(list[1]), as: UTF8.self)
        XCTAssertFalse(json.contains("check"), json)
        api.close(made.id)
    }

    func testObjectFormCheckCarriesItsState() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Check", script: objectScript))
        let list = try await items(api, made.id)
        XCTAssertEqual(list[0].check?.checked, true)
        let handler = try XCTUnwrap(list[0].check?.action)
        XCTAssertNil(list[1].check, "an array is not a check")
        let result = try await api.click(DashboardClickRequest(id: made.id, handler: handler))
        XCTAssertNil(result.error)
        XCTAssertEqual(api.store.data(made.id)["done"] as? Bool, true)
        api.close(made.id)
    }

    // MARK: S2

    func testCheckHandlerRunsWithoutTheRowHandlerAndTheReverse() async throws {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Check", script: classScript))
        let first = try await items(api, made.id)[0]
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(first.check?.action)))
        var view = try await api.view(made.id)
        var shown = texts(try XCTUnwrap(view.root))
        XCTAssertTrue(shown.contains("log: check"), "\(shown)")
        let second = try await items(api, made.id)[0]
        _ = try await api.click(DashboardClickRequest(id: made.id, handler: try XCTUnwrap(second.action)))
        view = try await api.view(made.id)
        shown = texts(try XCTUnwrap(view.root))
        XCTAssertTrue(shown.contains("log: check,row"), "\(shown)")
        api.close(made.id)
    }

    func testOlderNodeJSONWithoutCheckStillDecodes() throws {
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"item","text":"x"}"#.utf8))
        XCTAssertNil(node.check)
        let with = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"item","check":{"checked":true,"action":"h1"}}"#.utf8))
        XCTAssertEqual(with.check, DashboardItemCheck(checked: true, action: "h1"))
    }
}
