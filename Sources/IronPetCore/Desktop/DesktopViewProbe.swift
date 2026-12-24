import Foundation

/// What a scroll would change, read at three points on the centre line of a scroll area (25%, 50% and 75%), and the rule that tells
/// whether two reads differ because the view moved. Roles, names and frames only, never a value.
package struct DesktopViewProbe {
    package struct Point {
        /// Role, name and frame as text. "none" when no element sits under the point.
        package var signature: String
        /// The element under the point. Read again after the scroll to see whether it moved.
        package var element: DesktopElement?
        package var frame: DesktopRect?

        package init(signature: String, element: DesktopElement?, frame: DesktopRect?) {
            self.signature = signature
            self.element = element
            self.frame = frame
        }
    }

    package var points: [Point]
    /// The scroll bar position in ten-thousandths, when the area has one.
    package var bar: Int?

    package init(points: [Point], bar: Int?) {
        self.points = points
        self.bar = bar
    }

    /// Points that must change for the view to count as moved. One point is not enough: the wheel goes to the 50% point, and a preview
    /// that starts under the pointer (a video tile on hover) changes only that element.
    package static let pointsNeeded = 2
    /// How far an element's own frame must shift along the scroll axis to count as moved, in points.
    package static let shiftNeeded = 1.0

    /// Moved when the bar position differs, or when at least `pointsNeeded` points changed. A point changed when its signature differs,
    /// or when its old element still has a frame (`frameNow`) that shifted along the scroll axis by `shiftNeeded` or more.
    package static func moved(from before: DesktopViewProbe, to now: DesktopViewProbe, horizontal: Bool, frameNow: (DesktopElement) -> DesktopRect?) -> Bool {
        if before.bar != now.bar { return true }
        guard before.points.count == now.points.count else { return true }
        var changed = 0
        for (old, new) in zip(before.points, now.points) {
            if old.signature != new.signature { changed += 1; continue }
            guard let element = old.element, let was = old.frame, let current = frameNow(element) else { continue }
            let shift = horizontal ? current.x - was.x : current.y - was.y
            if abs(shift) >= shiftNeeded { changed += 1 }
        }
        return changed >= pointsNeeded
    }
}
