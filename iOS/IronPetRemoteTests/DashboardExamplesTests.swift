import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// The Inbox and Alerts examples in the dashboards docs, drawn on the phone with the same `DashboardNodeView` as on the Mac. The trees are
/// the files in `Tests/DashboardExampleFixtures`, which `Tests/IronPetCoreTests/DashboardExamplesTests.swift` writes from the real scripts
/// and fails on when they differ. A change to an example shows up in both places.
@MainActor
final class DashboardExamplesTests: XCTestCase {
    private func tree(_ name: String) throws -> DashboardNode {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json", subdirectory: "DashboardExampleFixtures"), "no fixture \(name)")
        return try JSONDecoder().decode(DashboardNode.self, from: Data(contentsOf: url))
    }

    private func height(of node: DashboardNode) -> CGFloat {
        ImageRenderer(content: DashboardNodeView(node: node) { _ in }.frame(width: 320, alignment: .leading)).uiImage?.size.height ?? .zero
    }

    private func types(_ node: DashboardNode) -> Set<String> {
        Set([node.type]).union((node.children ?? []).flatMap(types))
    }

    func testEveryTreeDrawsOnThePhone() throws {
        for name in ["inbox-list", "inbox-detail", "inbox-edit", "alerts-list", "alerts-detail"] {
            XCTAssertGreaterThan(height(of: try tree(name)), 60, name)
        }
    }

    func testTheListsCarryTheComponentsTheFlowsNeed() throws {
        XCTAssertTrue(types(try tree("inbox-list")).isSuperset(of: ["search", "picker", "button", "list", "item"]))
        XCTAssertTrue(types(try tree("alerts-list")).isSuperset(of: ["search", "picker", "button", "list", "item"]))
        XCTAssertTrue(types(try tree("inbox-detail")).isSuperset(of: ["button", "card", "markdown"]))
    }

    func testTheEditSheetAddsNoContentToThePage() throws {
        XCTAssertTrue(types(try tree("inbox-edit")).isSuperset(of: ["sheet", "textfield"]))
        // A sheet draws nothing in the page. The column still puts its 12 pt of spacing before it, which is not what a flex container
        // does for an out-of-flow child (#874), so allow that gap and nothing more.
        XCTAssertLessThanOrEqual(height(of: try tree("inbox-edit")), height(of: try tree("inbox-detail")) + 12 + 1)
    }
}
