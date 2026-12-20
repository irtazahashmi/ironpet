import Foundation

/// The part of a refused window that shows. A window behind another one is painted over only where it is visible, so a password
/// manager hiding behind Calendar does not blank Calendar.
package enum DesktopVisibleArea {
    /// The frame minus the frames of every window in front of it, as a list of rects. Nothing visible gives an empty list.
    package static func visible(of frame: DesktopRect, above covers: [DesktopRect]) -> [DesktopRect] {
        var pieces = [frame]
        for cover in covers {
            var next: [DesktopRect] = []
            for piece in pieces { next.append(contentsOf: subtract(cover, from: piece)) }
            pieces = next
            if pieces.isEmpty { break }
        }
        return pieces
    }

    /// Whether a window in front counts as hiding what is behind it. A normal window (layer 0) does. A window on another layer is a
    /// menu, a popover or a click-through overlay of some app, and a wrong "covered" would leave a private window showing, so it is
    /// not counted: a blank too many is the safe side. A desktop picture (a negative layer) is behind everything.
    package static func counts(layer: Int?) -> Bool { layer == nil || layer == 0 }

    private static let minimum = 1.0

    private static func subtract(_ cover: DesktopRect, from piece: DesktopRect) -> [DesktopRect] {
        let left = max(piece.x, cover.x), right = min(piece.x + piece.width, cover.x + cover.width)
        let top = max(piece.y, cover.y), bottom = min(piece.y + piece.height, cover.y + cover.height)
        guard left < right, top < bottom else { return [piece] }
        var rest: [DesktopRect] = []
        // Above and below the overlap across the whole width, then left and right of it within the overlap's rows.
        if top - piece.y >= minimum { rest.append(DesktopRect(x: piece.x, y: piece.y, width: piece.width, height: top - piece.y)) }
        if piece.y + piece.height - bottom >= minimum { rest.append(DesktopRect(x: piece.x, y: bottom, width: piece.width, height: piece.y + piece.height - bottom)) }
        if left - piece.x >= minimum { rest.append(DesktopRect(x: piece.x, y: top, width: left - piece.x, height: bottom - top)) }
        if piece.x + piece.width - right >= minimum { rest.append(DesktopRect(x: right, y: top, width: piece.x + piece.width - right, height: bottom - top)) }
        return rest
    }
}
