import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A `markdown` node draws with the renderer the phone's chat uses, and an empty one draws nothing.
@MainActor
final class DashboardMarkdownTests: XCTestCase {
    private func size(of text: String) -> CGSize {
        let node = DashboardNode(type: "column", children: [DashboardNode(type: "markdown", text: text)])
        let view = DashboardNodeView(node: node) { _ in }
            .environment(\.dashboardMarkdown) { AnyView(MarkdownBody(text: $0)) }
            .frame(width: 320, alignment: .leading)
        let renderer = ImageRenderer(content: view)
        return renderer.uiImage?.size ?? .zero
    }

    func testMarkdownDrawsAndEmptyDrawsNothing() {
        let full = size(of: "# Notes\n- one\n- two\n\n`code`\n\n[site](https://ironpet.ai)")
        XCTAssertGreaterThan(full.height, 80)
        XCTAssertEqual(size(of: "").height, 0, accuracy: 1)
        XCTAssertEqual(size(of: "  \n ").height, 0, accuracy: 1)
    }
}
