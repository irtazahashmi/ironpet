import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// The `tooltip` option of the components, the points of a `Chart`, and the sanitizer that keeps a tooltip to the allowed types.
final class DashboardTooltipRuntimeTests: XCTestCase {
    private func first(_ expression: String) async throws -> DashboardNode {
        let script = "export default { view() { return Column([\(expression)]); } };"
        let tree = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
        return try XCTUnwrap(tree.children?.first)
    }

    func testChartPointsFillLabelsAndAlignedTooltips() async throws {
        let node = try await first(#"Chart({kind: "bar", points: [{value: 3, label: "Mon", tooltip: Text("a")}, {value: 5, label: "Tue"}, {value: 2, label: "Wed", tooltip: "c"}]})"#)
        XCTAssertEqual(node.points, [3, 5, 2])
        XCTAssertEqual(node.labels, ["Mon", "Tue", "Wed"])
        XCTAssertEqual(node.tooltips?.count, 3)
        XCTAssertEqual(node.tooltips?[0]?.text, "a")
        XCTAssertNil(node.tooltips?[1])
        XCTAssertEqual(node.tooltips?[2], DashboardNode(type: "text", text: "c"))
    }

    func testChartTooltipCallbackGetsIndexAndValue() async throws {
        let node = try await first(#"Chart({kind: "bar", points: [4, 7], labels: ["a", "b"], tooltip: (i, v) => "i" + i + " v" + v})"#)
        XCTAssertEqual(node.labels, ["a", "b"])
        XCTAssertEqual(node.tooltips?.map { $0?.text }, ["i0 v4", "i1 v7"])
    }

    func testPointTooltipWinsOverTheCallback() async throws {
        let node = try await first(#"Chart({points: [{value: 1, tooltip: "own"}, 2], tooltip: (i) => "cb" + i})"#)
        XCTAssertEqual(node.tooltips?.map { $0?.text }, ["own", "cb1"])
    }

    func testChartWithoutTooltipsLeavesTheKeyOut() async throws {
        let node = try await first(#"Chart({points: [1, 2, 3], tooltip: () => null})"#)
        XCTAssertEqual(node.points, [1, 2, 3])
        XCTAssertNil(node.tooltips)
        XCTAssertNil(node.labels)
    }

    func testCallbackReturningNullForSomePointsGivesNull() async throws {
        let node = try await first(#"Chart({points: [1, 2], tooltip: (i) => i === 1 ? "x" : null})"#)
        XCTAssertEqual(node.tooltips?.count, 2)
        XCTAssertNil(node.tooltips?[0])
        XCTAssertEqual(node.tooltips?[1]?.text, "x")
    }

    func testTableTooltipsPerRow() async throws {
        let node = try await first(#"Table({columns: ["a"], rows: [["1"], ["2"]], tooltip: (i, row) => i === 0 ? Text("row " + row[0]) : undefined})"#)
        XCTAssertEqual(node.tooltips?.count, 2)
        XCTAssertEqual(node.tooltips?[0]?.text, "row 1")
        XCTAssertNil(node.tooltips?[1])
    }

    func testStringTooltipBecomesTextOnEveryComponent() async throws {
        let expected = DashboardNode(type: "text", text: "Tue 15 Dec")
        let stat = try await first(#"Stat({label: "Cost", value: "$629", tooltip: "Tue 15 Dec"})"#)
        XCTAssertEqual(stat.tooltip?.node, expected)
        let text = try await first(#"Text("hi", {tooltip: "Tue 15 Dec"})"#)
        XCTAssertEqual(text.tooltip?.node, expected)
        let button = try await first(#"Button({label: "Go", onClick: () => {}, tooltip: "Tue 15 Dec"})"#)
        XCTAssertEqual(button.tooltip?.node, expected)
        XCTAssertNotNil(button.action)
        let image = try await first(#"Image({symbol: "star", tooltip: "Tue 15 Dec"})"#)
        XCTAssertEqual(image.tooltip?.node, expected)
        let list = try await first(#"List([{title: "a", tooltip: "Tue 15 Dec"}, {title: "b"}])"#)
        XCTAssertEqual(list.children?[0].tooltip?.node, expected)
        XCTAssertNil(list.children?[1].tooltip)
    }

    func testStringTooltipIsNotInteractive() async throws {
        let stat = try await first(#"Stat({label: "Cost", value: "$629", tooltip: "Tue 15 Dec"})"#)
        XCTAssertFalse(DashboardTooltip.isInteractive(try XCTUnwrap(stat.tooltip).node))
    }

    func testNoTooltipLeavesTheKeyOut() async throws {
        let node = try await first(#"Stat({label: "Cost", value: "$629", tooltip: null})"#)
        XCTAssertNil(node.tooltip)
    }

    func testImageSymbolAndTone() async throws {
        let node = try await first(#"Image({symbol: "dollarsign.circle", tone: "info"})"#)
        XCTAssertEqual(node.symbol, "dollarsign.circle")
        XCTAssertEqual(node.tone, "info")
        let bad = try await first(#"Image({symbol: "a b/../c"})"#)
        XCTAssertNil(bad.symbol)
    }

    func testTooltipHandlerIdsAreTheSameInAFreshContext() async throws {
        let script = """
        export default { view() { return Column([
          Chart({kind: "bar", points: [{value: 1, tooltip: Button({label: "A", onClick: {setData: {x: 1}}})}]}),
          Button({label: "B", onClick: {setData: {y: 1}}})
        ]); } };
        """
        let a = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
        let b = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
        XCTAssertEqual(a, b)
        XCTAssertNotNil(a.children?[0].tooltips?[0]?.action)
        XCTAssertNotEqual(a.children?[0].tooltips?[0]?.action, a.children?[1].action)
    }

    // S6
    func testSanitizerDropsDisallowedTypesAndNestedTooltips() async throws {
        let node = try await first(#"""
        Stat({label: "x", value: "1", tooltip: Column([
          Text("keep", {tooltip: "nested"}),
          TextField({placeholder: "p"}),
          Toggle({label: "t", value: true}),
          Row([Text("also"), Chart({points: [1]})]),
          Divider()
        ])})
        """#)
        let tip = try XCTUnwrap(node.tooltip).node
        XCTAssertEqual(tip.type, "column")
        XCTAssertEqual(tip.children?.map(\.type), ["text", "row", "divider"])
        XCTAssertNil(tip.children?[0].tooltip)
        XCTAssertEqual(tip.children?[1].children?.map(\.type), ["text"])
    }

    func testSanitizerDropsATooltipThatEndsUpEmpty() async throws {
        let node = try await first(#"Stat({label: "x", value: "1", tooltip: Column([TextField({}), Toggle({label: "t"})])})"#)
        XCTAssertNil(node.tooltip)
        let disallowed = try await first(#"Stat({label: "x", value: "1", tooltip: Table({columns: [], rows: []})})"#)
        XCTAssertNil(disallowed.tooltip)
    }

    func testSanitizerCleansEachEntryOfTooltips() async throws {
        let node = try await first(#"Chart({points: [1, 2, 3], tooltip: (i) => i === 0 ? TextField({}) : (i === 1 ? Text("ok") : null)})"#)
        XCTAssertEqual(node.tooltips?.count, 3)
        XCTAssertNil(node.tooltips?[0])
        XCTAssertEqual(node.tooltips?[1]?.text, "ok")
        let none = try await first(#"Chart({points: [1], tooltip: () => TextField({})})"#)
        XCTAssertNil(none.tooltips)
    }

    func testSanitizerReachesTooltipsDeepInTheTree() async throws {
        let script = #"export default { view() { return Column([Card({title: "c", children: [Stat({value: "1", tooltip: Toggle({label: "t"})})]})]); } };"#
        let tree = try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
        XCTAssertNil(tree.children?[0].children?[0].tooltip)
    }
}
