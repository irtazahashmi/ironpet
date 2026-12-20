import SwiftUI
import UIKit
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A list whose items have actions looks, while closed, exactly like the same list without them (#1125).
@MainActor
final class DashboardSwipeRowTests: XCTestCase {
    private func list(withActions: Bool) -> DashboardNode {
        let items = (1...4).map { n in
            DashboardNode(
                type: "item", text: "Item \(n)", badge: "Draft", symbol: "doc.text",
                actions: withActions ? [DashboardItemAction(label: "Done", symbol: "checkmark.circle", action: "done-\(n)")] : nil)
        }
        return DashboardNode(type: "list", children: items)
    }

    private func pixels(_ node: DashboardNode, _ scheme: ColorScheme) throws -> (size: CGSize, bytes: [UInt8], image: UIImage) {
        let view = DashboardNodeView(node: node) { _ in }
            .frame(width: 320, alignment: .leading)
            .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        let cg = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return (CGSize(width: cg.width, height: cg.height), bytes, image)
    }

    private func save(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SWIPE_ROW_PNG_DIR"], let data = image.pngData() {
            try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    func testAClosedListWithActionsDrawsLikeOneWithout() throws {
        for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let plain = try pixels(list(withActions: false), scheme)
            let actions = try pixels(list(withActions: true), scheme)
            save(plain.image, "\(name)-without-actions")
            save(actions.image, "\(name)-with-actions")
            XCTAssertEqual(actions.size, plain.size, name)
            XCTAssertTrue(actions.bytes == plain.bytes, "the closed list with actions draws different pixels in \(name)")
        }
    }
}
