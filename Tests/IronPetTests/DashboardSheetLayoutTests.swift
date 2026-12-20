import AppKit
import IronPetKit
import SwiftUI
import XCTest

/// A `sheet` child draws nothing in the page, so it adds no gap to the column or row that holds it (S2, S3). The iPhone test of the
/// same shared code is `DashboardSheetLayoutTests` in iOS/IronPetRemoteTests.
@MainActor
final class DashboardSheetLayoutTests: XCTestCase {
    private func size(_ node: DashboardNode) -> CGSize {
        let host = NSHostingView(rootView: DashboardNodeView(node: node) { _ in }.fixedSize())
        return host.fittingSize
    }

    private let card = DashboardNode(type: "card", text: "Detail", caption: "A line of detail")
    private let sheet = DashboardNode(type: "sheet", text: "Edit", children: [DashboardNode(type: "text", text: "Body")])

    func testAColumnWithASheetIsAsTallAsWithout() {
        let without = size(DashboardNode(type: "column", children: [card]))
        XCTAssertGreaterThan(without.height, 0)
        XCTAssertEqual(size(DashboardNode(type: "column", children: [card, sheet])).height, without.height, accuracy: 0.5)
        XCTAssertEqual(size(DashboardNode(type: "column", children: [sheet, card])).height, without.height, accuracy: 0.5)
    }

    func testARowWithASheetIsAsWideAsWithout() {
        let without = size(DashboardNode(type: "row", children: [card, card]))
        XCTAssertEqual(size(DashboardNode(type: "row", children: [card, card, sheet])).width, without.width, accuracy: 0.5)
    }

    func testTheSpacingBetweenVisibleChildrenStaysTwelvePoints() {
        let one = size(DashboardNode(type: "column", children: [card])).height
        let two = size(DashboardNode(type: "column", children: [card, card])).height
        // The second card adds its own height and one 12 pt gap. A sheet between them must not add a second gap.
        XCTAssertEqual(size(DashboardNode(type: "column", children: [card, sheet, card])).height, two, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(two - one, 12, "the gap between two visible cards is still there")
    }
}

/// A plain and a toned button in one row are the same height (S1).
@MainActor
final class DashboardButtonLayoutTests: XCTestCase {
    private func size(_ node: DashboardNode) -> CGSize {
        NSHostingView(rootView: DashboardNodeView(node: node) { _ in }.fixedSize()).fittingSize
    }

    func testAPlainAndATonedButtonAreTheSameHeight() {
        let plain = size(DashboardNode(type: "button", label: "Plain", action: "a"))
        let toned = size(DashboardNode(type: "button", label: "Plain", tone: "good", action: "a"))
        XCTAssertGreaterThan(plain.height, 0)
        XCTAssertEqual(plain.height, toned.height, accuracy: 0.5)
        let row = size(DashboardNode(type: "row", children: [DashboardNode(type: "button", label: "Plain", action: "a"),
                                                             DashboardNode(type: "button", label: "Good", tone: "good", action: "b")]))
        XCTAssertEqual(row.height, plain.height, accuracy: 0.5)
    }
}
