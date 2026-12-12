import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A button with a tone is drawn in that tone's colour, the same view the Mac draws.
@MainActor
final class DashboardButtonToneTests: XCTestCase {
    /// The most saturated pixel of a button's render: grey for no tone, the tone's hue otherwise.
    private func dominantHue(tone: String?) -> (hue: CGFloat, saturation: CGFloat)? {
        let node = DashboardNode(type: "button", label: "Go", tone: tone, action: "a")
        let renderer = ImageRenderer(content: DashboardNodeView(node: node) { _ in }.padding(8).background(Color.white))
        renderer.scale = 1
        guard let image = renderer.uiImage, let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = cgImage.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var best: (hue: CGFloat, saturation: CGFloat) = (0, 0)
        for i in stride(from: 0, to: data.count, by: 4) {
            var hue: CGFloat = 0, saturation: CGFloat = 0
            UIColor(red: CGFloat(data[i]) / 255, green: CGFloat(data[i + 1]) / 255, blue: CGFloat(data[i + 2]) / 255, alpha: 1)
                .getHue(&hue, saturation: &saturation, brightness: nil, alpha: nil)
            if saturation > best.saturation { best = (hue, saturation) }
        }
        return best
    }

    func testEachToneDrawsItsColour() throws {
        for (tone, hue) in [("good", 0.33), ("warn", 0.08), ("bad", 0.0), ("info", 0.6)] {
            let result = try XCTUnwrap(dominantHue(tone: tone), tone)
            XCTAssertGreaterThan(result.saturation, 0.5, tone)
            let distance = min(abs(result.hue - hue), 1 - abs(result.hue - hue))
            XCTAssertLessThan(distance, 0.08, "\(tone) hue \(result.hue)")
        }
    }

    /// Attaches a render of the four toned buttons and an untoned one, for a person to compare. An untoned bordered button takes the app's
    /// accent colour on iOS, so there is no stable pixel to assert for it. The assertion only checks that the row rendered.
    func testTonedAndPlainButtonsRender() throws {
        let node = DashboardNode(type: "row", children: ["good", "warn", "bad", "info"].map {
            DashboardNode(type: "button", label: $0, tone: $0, action: "a")
        } + [DashboardNode(type: "button", label: "plain", action: "a")])
        let renderer = ImageRenderer(content: DashboardNodeView(node: node) { _ in }.padding(8).background(Color.white))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        let attachment = XCTAttachment(image: image)
        attachment.name = "toned-buttons"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(image.size.width, 100)
    }
}
