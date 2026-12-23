import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

final class MenuBarIconTests: XCTestCase {
    func testRenderProducesTemplateImageAtMenuBarPointSize() throws {
        let atlas = try XCTUnwrap(Atlas.loadDefault(sprite: nil))
        let idle = MenuBarIcon.render(atlas, activity: .idle)
        XCTAssertNotNil(idle)
        XCTAssertEqual(idle?.isTemplate, true)
        XCTAssertEqual(idle?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))

        let working = MenuBarIcon.render(atlas, activity: .working)
        XCTAssertNotNil(working)
        XCTAssertEqual(working?.isTemplate, true)
        XCTAssertEqual(working?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))
    }

    func testIndicatorDotAddsPixelsForActiveStates() throws {
        let atlas = try XCTUnwrap(Atlas.loadDefault(sprite: nil))
        let idle = try XCTUnwrap(MenuBarIcon.render(atlas, activity: .idle)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let attention = try XCTUnwrap(MenuBarIcon.render(atlas, activity: .needsAttention)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertNotEqual(alphaBytes(of: idle), alphaBytes(of: attention))
    }

    private func alphaBytes(of image: CGImage) -> [UInt8] {
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 3, to: buffer.count, by: 4).map { buffer[$0] }
    }
}
