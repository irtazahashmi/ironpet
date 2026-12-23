import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The `key` option: the runtime passes it through to the node.
final class DashboardKeyRuntimeTests: XCTestCase {
    private func root(_ expression: String) async throws -> DashboardNode {
        let script = "export default { view() { return \(expression); } };"
        return try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
    }

    func testListItemsAndComponentsCarryTheirKey() async throws {
        let tree = try await root(#"Column([List([{title: "a", key: "x"}, {title: "b", key: 7}, {title: "c"}]), TextField({key: "name"}), Text("t", {key: "t1"}), Card({title: "c", key: "card"})])"#)
        let kids = try XCTUnwrap(tree.children)
        XCTAssertEqual(kids[0].children?.map(\.key), ["x", "7", nil])
        XCTAssertEqual(kids[1].key, "name")
        XCTAssertEqual(kids[2].key, "t1")
        XCTAssertEqual(kids[3].key, "card")
    }

    func testAKeyThatIsNotAStringOrNumberIsDropped() async throws {
        let tree = try await root(#"Column([Text("a", {key: {}}), Text("b", {key: null}), Button({label: "x", key: true})])"#)
        XCTAssertEqual(tree.children?.map(\.key), [nil, nil, nil])
    }
}
