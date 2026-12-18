import Foundation

/// Which side of the pet the desktop helper rests on.
package enum DesktopHelperSide: String, Sendable {
    case left, right
}

/// Where the helper rests: its side, its 40 x 40 frame and the frame's centre, in AppKit screen coordinates (origin bottom left).
package struct DesktopHelperSpot: Equatable {
    package var side: DesktopHelperSide
    package var frame: DesktopRect
    package var centerX: Double
    package var centerY: Double

    package init(side: DesktopHelperSide, frame: DesktopRect) {
        self.side = side
        self.frame = frame
        centerX = frame.x + frame.width / 2
        centerY = frame.y + frame.height / 2
    }
}

/// The helper rests on the side of the pet that faces the middle of the display the pet is on, and stays on that display.
package enum DesktopHelperPlacement {
    package static let size = 40.0
    /// How far the helper's centre sits outside the pet's edge.
    package static let gap = 4.0
    /// How far the helper's centre sits above the pet's bottom.
    package static let lift = 18.0
    /// The distance the frame keeps from the display's visible frame.
    package static let margin = 4.0
    /// How far past the middle the pet has to go before the helper changes sides.
    package static let hysteresis = 24.0

    package static func place(pet: DesktopRect, screens: [DesktopRect], current: DesktopHelperSide?) -> DesktopHelperSpot {
        let screen = screen(for: pet, in: screens)
        var side = DesktopHelperSide.right
        let petMid = pet.x + pet.width / 2
        if let screen {
            let middle = screen.x + screen.width / 2
            switch current {
            case .left?: side = petMid < middle - hysteresis ? .right : .left
            case .right?: side = petMid > middle + hysteresis ? .left : .right
            case nil: side = petMid >= middle ? .left : .right
            }
        } else if let current {
            side = current
        }
        let centerX = side == .right ? pet.x + pet.width + gap : pet.x - gap
        let centerY = pet.y + lift
        var x = centerX - size / 2
        var y = centerY - size / 2
        if let screen {
            // The flame (28 pt high, centred in the frame) keeps `DesktopStatusPlacement.labelRoom` above the bottom edge, so the label
            // fits under it without a vertical clamp.
            let flameHalf = 14.0
            // On a display too short for that, the frame still fits inside the display.
            let minX = screen.x + margin
            let room = screen.y + DesktopStatusPlacement.labelRoom + flameHalf - size / 2
            let minY = max(screen.y + margin, min(room, screen.y + screen.height - margin - size))
            x = min(max(x, minX), max(screen.x + screen.width - margin - size, minX))
            y = min(max(y, minY), max(screen.y + screen.height - margin - size, minY))
        }
        return DesktopHelperSpot(side: side, frame: DesktopRect(x: x, y: y, width: size, height: size))
    }

    /// The display the pet overlaps most, else the one whose centre is nearest the pet's centre.
    private static func screen(for pet: DesktopRect, in screens: [DesktopRect]) -> DesktopRect? {
        guard let best = screens.max(by: { DesktopCardPlacement.overlap($0, pet) < DesktopCardPlacement.overlap($1, pet) }) else { return nil }
        if DesktopCardPlacement.overlap(best, pet) > 0 { return best }
        let px = pet.x + pet.width / 2, py = pet.y + pet.height / 2
        func distance(_ s: DesktopRect) -> Double {
            let dx = s.x + s.width / 2 - px, dy = s.y + s.height / 2 - py
            return dx * dx + dy * dy
        }
        return screens.min { distance($0) < distance($1) }
    }
}
