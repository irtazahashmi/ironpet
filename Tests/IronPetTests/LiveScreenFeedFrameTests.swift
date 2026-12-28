import CoreImage
import CoreVideo
import ImageIO
import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// S265b: a stream frame is copied out of the pool and drawn opaque, so a buffer with alpha 0 cannot come out black.
final class LiveScreenFeedFrameTests: XCTestCase {
    private func buffer(alpha: UInt8) -> CVPixelBuffer {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &out)
        let buffer = out!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<48 {
            for column in 0..<64 {
                let at = row * stride + column * 4
                base[at] = 60; base[at + 1] = 160; base[at + 2] = 220; base[at + 3] = alpha
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func centreBrightness(of data: Data) -> Double? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: -Double(image.width) / 2, y: -Double(image.height) / 2, width: Double(image.width), height: Double(image.height)))
        guard let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / 3
    }

    func testACopyOfAFrameHoldsTheSamePixelsAndIsAnotherBuffer() throws {
        let original = buffer(alpha: 255)
        let copy = try XCTUnwrap(LiveScreenFeed.copy(of: original))
        XCTAssertFalse(copy === original)
        CVPixelBufferLockBaseAddress(copy, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(copy, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(copy)!.assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual([base[0], base[1], base[2], base[3]], [60, 160, 220, 255])
    }

    func testAFrameWithAlphaZeroDoesNotComeOutBlack() throws {
        let copy = try XCTUnwrap(LiveScreenFeed.copy(of: buffer(alpha: 0)))
        let image = try XCTUnwrap(CIContext().createCGImage(CIImage(cvPixelBuffer: copy), from: CGRect(x: 0, y: 0, width: 64, height: 48)))
        let data = try XCTUnwrap(LiveScreenFeed.jpeg(of: image, width: 64, height: 48, blanking: []))
        let brightness = try XCTUnwrap(centreBrightness(of: data))
        XCTAssertGreaterThan(brightness, 100, "the JPEG came out dark: \(brightness)")
    }

    func testTheBlankedRectsAreStillBlack() throws {
        let copy = try XCTUnwrap(LiveScreenFeed.copy(of: buffer(alpha: 255)))
        let image = try XCTUnwrap(CIContext().createCGImage(CIImage(cvPixelBuffer: copy), from: CGRect(x: 0, y: 0, width: 64, height: 48)))
        let data = try XCTUnwrap(LiveScreenFeed.jpeg(of: image, width: 64, height: 48, blanking: [DesktopRect(x: 0, y: 0, width: 64, height: 48)]))
        XCTAssertLessThan(try XCTUnwrap(centreBrightness(of: data)), 10)
    }
}
