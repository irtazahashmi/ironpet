import Foundation

/// A raw RGBA picture of one window, 8 bits per channel, rows top to bottom with no padding.
package struct RGBAPixels {
    package init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    package var width: Int
    package var height: Int
    package var bytes: [UInt8]

    func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int)? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let i = (y * width + x) * 4
        guard i + 2 < bytes.count else { return nil }
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }
}

/// Finds the participant tile that Zoom's gallery view outlines in green while its person talks.
///
/// Accessibility does not mark the talking tile, but Zoom draws a frame 1 to 4 pixels wide just inside the tile's edges. The detector
/// reads a few hundred pixels along each tile's edges and nothing else, so no part of a face or a shared screen is looked at.
package enum SpeakerFrameDetector {
    /// Distance in points between two samples along an edge.
    static let step = 20.0
    /// The frame lies within this many points of the edge. A position counts when any pixel from the edge to this depth is green.
    static let frameDepth = 4
    /// A pixel this many points inside the edge must not be green, so a green picture that fills the tile is not a frame.
    static let interiorDepth = 8
    /// The share of sample positions that must show the frame. A rounded corner or a name label may hide some.
    static let required = 0.8

    static func isGreen(_ c: (r: Int, g: Int, b: Int)) -> Bool { c.g > 150 && c.g > c.r + 40 && c.g > c.b + 40 }

    /// The name of the one tile with a green frame, or nil when no tile or more than one tile has it.
    /// `window` is the window's rectangle in screen points and each tile's frame is in the same space. The picture may have more
    /// pixels than the window has points (Retina), so the scale is taken from the picture's width.
    package static func framedTile(in pixels: RGBAPixels, window: CallFrame, tiles: [CallTile]) -> String? {
        guard window.width > 0, window.height > 0, pixels.width > 0, pixels.height > 0 else { return nil }
        let scale = Double(pixels.width) / window.width
        // A picture that does not have the window's shape would put tiles at the wrong pixels.
        guard abs(Double(pixels.height) / window.height - scale) <= 0.02 * scale else { return nil }
        let framed = tiles.filter { isFramed($0.frame, in: pixels, window: window, scale: scale) }
        return framed.count == 1 ? framed[0].name : nil
    }

    private static func isFramed(_ frame: CallFrame, in pixels: RGBAPixels, window: CallFrame, scale: Double) -> Bool {
        let left = (frame.x - window.x) * scale, top = (frame.y - window.y) * scale
        let width = frame.width * scale, height = frame.height * scale
        let depth = interiorDepth
        // The tile must be wider than 32 points, so the inner samples of opposite edges cannot meet.
        guard width > 32 * scale, height > 32 * scale,
              left >= 0, top >= 0, left + width <= Double(pixels.width) + 1, top + height <= Double(pixels.height) + 1 else { return false }
        var total = 0, hits = 0
        func offset(_ points: Int) -> Int { Int((Double(points) * scale).rounded()) }
        /// One sample position: green somewhere in the frame band (`edge` takes a distance in pixels), and not green `interiorDepth` inside.
        func test(edge: (Int) -> (x: Int, y: Int), inner: (x: Int, y: Int)) {
            total += 1
            let band = (0...offset(frameDepth)).contains { d in
                let p = edge(d)
                return pixels.rgb(p.x, p.y).map(isGreen) ?? false
            }
            guard band, let c = pixels.rgb(inner.x, inner.y), !isGreen(c) else { return }
            hits += 1
        }
        let inset = offset(20)
        let x0 = Int(left.rounded()), y0 = Int(top.rounded())
        let right = Int((left + width).rounded()) - 1, bottom = Int((top + height).rounded()) - 1
        let stride = max(1, offset(Int(step)))
        for x in Swift.stride(from: x0 + inset, to: right - inset, by: stride) {
            test(edge: { (x, y0 + $0) }, inner: (x, y0 + offset(depth)))
            test(edge: { (x, bottom - $0) }, inner: (x, bottom - offset(depth)))
        }
        for y in Swift.stride(from: y0 + inset, to: bottom - inset, by: stride) {
            test(edge: { (x0 + $0, y) }, inner: (x0 + offset(depth), y))
            test(edge: { (right - $0, y) }, inner: (right - offset(depth), y))
        }
        return total > 0 && Double(hits) / Double(total) >= required
    }
}

/// Whether ironpet may look at a window's pixels. The real source asks the system without prompting.
package protocol ScreenRecordingPermission {
    var isGranted: Bool { get }
}

/// Decides, once per roster read, whether to take a picture of the call window. No picture is taken without the permission,
/// outside a recording, in speaker view (the large tile already names the speaker) or when the window's rectangle is unknown.
package struct SpeakerFrameGate {
    package init(permission: ScreenRecordingPermission) { self.permission = permission }

    let permission: ScreenRecordingPermission

    package func shouldCapture(recording: Bool, roster: CallRoster) -> Bool {
        recording && permission.isGranted && roster.windowFrame != nil && !roster.isSpeakerView && roster.tiles.count >= 2
    }
}
