import Foundation

/// One drag of the flame (part AR, S427). Under `threshold` points of movement before the mouse-up it is a click, and the x keeps
/// working as it does today. From `threshold` on it is a drag: the flame follows the pointer by the distance it moved, and the mouse-up
/// ends it where the flame is. A mouse-down on the x is never a drag. All points are in AppKit screen coordinates.
package struct DesktopFlameDrag: Equatable {
    package static let threshold = 4.0

    package enum Outcome: Equatable {
        case click
        case drag(DesktopPoint)
    }

    private let pointer: DesktopPoint
    private let flame: DesktopPoint
    private let onClose: Bool
    private var current: DesktopPoint?

    /// `pointer` is where the mouse went down, `flame` the flame's centre then, `onClose` whether the mouse went down on the x.
    package init(pointer: DesktopPoint, flame: DesktopPoint, onClose: Bool) {
        self.pointer = pointer
        self.flame = flame
        self.onClose = onClose
    }

    package var isDragging: Bool { current != nil }

    /// The pointer moved. Returns where the flame goes once this is a drag, else nil.
    package mutating func move(to point: DesktopPoint) -> DesktopPoint? {
        guard !onClose else { return nil }
        let dx = point.x - pointer.x, dy = point.y - pointer.y
        if current == nil, (dx * dx + dy * dy).squareRoot() < Self.threshold { return nil }
        let next = DesktopPoint(x: flame.x + dx, y: flame.y + dy)
        current = next
        return next
    }

    /// The mouse went up.
    package func end() -> Outcome {
        current.map(Outcome.drag) ?? .click
    }
}
