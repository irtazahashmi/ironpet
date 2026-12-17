import XCTest
@testable import IronPetCore

/// What the tree says about an element's actions (S131), static text that acts (S123) and the checks on a window picture.
final class DesktopTreeActionsTests: XCTestCase {
    private func render(_ root: AXNode) -> DesktopTreeText.Rendered {
        DesktopTreeText.render(root, app: "Calendar", window: "Week", registry: DesktopIdRegistry())
    }

    private func day(_ number: Int, actions: [String] = [], selectable: Bool = false) -> AXNode {
        var node = AXNode(role: "StaticText", value: "\(number)")
        node.actions = actions
        node.selectable = selectable
        return node
    }

    func testOtherActionsAreListedAfterTheName() {
        var row = AXNode(role: "Row", title: "Inbox")
        row.actions = ["Press", "ShowMenu", "Increment"]
        var plain = AXNode(role: "Button", title: "Save")
        plain.actions = ["Press"]
        let text = render(AXNode(role: "Window", children: [row, plain])).text
        XCTAssertTrue(text.contains("row \"Inbox\" (actions: ShowMenu, Increment)"), text)
        XCTAssertTrue(text.contains("button \"Save\"\n") || text.hasSuffix("button \"Save\""), "plain Press is not listed: \(text)")
        XCTAssertFalse(text.contains("Save\" (actions"), text)
    }

    func testActionsThatPressAlreadyUsesAreNotListed() {
        XCTAssertEqual(DesktopTreeText.extraActions(["AXPress", "AXConfirm", "AXPick", "AXOpen", "AXRaise", "AXShowDefaultUI"]), [])
        XCTAssertEqual(DesktopTreeText.extraActions(["AXDecrement", "AXDecrement", "AXShowMenu"]), ["Decrement", "ShowMenu"])
        XCTAssertEqual(DesktopTreeText.extraActions(["Name:Archive\nTarget:0x1\nSelector:(null)", "Name:Reply\nTarget:0x2"]), ["Archive", "Reply"])
    }

    func testTheItemKeepsItsActionsForTheScreen() {
        var row = AXNode(role: "Row", title: "Inbox")
        row.actions = ["ShowMenu"]
        let rendered = render(AXNode(role: "Window", children: [row]))
        XCTAssertEqual(rendered.items.values.first { $0.role == "Row" }?.actions, ["ShowMenu"])
    }

    func testAStaticTextWithAPressActionIsActionableAndSurvivesTheNumberCollapse() {
        // A month grid: 30 bare day numbers, one of them a control.
        var days = (1...30).map { day($0) }
        days[14] = day(15, actions: ["Press"])
        let text = render(AXNode(role: "Window", children: [AXNode(role: "Group", children: days)])).text
        XCTAssertTrue(text.contains("statictext \"15\" (actionable)"), text)
        XCTAssertTrue(text.contains("bare numbers left out"), "the rest of the grid is still collapsed: \(text)")
        XCTAssertFalse(text.contains("statictext \"14\""), text)
    }

    func testASelectableStaticTextIsActionable() {
        var days = (1...30).map { day($0) }
        days[3] = day(4, selectable: true)
        let text = render(AXNode(role: "Window", children: [AXNode(role: "Group", children: days)])).text
        XCTAssertTrue(text.contains("statictext \"4\" (actionable)"), text)
    }

    func testAnActionableStaticTextIsNotDroppedByThePerContainerCap() {
        var notes = (1...60).map { AXNode(role: "StaticText", value: "note number \($0)") }
        var last = AXNode(role: "StaticText", value: "the control")
        last.actions = ["Press"]
        notes.append(last)
        let text = DesktopTreeText.render(AXNode(role: "Window", children: [AXNode(role: "Group", children: notes)]), app: "A", window: "W",
                                          registry: DesktopIdRegistry(), maxPerContainer: 40).text
        XCTAssertTrue(text.contains("\"the control\" (actionable)"), text)
        XCTAssertFalse(text.contains("note number 50"), "the plain texts past the cap are still dropped")
        XCTAssertTrue(text.contains("(tree trimmed)"))
    }

    func testAPlainStaticTextIsNotActionable() {
        let text = render(AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "hello")])).text
        XCTAssertFalse(text.contains("actionable"), text)
    }

    func testWhichElementsHaveTheirActionsRead() {
        XCTAssertTrue(DesktopTreeText.wantsActions(AXNode(role: "Button", title: "x")))
        XCTAssertTrue(DesktopTreeText.wantsActions(AXNode(role: "StaticText", value: "15")))
        XCTAssertFalse(DesktopTreeText.wantsActions(AXNode(role: "StaticText")), "no text, nothing to list")
        XCTAssertFalse(DesktopTreeText.wantsActions(AXNode(role: "Group")))
        XCTAssertFalse(DesktopTreeText.wantsActions(AXNode(role: "ScrollArea")))
    }

    // MARK: The window picture

    func testATransparentMarginIsRefused() {
        XCTAssertFalse(DesktopShotFill.fills(width: 1600, height: 655) { x, y in x < 800 && y < 328 })
    }

    func testAnOpaqueBlankMarginIsRefusedBySize() {
        // The picture is opaque everywhere, so the transparency check passes, but it is not the size of the window: 3440 x 1409 points at
        // scale 1 should be 3440 x 1409 pixels, and 1600 x 655 is a resampled capture with margins.
        XCTAssertTrue(DesktopShotFill.fills(width: 1600, height: 655) { _, _ in true })
        let expected = DesktopShotFill.pixelSize(contentWidth: 3440, contentHeight: 1409, pointPixelScale: 1)
        XCTAssertFalse(DesktopShotFill.sizeMatches(expected: expected, actual: (1600, 655)))
    }

    func testThePictureOfTheAskedSizeIsAccepted() {
        let expected = DesktopShotFill.pixelSize(contentWidth: 1844, contentHeight: 1244, pointPixelScale: 2)
        XCTAssertTrue(DesktopShotFill.sizeMatches(expected: expected, actual: (3688, 2488)))
        XCTAssertTrue(DesktopShotFill.sizeMatches(expected: expected, actual: (3687, 2489)), "a pixel of rounding")
        XCTAssertFalse(DesktopShotFill.sizeMatches(expected: expected, actual: (1844, 1244)), "half the size")
        XCTAssertFalse(DesktopShotFill.sizeMatches(expected: expected, actual: (3688, 0)))
    }
}
