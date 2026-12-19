import Foundation

/// One capture of a part of a display at the display's own resolution, kept as raw pixels so two of them can be compared. `rect` is the
/// part in global points, `pixels` is `width` x `height` pixels of 4 bytes (red, green, blue, unused), row 0 at the top. Nothing in it is
/// ever shown to the model or saved: it is only compared.
package struct DesktopCrop: Equatable {
    package var rect: DesktopRect
    package var width: Int
    package var height: Int
    package var pixels: [UInt8]
    /// When the capture was taken, on the wall clock.
    package var capturedAt: Date

    package init(rect: DesktopRect, width: Int, height: Int, pixels: [UInt8], capturedAt: Date) {
        self.rect = rect
        self.width = width
        self.height = height
        self.pixels = pixels
        self.capturedAt = capturedAt
    }

    /// A crop of one flat colour, for tests and for a blank comparison.
    package init(rect: DesktopRect, width: Int, height: Int, grey: UInt8, capturedAt: Date) {
        self.init(rect: rect, width: width, height: height, pixels: [UInt8](repeating: grey, count: max(0, width * height * 4)), capturedAt: capturedAt)
    }

    /// Whether the buffer holds the pixels its size says.
    package var isValid: Bool { width > 0 && height > 0 && pixels.count >= width * height * 4 }
}
