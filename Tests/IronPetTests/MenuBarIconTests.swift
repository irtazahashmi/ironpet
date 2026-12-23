import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class MenuBarIconTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAtlas() throws -> Atlas {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1536, pixelsHigh: 2704, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        // Fill a centered shape in the (0, 0) idle cell so opaqueBounds finds a non-empty silhouette.
        for y in 40..<168 {
            for x in 40..<152 {
                rep.setColor(NSColor(deviceRed: 0.2, green: 0.6, blue: 0.9, alpha: 1), atX: x, y: y)
            }
        }
        let url = root.appendingPathComponent("pet.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return try XCTUnwrap(Atlas.load(url))
    }

    func testRenderProducesTemplateImageAtMenuBarPointSize() throws {
        let atlas = try makeAtlas()
        let idle = MenuBarIcon.render(atlas, activity: .idle)
        XCTAssertNotNil(idle)
        XCTAssertEqual(idle?.isTemplate, true)
        XCTAssertEqual(idle?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))

        let working = MenuBarIcon.render(atlas, activity: .working)
        XCTAssertNotNil(working)
        XCTAssertEqual(working?.isTemplate, true)
        XCTAssertEqual(working?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))
    }

    func testIndicatorDotChangesRenderedPixelsForActiveStates() throws {
        let atlas = try makeAtlas()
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
