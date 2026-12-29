import CoreGraphics
import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// S60: the grey print of a picture. It builds no window, so it runs on CI.
final class DesktopPixelPrintTests: XCTestCase {
    private func image(width: Int, height: Int, white: (Int, Int) -> Bool) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height)
        // Memory row 0 is the top of the picture.
        for y in 0..<height { for x in 0..<width where white(x, y) { bytes[y * width + x] = 255 } }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                                     decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    func testTheLeftHalfBlackAndTheRightHalfWhite() throws {
        let print = LiveDesktopAX.pixelGrid(from: try image(width: 64, height: 32) { x, _ in x >= 32 })
        XCTAssertEqual(print.width, 32)
        XCTAssertEqual(print.height, 32)
        XCTAssertEqual(print.cells.count, 1024)
        for row in 0..<32 {
            for column in 0..<16 { XCTAssertLessThanOrEqual(print.cells[row * 32 + column], 8, "\(column),\(row)") }
            for column in 16..<32 { XCTAssertGreaterThanOrEqual(print.cells[row * 32 + column], 247, "\(column),\(row)") }
        }
    }

    func testRowZeroIsTheTopOfThePicture() throws {
        let print = LiveDesktopAX.pixelGrid(from: try image(width: 32, height: 64) { _, y in y < 32 })
        XCTAssertGreaterThanOrEqual(print.cells[0], 247, "the top row is white")
        XCTAssertLessThanOrEqual(print.cells[31 * 32], 8, "the bottom row is black")
    }
}
