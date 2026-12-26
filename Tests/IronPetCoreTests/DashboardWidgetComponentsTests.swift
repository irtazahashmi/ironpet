import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `Tabs`, `More`, `Range` and a scrolling `Row`: what the prelude builds.
final class DashboardWidgetComponentsTests: XCTestCase {
    private func root(_ expression: String) async throws -> DashboardNode {
        let script = "export default { view() { return \(expression); } };"
        return try await DashboardRuntime.render(script: script, data: [:], allowed: [], host: DashboardRuntime.Host()).root
    }

    func testTabsBuildsATabsNode() async throws {
        let tree = try await root(#"Tabs({title: "Units", options: ["°C", "°F"], value: "°C", children: [Text("20"), Text("68")]})"#)
        XCTAssertEqual(tree.type, "tabs")
        XCTAssertEqual(tree.text, "Units")
        XCTAssertEqual(tree.options, ["°C", "°F"])
        XCTAssertEqual(tree.value, "°C")
        XCTAssertEqual(tree.children?.map(\.text), ["20", "68"])
    }

    func testTabsChildrenPairUpWithOptions() async throws {
        let extra = try await root(#"Tabs({options: ["a"], children: [Text("1"), Text("2")]})"#)
        XCTAssertEqual(extra.children?.count, 1)
        let missing = try await root(#"Tabs({options: ["a", "b", "c"], children: [Text("1")]})"#)
        XCTAssertEqual(missing.children?.map(\.type), ["text", "column", "column"])
        XCTAssertEqual(missing.children?[1].children, [])
    }

    func testMoreCountDefaultsToFiveAndTakesALabel() async throws {
        let plain = try await root(#"More({children: [Text("a")]})"#)
        XCTAssertEqual(plain.type, "more")
        XCTAssertEqual(plain.lines, 5)
        XCTAssertNil(plain.label)
        let custom = try await root(#"More({count: 3, label: "All", children: [Text("a"), Text("b"), Text("c"), Text("d"), Text("e")]})"#)
        XCTAssertEqual(custom.lines, 3)
        XCTAssertEqual(custom.label, "All")
        XCTAssertEqual(custom.children?.count, 5)
        let bad = try await root(#"More({count: "x", children: []})"#)
        XCTAssertEqual(bad.lines, 5)
    }

    func testRangeBuildsARangeNode() async throws {
        let tree = try await root(#"Range({min: 0, max: 30, low: 8, high: 21, tone: "warn", label: "Today"})"#)
        XCTAssertEqual(tree.type, "range")
        XCTAssertEqual(tree.min, 0)
        XCTAssertEqual(tree.max, 30)
        XCTAssertEqual(tree.points, [8, 21])
        XCTAssertEqual(tree.text, "Today")
        XCTAssertEqual(tree.tone, "warn")
    }

    func testRangeClampsAndSwaps() async throws {
        let tree = try await root(#"Range({min: 0, max: 30, low: 40, high: -5})"#)
        XCTAssertEqual(tree.points, [0, 30])
        let swapped = try await root(#"Range({min: 0, max: 30, low: 21, high: 8, caption: "c"})"#)
        XCTAssertEqual(swapped.points, [8, 21])
        XCTAssertEqual(swapped.caption, "c")
        let nan = try await root(#"Range({min: 0, max: 10, low: NaN})"#)
        XCTAssertEqual(nan.points, [0, 10])
    }

    func testScrollRowHasTheScrollStyle() async throws {
        let scrolling = try await root(#"Row([Text("a"), Text("b")], {scroll: true})"#)
        XCTAssertEqual(scrolling.type, "row")
        XCTAssertEqual(scrolling.style, "scroll")
        let plain = try await root(#"Row([Text("a")], {scroll: "yes"})"#)
        XCTAssertNil(plain.style)
        let none = try await root(#"Row([Text("a")])"#)
        XCTAssertNil(none.style)
    }

    func testTheNewComponentsTakeAKey() async throws {
        let tree = try await root(#"Column([Tabs({key: "t", options: [], children: []}), More({key: "m", children: []}), Range({key: "r"})])"#)
        XCTAssertEqual(tree.children?.map(\.key), ["t", "m", "r"])
    }
}
