import Foundation

/// The flame's own resting spot (part AR, S423, S424, S431). He drags the flame somewhere and that spot is where it starts and where it
/// returns to after a task. It is stored as a display and fractions of that display's visible frame, so it survives a resolution change
/// and a display that comes and goes.
package struct DesktopFlameHome: Codable, Equatable {
    /// The display's UUID (`CGDisplayCreateUUIDFromDisplayID` on the Mac).
    package var displayID: String
    /// The flame's centre as a fraction of the display's visible frame, from its left and from its bottom.
    package var x: Double
    package var y: Double

    package init(displayID: String, x: Double, y: Double) {
        self.displayID = displayID
        self.x = x
        self.y = y
    }

    /// A display as the resolver sees it: its UUID, its visible frame in AppKit coordinates and whether it is the main display.
    package struct Display: Equatable {
        package var id: String
        package var visible: DesktopRect
        package var isMain: Bool

        package init(id: String, visible: DesktopRect, isMain: Bool) {
            self.id = id
            self.visible = visible
            self.isMain = isMain
        }
    }

    /// The spot for a flame dropped at `point`: the display it is on (else the nearest one) and its fractions there.
    package static func make(point: DesktopPoint, displays: [Display]) -> DesktopFlameHome? {
        guard !displays.isEmpty else { return nil }
        let display = displays.first { $0.visible.contains(point) } ?? displays.min { distance($0, point) < distance($1, point) }!
        let v = display.visible
        guard v.width > 0, v.height > 0 else { return nil }
        func unit(_ value: Double) -> Double { min(max(value, 0), 1) }
        return DesktopFlameHome(displayID: display.id, x: unit((point.x - v.x) / v.width), y: unit((point.y - v.y) / v.height))
    }

    /// The spot in global points. Its display, else the main display (else the first one), at the same fractions, always inside the
    /// visible frame with room for the label.
    package func resolve(displays: [Display]) -> DesktopPoint? {
        guard let display = displays.first(where: { $0.id == displayID }) ?? displays.first(where: { $0.isMain }) ?? displays.first else { return nil }
        let v = display.visible
        let point = DesktopPoint(x: v.x + x * v.width, y: v.y + y * v.height)
        return DesktopFlamePosition.clamp(point, in: v)
    }

    private static func distance(_ display: Display, _ point: DesktopPoint) -> Double {
        let dx = display.visible.x + display.visible.width / 2 - point.x, dy = display.visible.y + display.visible.height / 2 - point.y
        return dx * dx + dy * dy
    }

    /// The Helper log line for a new spot (S430). `display` counts from 1.
    package static func movedLine(display: Int, point: DesktopPoint) -> String {
        "Flame moved to a new resting spot: display \(display), x \(Int(point.x.rounded())), y \(Int(point.y.rounded()))"
    }

    package static let resetLine = "Flame resting spot reset to beside the pet"
}
