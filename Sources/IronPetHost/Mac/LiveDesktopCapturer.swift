import AppKit
import CoreGraphics
import IronPetCore

/// Takes the pictures of the `capture` tool with ScreenCaptureKit. A window is its own picture, so another window on top never shows in
/// it. A display is pictured without ironpet's own windows (`ScreenOCR.screenshot(ofDisplay:)` leaves them out).
package final class LiveDesktopCapturer: DesktopCapturer {
    package init() {}
    package func captureWindow(id: UInt32, pid: Int32, plan: DesktopCapturePlan) -> DesktopCapturedImage? {
        guard let image = ScreenOCR.screenshot(ofWindow: CGWindowID(id), ownedBy: pid) else { return nil }
        return DesktopImageCrop.make(image, plan: plan)
    }

    package func captureDisplay(id: UInt32, plan: DesktopCapturePlan) -> DesktopCapturedImage? {
        guard let image = ScreenOCR.screenshot(ofDisplay: CGDirectDisplayID(id)) else { return nil }
        return DesktopImageCrop.make(image, plan: plan)
    }
}

/// Cuts a picture to a plan, paints the blanking rectangles black, and encodes the full picture and its small copy.
package enum DesktopImageCrop {
    package static func make(_ image: CGImage, plan: DesktopCapturePlan) -> DesktopCapturedImage? {
        guard let area = DesktopCaptureGeometry.pixels(of: plan.crop, in: plan.frame, imageWidth: image.width, imageHeight: image.height),
              let cut = image.cropping(to: CGRect(x: area.x, y: area.y, width: area.width, height: area.height)) else { return nil }
        let size = DesktopCaptureGeometry.fitted(width: cut.width, height: cut.height, longEdge: DesktopCaptureGeometry.maxLongEdge)
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cut, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in plan.blanking {
            // Pixels of the cut picture from its top-left corner. The bitmap counts up from its bottom-left corner.
            guard let black = DesktopCaptureGeometry.pixels(of: rect, in: plan.crop, imageWidth: size.width, imageHeight: size.height) else { continue }
            // The crop origin is rounded down to a whole pixel, so the rectangle can sit up to 2 px off. Grow it so no edge of a field shows.
            let pad = 2
            let x = max(0, black.x - pad), top = max(0, black.y - pad)
            let width = min(size.width, black.x + black.width + pad) - x, height = min(size.height, black.y + black.height + pad) - top
            context.fill(CGRect(x: x, y: size.height - top - height, width: width, height: height))
        }
        guard let full = context.makeImage(), let png = encode(full) else { return nil }
        let small = LiveDesktopAX.scaled(full, longEdge: DesktopCaptureGeometry.previewLongEdge)
        guard let preview = encode(small) else { return nil }
        return DesktopCapturedImage(png: png, preview: preview, pixelWidth: full.width, pixelHeight: full.height)
    }

    private static func encode(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
