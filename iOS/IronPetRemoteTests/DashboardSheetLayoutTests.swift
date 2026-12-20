import SwiftUI
import UIKit
import XCTest
import IronPetKit

/// A `sheet` child draws nothing in the page, so it adds no gap to the column or row that holds it. The Mac test of the same shared
/// code is `DashboardSheetLayoutTests` in Tests/IronPetTests.
@MainActor
final class DashboardSheetLayoutTests: XCTestCase {
    private func size(_ node: DashboardNode) -> CGSize {
        let controller = UIHostingController(rootView: DashboardNodeView(node: node) { _ in })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return withExtendedLifetime(window) { controller.sizeThatFits(in: CGSize(width: 390, height: 10_000)) }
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

/// A plain and a toned button in one row are the same height (S2). The Mac test is `DashboardButtonLayoutTests` in Tests/IronPetTests.
@MainActor
final class DashboardButtonLayoutTests: XCTestCase {
    private func size(_ node: DashboardNode) -> CGSize {
        let controller = UIHostingController(rootView: DashboardNodeView(node: node) { _ in }.fixedSize())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return withExtendedLifetime(window) { controller.sizeThatFits(in: CGSize(width: 390, height: 10_000)) }
    }

    func testAPlainAndATonedButtonAreTheSameHeight() {
        let plain = size(DashboardNode(type: "button", label: "Plain", action: "a"))
        let toned = size(DashboardNode(type: "button", label: "Plain", tone: "good", action: "a"))
        XCTAssertGreaterThan(plain.height, 0)
        XCTAssertEqual(plain.height, toned.height, accuracy: 0.5)
    }
}
