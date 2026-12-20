import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// The natural width of a toggle in a row and the check circle of a list item, on the iPhone, where the Toggle is horizontally greedy.
@MainActor
final class DashboardListCheckLayoutTests: XCTestCase {
    private func fitting(_ node: DashboardNode, width: CGFloat) -> CGSize {
        let controller = UIHostingController(rootView: DashboardNodeView(node: node) { _ in }.frame(width: width))
        return controller.sizeThatFits(in: CGSize(width: width, height: 800))
    }

    private let toggle = DashboardNode(type: "toggle", label: "On", value: "true", action: "t")

    func testAToggleAloneInARowIsWellUnderHalfTheRow() {
        let row = DashboardNode(type: "row", children: [toggle])
        let natural = UIHostingController(rootView: DashboardNodeView(node: row) { _ in }).sizeThatFits(in: CGSize(width: 390, height: 800))
        XCTAssertLessThan(natural.width, 195)
        XCTAssertGreaterThan(natural.width, 0)
    }

    func testAToggleInAColumnStillFillsTheWidth() {
        let size = fitting(DashboardNode(type: "column", children: [toggle]), width: 390)
        XCTAssertEqual(size.width, 390, accuracy: 0.5)
    }

    func testARowWithGrowTextAndAToggleFillsTheRow() {
        let row = DashboardNode(type: "row", children: [DashboardNode(type: "text", text: "x", grow: true), toggle])
        XCTAssertEqual(fitting(row, width: 390).width, 390, accuracy: 0.5)
    }

    func testAListWithCheckIsWiderThanWithout() {
        func list(_ check: Bool) -> DashboardNode {
            DashboardNode(type: "list", children: [DashboardNode(type: "item", text: "First", check: check ? DashboardItemCheck(checked: false, action: "k") : nil)])
        }
        let with = UIHostingController(rootView: DashboardNodeView(node: list(true)) { _ in }.fixedSize()).sizeThatFits(in: CGSize(width: 390, height: 800))
        let without = UIHostingController(rootView: DashboardNodeView(node: list(false)) { _ in }.fixedSize()).sizeThatFits(in: CGSize(width: 390, height: 800))
        XCTAssertGreaterThan(with.width, without.width + 16)
    }
}
