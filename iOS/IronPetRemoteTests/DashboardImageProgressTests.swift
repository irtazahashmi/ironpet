import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// The phone draws `image` and `progress` nodes with the same view as the Mac. A local `path` is a file on the Mac, so the phone shows the alt text.
@MainActor
final class DashboardImageProgressTests: XCTestCase {
    private func size(of child: DashboardNode) -> CGSize {
        let node = DashboardNode(type: "column", children: [child])
        let renderer = ImageRenderer(content: DashboardNodeView(node: node) { _ in }.frame(width: 320, alignment: .leading))
        return renderer.uiImage?.size ?? .zero
    }

    func testAnImageWithALocalPathShowsItsAltText() {
        XCTAssertGreaterThan(size(of: DashboardNode(type: "image", text: "Build graph", path: "graph.png")).height, 8)
    }

    func testAnImageWithNeitherAddressNorPathAndNoAltDrawsNothing() {
        XCTAssertEqual(size(of: DashboardNode(type: "image")).height, 0, accuracy: 1)
    }

    func testBothFormsOfProgressDraw() {
        XCTAssertGreaterThan(size(of: DashboardNode(type: "progress", fraction: 0.4)).height, 0)
        XCTAssertGreaterThan(size(of: DashboardNode(type: "progress")).height, 0)
    }

    func testANodeTypeAnOlderPhoneDoesNotKnowIsSkipped() {
        XCTAssertEqual(size(of: DashboardNode(type: "hologram")).height, 0, accuracy: 1)
    }
}
