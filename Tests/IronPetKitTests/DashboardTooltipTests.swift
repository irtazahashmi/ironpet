import XCTest
@testable import IronPetKit

final class DashboardTooltipTests: XCTestCase {
    // MARK: Wire

    func testTooltipKeysRoundTrip() throws {
        let tip = DashboardNode(type: "column", children: [DashboardNode(type: "text", text: "Mon")])
        let node = DashboardNode(type: "chart", points: [1, 2], chart: "bar",
                                 tooltip: DashboardNode(type: "text", text: "x"), tooltips: [tip, nil])
        let data = try JSONEncoder().encode(node)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((json["tooltip"] as? [String: Any])?["type"] as? String, "text")
        XCTAssertEqual((json["tooltips"] as? [Any])?.count, 2)
        XCTAssertEqual(try JSONDecoder().decode(DashboardNode.self, from: data), node)
    }

    func testNodeWithoutTooltipKeysDecodesWithNil() throws {
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"stat","label":"Cost","value":"$629"}"#.utf8))
        XCTAssertNil(node.tooltip)
        XCTAssertNil(node.tooltips)
    }

    func testNodeWithTooltipKeysDecodes() throws {
        let json = #"{"type":"chart","points":[1,2],"tooltips":[{"type":"text","text":"a"},null],"tooltip":{"type":"text","text":"t"}}"#
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(json.utf8))
        XCTAssertEqual(node.tooltip?.node.text, "t")
        XCTAssertEqual(node.tooltips?.count, 2)
        XCTAssertEqual(node.tooltips?[0]?.text, "a")
        XCTAssertNil(node.tooltips?[1])
    }

    // MARK: Interactive

    func testTextTooltipIsNotInteractive() {
        XCTAssertFalse(DashboardTooltip.isInteractive(DashboardNode(type: "text", text: "Tue 15 Dec")))
        XCTAssertFalse(DashboardTooltip.isInteractive(DashboardNode(type: "button", label: "Go")))
        XCTAssertFalse(DashboardTooltip.isInteractive(DashboardNode(type: "markdown", text: "plain **words**")))
    }

    func testButtonWithActionIsInteractive() {
        XCTAssertTrue(DashboardTooltip.isInteractive(DashboardNode(type: "button", label: "Go", action: "h1")))
    }

    func testMarkdownWithLinkIsInteractive() {
        XCTAssertTrue(DashboardTooltip.isInteractive(DashboardNode(type: "markdown", text: "see [docs](https://ironpet.ai)")))
        XCTAssertTrue(DashboardTooltip.isInteractive(DashboardNode(type: "markdown", text: "https://ironpet.ai")))
    }

    func testInteractiveInsideRowsAndColumns() {
        let button = DashboardNode(type: "button", label: "Go", action: "h1")
        let tree = DashboardNode(type: "column", children: [DashboardNode(type: "text", text: "a"), DashboardNode(type: "row", children: [button])])
        XCTAssertTrue(DashboardTooltip.isInteractive(tree))
        let plain = DashboardNode(type: "column", children: [DashboardNode(type: "row", children: [DashboardNode(type: "text", text: "a")])])
        XCTAssertFalse(DashboardTooltip.isInteractive(plain))
    }

    func testPlainTextJoinsTheWords() {
        let tree = DashboardNode(type: "column", children: [DashboardNode(type: "text", text: "Mon"), DashboardNode(type: "stat", label: "Cost", value: "$3")])
        XCTAssertEqual(DashboardTooltip.plainText(tree), "Mon, Cost $3")
    }

    // MARK: Pointer to index

    func testBarIndexFollowsSlots() {
        XCTAssertEqual(DashboardTooltip.index(atX: 0, width: 100, count: 4, bars: true), 0)
        XCTAssertEqual(DashboardTooltip.index(atX: 24.9, width: 100, count: 4, bars: true), 0)
        XCTAssertEqual(DashboardTooltip.index(atX: 25, width: 100, count: 4, bars: true), 1)
        XCTAssertEqual(DashboardTooltip.index(atX: 60, width: 100, count: 4, bars: true), 2)
        XCTAssertEqual(DashboardTooltip.index(atX: 100, width: 100, count: 4, bars: true), 3)
    }

    func testLineIndexIsTheNearestPoint() {
        XCTAssertEqual(DashboardTooltip.index(atX: 0, width: 100, count: 3, bars: false), 0)
        XCTAssertEqual(DashboardTooltip.index(atX: 24, width: 100, count: 3, bars: false), 0)
        XCTAssertEqual(DashboardTooltip.index(atX: 26, width: 100, count: 3, bars: false), 1)
        XCTAssertEqual(DashboardTooltip.index(atX: 100, width: 100, count: 3, bars: false), 2)
        XCTAssertEqual(DashboardTooltip.index(atX: 40, width: 100, count: 1, bars: false), 0)
    }

    func testIndexOutsideThePlotAndEmptyChart() {
        for bars in [true, false] {
            XCTAssertNil(DashboardTooltip.index(atX: -1, width: 100, count: 4, bars: bars))
            XCTAssertNil(DashboardTooltip.index(atX: 101, width: 100, count: 4, bars: bars))
            XCTAssertNil(DashboardTooltip.index(atX: 5, width: 100, count: 0, bars: bars))
            XCTAssertNil(DashboardTooltip.index(atX: 5, width: 0, count: 4, bars: bars))
            XCTAssertNil(DashboardTooltip.index(atX: .nan, width: 100, count: 4, bars: bars))
        }
    }

    func testEntryHandlesShortAndNilArrays() {
        let tip = DashboardNode(type: "text", text: "a")
        XCTAssertEqual(DashboardTooltip.entry([tip, nil], 0), tip)
        XCTAssertNil(DashboardTooltip.entry([tip, nil], 1))
        XCTAssertNil(DashboardTooltip.entry([tip], 5))
        XCTAssertNil(DashboardTooltip.entry(nil, 0))
    }

    // MARK: Hover state

    func testInteractiveTooltipStaysOpenWhenThePointerMovesIn() {
        var hover = DashboardTooltipHover(interactive: true)
        hover.sourceEntered(now: 0)
        XCTAssertTrue(hover.isOpen)
        hover.sourceLeft(now: 1)
        XCTAssertEqual(hover.deadline, 1.3)
        hover.tipEntered(now: 1.1)
        hover.tick(now: 2)
        XCTAssertTrue(hover.isOpen)
        XCTAssertNil(hover.deadline)
    }

    func testInteractiveTooltipClosesAfterTheDelay() {
        var hover = DashboardTooltipHover(interactive: true)
        hover.sourceEntered(now: 0)
        hover.sourceLeft(now: 1)
        hover.tick(now: 1.2)
        XCTAssertTrue(hover.isOpen)
        hover.tick(now: 1.3)
        XCTAssertFalse(hover.isOpen)
    }

    func testLeavingTheTipClosesAfterTheDelay() {
        var hover = DashboardTooltipHover(interactive: true)
        hover.sourceEntered(now: 0)
        hover.sourceLeft(now: 1)
        hover.tipEntered(now: 1.1)
        hover.tipLeft(now: 2)
        XCTAssertTrue(hover.isOpen)
        hover.tick(now: 2.3)
        XCTAssertFalse(hover.isOpen)
    }

    func testReturningToTheSourceCancelsTheClose() {
        var hover = DashboardTooltipHover(interactive: true)
        hover.sourceEntered(now: 0)
        hover.sourceLeft(now: 1)
        hover.sourceEntered(now: 1.1)
        hover.tick(now: 5)
        XCTAssertTrue(hover.isOpen)
    }

    func testActionClosesAtOnce() {
        var hover = DashboardTooltipHover(interactive: true)
        hover.sourceEntered(now: 0)
        hover.sourceLeft(now: 1)
        hover.tipEntered(now: 1.1)
        hover.actionRan()
        XCTAssertFalse(hover.isOpen)
        XCTAssertNil(hover.deadline)
    }

    func testTextOnlyTooltipNeverTakesThePointer() {
        var hover = DashboardTooltipHover(interactive: false)
        hover.sourceEntered(now: 0)
        hover.tipEntered(now: 0.1)
        hover.sourceLeft(now: 0.2)
        XCTAssertFalse(hover.isOpen)
        XCTAssertNil(hover.deadline)
    }
}

final class DashboardTooltipPlacementTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
    private let size = CGSize(width: 100, height: 40)

    func testSitsRightAndBelowThePointer() {
        XCTAssertEqual(DashboardTooltip.place(pointer: CGPoint(x: 50, y: 50), size: size, bounds: bounds), CGPoint(x: 64, y: 64))
    }

    func testFlipsLeftAtTheRightEdge() {
        XCTAssertEqual(DashboardTooltip.place(pointer: CGPoint(x: 380, y: 50), size: size, bounds: bounds).x, 266)
    }

    func testFlipsAboveAtTheBottomEdge() {
        XCTAssertEqual(DashboardTooltip.place(pointer: CGPoint(x: 50, y: 290), size: size, bounds: bounds).y, 236)
    }

    func testStaysInsideWhenNeitherSideFits() {
        let tight = CGRect(x: 0, y: 0, width: 120, height: 50)
        let origin = DashboardTooltip.place(pointer: CGPoint(x: 60, y: 25), size: size, bounds: tight)
        XCTAssertTrue(tight.contains(origin))
        XCTAssertLessThanOrEqual(origin.x + size.width, tight.maxX)
    }

    func testAnchorRectOfABarAndAPoint() {
        XCTAssertEqual(DashboardTooltip.anchorRect(index: 2, count: 4, width: 100, height: 90, bars: true), CGRect(x: 50, y: 0, width: 25, height: 90))
        XCTAssertEqual(DashboardTooltip.anchorRect(index: 1, count: 3, width: 100, height: 90, bars: false), CGRect(x: 46, y: 0, width: 8, height: 90))
        XCTAssertEqual(DashboardTooltip.anchorRect(index: 9, count: 3, width: 100, height: 90, bars: true), CGRect(x: 0, y: 0, width: 100, height: 90))
    }
}
