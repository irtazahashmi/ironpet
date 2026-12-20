import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// The chart tooltips arrive in the node's `tooltips`, and the tooltip content draws on the phone as it does on the Mac.
@MainActor
final class DashboardTooltipViewTests: XCTestCase {
    private let json = """
    {"type":"chart","chart":"bar","points":[3,5,2],"labels":["Mon","Tue","Wed"],
     "tooltips":[null,{"type":"column","children":[{"type":"image","symbol":"dollarsign.circle","tone":"info"},{"type":"text","text":"$629","tone":"good"}]},null],
     "tooltip":{"type":"text","text":"Cost"}}
    """

    func testChartNodeDecodesItsTooltips() throws {
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(json.utf8))
        XCTAssertEqual(node.tooltips?.count, 3)
        XCTAssertNil(node.tooltips?[0])
        XCTAssertEqual(node.tooltips?[1]?.children?.count, 2)
        XCTAssertEqual(node.tooltip?.node.text, "Cost")
    }

    func testTheIndexUnderAFingerPicksTheBar() {
        XCTAssertEqual(DashboardTooltip.index(atX: 150, width: 300, count: 3, bars: true), 1)
        XCTAssertNil(DashboardTooltip.index(atX: 301, width: 300, count: 3, bars: true))
    }

    func testTooltipContentDrawsAsABlueSymbolAndGreenText() throws {
        let node = try XCTUnwrap(JSONDecoder().decode(DashboardNode.self, from: Data(json.utf8)).tooltips?[1])
        let renderer = ImageRenderer(content: DashboardTooltipContent(node: node) { _ in }.environment(\.colorScheme, .light))
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.uiImage?.cgImage)
        let width = cgImage.width, height = cgImage.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var blue = 0, green = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            let r = Int(data[i]), g = Int(data[i + 1]), b = Int(data[i + 2])
            if b > r + 60 && b > g + 20 { blue += 1 }
            if g > r + 60 && g > b + 60 { green += 1 }
        }
        XCTAssertGreaterThan(blue, 10, "the info symbol")
        XCTAssertGreaterThan(green, 10, "the good text")
    }
}
