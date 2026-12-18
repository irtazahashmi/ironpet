import Foundation

/// Where the flying flame sits while the helper moves the real pointer: beside the cursor, on the side that faces the middle of the
/// display the pointer is on, so it never covers the point being clicked. Global top-left coordinates, like the accessibility points.
package enum DesktopPointerCompanion {
    /// The flame's offset from the pointer: sideways, and down.
    package static let offsetX = 28.0
    package static let offsetY = 20.0
    /// How far the pointer may cross the display's middle before the flame changes side.
    package static let hysteresis = 24.0
    /// The flame stays this far inside the display's edge.
    package static let inset = 24.0
    /// With the flame above the pointer at the bottom edge: the label (under the flame) ends this far above the pointer's centre.
    package static let labelClear = 60.0
    /// The flame is never closer to the pointer than this.
    package static let minDistance = 16.0

    /// The tools that move the real pointer. For these the flame follows the pointer instead of flying to the element.
    package static let pointerTools: Set<String> = ["click", "click_at", "hover", "scroll", "drag"]

    package static func movesPointer(_ toolName: String) -> Bool { pointerTools.contains(toolName) }

    package struct Anchor: Equatable {
        package var point: DesktopPoint
        package var side: DesktopHelperSide
    }

    /// The anchor for `pointer`. `current` is the side the flame had, kept while the pointer is within `hysteresis` of the middle.
    package static func anchor(pointer: DesktopPoint, displays: [DesktopRect], current: DesktopHelperSide?) -> Anchor {
        let display = display(of: pointer, in: displays)
        let side = side(for: pointer, display: display, current: current)
        var point = place(pointer, display: display, side: side)
        if distance(point, pointer) < minDistance {
            // Squeezed against an edge: the other side is the one with room.
            let other: DesktopHelperSide = side == .right ? .left : .right
            let flipped = place(pointer, display: display, side: other)
            if distance(flipped, pointer) > distance(point, pointer) { point = flipped; return Anchor(point: point, side: other) }
        }
        return Anchor(point: point, side: side)
    }

    private static func display(of pointer: DesktopPoint, in displays: [DesktopRect]) -> DesktopRect? {
        if let hit = displays.first(where: { $0.contains(pointer) }) { return hit }
        return displays.min { distance($0.center, pointer) < distance($1.center, pointer) }
    }

    private static func side(for pointer: DesktopPoint, display: DesktopRect?, current: DesktopHelperSide?) -> DesktopHelperSide {
        guard let display else { return current ?? .right }
        let middle = display.x + display.width / 2
        if let current, abs(pointer.x - middle) < hysteresis { return current }
        // A pointer left of the middle puts the flame on its right, toward the middle.
        return pointer.x < middle ? .right : .left
    }

    private static func place(_ pointer: DesktopPoint, display: DesktopRect?, side: DesktopHelperSide) -> DesktopPoint {
        var point = DesktopPoint(x: pointer.x + (side == .right ? offsetX : -offsetX), y: pointer.y + offsetY)
        guard let display else { return point }
        let minX = display.x + inset, maxX = display.x + display.width - inset
        // Top-left coordinates: the bottom edge is the larger y. The flame (28 pt high) keeps the label's room above it.
        let minY = display.y + inset, maxY = display.y + display.height - max(inset, DesktopStatusPlacement.labelRoom + 14)
        if minX <= maxX { point.x = min(max(point.x, minX), maxX) }
        // Pushed up by the bottom edge, the flame would sit level with the pointer and its label under the cursor: it goes above the
        // pointer instead, far enough that the label ends above the cursor.
        if point.y > maxY { point.y = min(pointer.y - labelClear, maxY) }
        if minY <= maxY { point.y = min(max(point.y, minY), maxY) }
        return point
    }

    private static func distance(_ a: DesktopPoint, _ b: DesktopPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
}
