import SwiftUI
import XCTest
@testable import IronPetKit

/// Offscreen renders of the tooltip views. No window opens, so these run while the display is in use.
@MainActor
final class DashboardTooltipRenderTests: XCTestCase {
    private struct Pixels {
        let width: Int, height: Int
        let data: [UInt8]
        func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let i = (y * width + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
    }

    private func pixels<V: View>(_ view: V) throws -> Pixels {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Pixels(width: image.width, height: image.height, data: data)
    }

    private func plot(highlight: Int?, bars: Bool = true) -> some View {
        DashboardChartPlot(points: [3, 3, 3], bars: bars, highlight: highlight)
            .foregroundStyle(Color.blue)
            .frame(width: 120, height: 60)
            .background(Color.white)
    }

    // S1
    func testHighlightedBarStaysAtFullToneWhileTheOthersDim() throws {
        let plain = try pixels(plot(highlight: nil))
        let lit = try pixels(plot(highlight: 1))
        // The middle of bar 0, bar 1 and bar 2 (each slot is 40 wide).
        let bar0 = (20, 40), bar1 = (60, 40), bar2 = (100, 40)
        XCTAssertNotEqual(lit.rgb(bar0.0, bar0.1).r, plain.rgb(bar0.0, bar0.1).r, "bar 0 dims")
        XCTAssertNotEqual(lit.rgb(bar2.0, bar2.1).r, plain.rgb(bar2.0, bar2.1).r, "bar 2 dims")
        XCTAssertEqual(lit.rgb(bar1.0, bar1.1).r, plain.rgb(bar1.0, bar1.1).r, "bar 1 keeps its tone")
        XCTAssertGreaterThan(lit.rgb(bar0.0, bar0.1).r, lit.rgb(bar1.0, bar1.1).r, "a dimmed bar is lighter on white")
    }

    func testAnOutOfRangeHighlightChangesNothing() throws {
        let plain = try pixels(plot(highlight: nil))
        let lit = try pixels(plot(highlight: 9))
        XCTAssertEqual(plain.data, lit.data)
    }

    func testALineGetsADotOnTheHoveredPoint() throws {
        let plain = try pixels(plot(highlight: nil, bars: false))
        let lit = try pixels(plot(highlight: 1, bars: false))
        XCTAssertNotEqual(plain.data, lit.data)
    }

    // S3
    private func tooltip(_ scheme: ColorScheme) throws -> Pixels {
        let node = DashboardNode(type: "row", children: [
            DashboardNode(type: "image", tone: "info", symbol: "dollarsign.circle"),
            DashboardNode(type: "text", text: "$629", tone: "good"),
        ])
        return try pixels(DashboardTooltipContent(node: node, onAction: { _ in }).environment(\.colorScheme, scheme))
    }

    func testTooltipDrawsToneColoursInLightAndDark() throws {
        let light = try tooltip(.light), dark = try tooltip(.dark)
        for (name, shot) in [("light", light), ("dark", dark)] {
            var blue = 0, green = 0
            for y in 0..<shot.height {
                for x in 0..<shot.width {
                    let p = shot.rgb(x, y)
                    if p.b > p.r + 60 && p.b > p.g + 20 { blue += 1 }
                    if p.g > p.r + 60 && p.g > p.b + 60 { green += 1 }
                }
            }
            XCTAssertGreaterThan(blue, 10, "the info symbol is blue in \(name)")
            XCTAssertGreaterThan(green, 10, "the good text is green in \(name)")
        }
        let a = light.rgb(1, 1), b = dark.rgb(1, 1)
        XCTAssertNotEqual(a.r, b.r, "the background follows the colour scheme")
        XCTAssertGreaterThan(a.r, b.r)
    }

    func testNestedTooltipsAreNotDrawnInsideATooltip() throws {
        let inner = DashboardNode(type: "text", text: "inner")
        let node = DashboardNode(type: "column", children: [DashboardNode(type: "text", text: "outer", tooltip: inner)])
        XCTAssertNoThrow(try pixels(DashboardTooltipContent(node: node, onAction: { _ in })))
    }
}
