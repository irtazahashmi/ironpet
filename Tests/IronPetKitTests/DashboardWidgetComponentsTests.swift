import XCTest
@testable import IronPetKit

final class DashboardWidgetComponentsKitTests: XCTestCase {
    private func texts(_ n: Int) -> [DashboardNode] { (1...n).map { DashboardNode(type: "text", text: "\($0)") } }

    func testTabSelectionPrefersThePickThenValueThenFirst() {
        let options = ["°C", "°F"]
        XCTAssertEqual(DashboardTabs.selectedIndex(options: options, value: nil, picked: nil), 0)
        XCTAssertEqual(DashboardTabs.selectedIndex(options: options, value: "°F", picked: nil), 1)
        XCTAssertEqual(DashboardTabs.selectedIndex(options: options, value: "°F", picked: 0), 0)
        XCTAssertEqual(DashboardTabs.selectedIndex(options: options, value: "nope", picked: nil), 0)
        XCTAssertEqual(DashboardTabs.selectedIndex(options: options, value: nil, picked: 7), 0)
        XCTAssertNil(DashboardTabs.selectedIndex(options: [], value: nil, picked: nil))
    }

    func testSelectedChildFollowsThePick() {
        let node = DashboardNode(type: "tabs", value: "°C", children: texts(2), options: ["°C", "°F"])
        XCTAssertEqual(DashboardTabs.selectedChild(node, picked: nil)?.text, "1")
        XCTAssertEqual(DashboardTabs.selectedChild(node, picked: 1)?.text, "2")
    }

    func testMoreShowsTheFirstCountAndTogglesAll() {
        let node = DashboardNode(type: "more", children: texts(5), lines: 3)
        XCTAssertTrue(DashboardMore.hasButton(node))
        XCTAssertEqual(DashboardMore.visible(node, expanded: false).map(\.text), ["1", "2", "3"])
        XCTAssertEqual(DashboardMore.visible(node, expanded: true).count, 5)
        XCTAssertEqual(DashboardMore.buttonTitle(node, expanded: false), "Show more")
        XCTAssertEqual(DashboardMore.buttonTitle(node, expanded: true), "Show less")
    }

    func testMoreLabelOverridesShowMoreAndCountDefaultsToFive() {
        var node = DashboardNode(type: "more", label: "All items", children: texts(6))
        XCTAssertEqual(DashboardMore.count(node), 5)
        XCTAssertEqual(DashboardMore.visible(node, expanded: false).count, 5)
        XCTAssertEqual(DashboardMore.buttonTitle(node, expanded: false), "All items")
        node.children = texts(5)
        XCTAssertFalse(DashboardMore.hasButton(node))
        XCTAssertEqual(DashboardMore.visible(node, expanded: false).count, 5)
    }

    func testRangeFractionsClampAndSwap() {
        let node = DashboardNode(type: "range", points: [8, 21], min: 0, max: 30)
        let f = DashboardRange.fractions(node)
        XCTAssertEqual(f.start, 8.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(f.end, 21.0 / 30, accuracy: 1e-9)
        let out = DashboardRange.fractions(DashboardNode(type: "range", points: [40, -5], min: 0, max: 30))
        XCTAssertEqual(out.start, 0)
        XCTAssertEqual(out.end, 1)
        let swapped = DashboardRange.bounds(DashboardNode(type: "range", points: [21, 8], min: 0, max: 30))
        XCTAssertEqual([swapped.low, swapped.high], [8, 21])
        let flat = DashboardRange.fractions(DashboardNode(type: "range", points: [1, 1], min: 1, max: 1))
        XCTAssertEqual(flat.start, 0)
        XCTAssertEqual(flat.end, 0)
    }

    func testRangeAccessibilityReadsLabelAndSpan() {
        let node = DashboardNode(type: "range", text: "Today", points: [8, 21], min: 0, max: 30)
        XCTAssertEqual(DashboardRange.valueText(node), "8 to 21")
        XCTAssertEqual(DashboardRange.accessibilityText(node), "Today, 8 to 21")
        XCTAssertEqual(DashboardRange.valueText(DashboardNode(type: "range", points: [8.5, 21], min: 0, max: 30)), "8.5 to 21")
    }

    func testAnUnknownTypeDecodesAndTheScrollRowKeepsItsStyle() throws {
        let json = #"{"type":"hologram","children":[{"type":"text","text":"x"}]}"#
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(json.utf8))
        XCTAssertEqual(node.type, "hologram")
        let row = DashboardNode(type: "row", style: "scroll", children: texts(2))
        let back = try JSONDecoder().decode(DashboardNode.self, from: try JSONEncoder().encode(row))
        XCTAssertEqual(back.style, "scroll")
    }
}
