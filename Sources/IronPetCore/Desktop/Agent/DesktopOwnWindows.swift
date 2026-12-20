import Foundation

/// What an ironpet window is to the helper. A person sees a window that covers part of the screen and does not click through it, so
/// the helper shows it as a covered area and hides it before acting under it. A window that never takes the mouse (the pet, the
/// flame's overlay, the avatar, the cards) is not in the way and stays out of the picture.
package enum DesktopOwnWindowRole: String, Equatable, Sendable {
    /// The main window with Chat, Settings, the Helper log and onboarding.
    case covering
    /// The pet, the marker overlay, the avatar, the cards, the task chip and the bubble.
    case passThrough
}

/// One ironpet window as the app registered it when it created the window. The identity is the window number, never a size or a layer.
package struct DesktopOwnWindow: Equatable, Sendable {
    package var number: UInt32
    package var name: String
    package var role: DesktopOwnWindowRole

    package init(number: UInt32, name: String, role: DesktopOwnWindowRole) {
        self.number = number
        self.name = name
        self.role = role
    }
}

/// A covering window as a box in the picture, in picture pixels. It goes into the saved frame's JSON under `covered`.
package struct DesktopCoveredBox: Equatable, Codable, Sendable {
    package var x: Double
    package var y: Double
    package var width: Double
    package var height: Double
    package var name: String

    package init(x: Double, y: Double, width: Double, height: Double, name: String) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.name = name
    }

    package var rect: DesktopRect { DesktopRect(x: x, y: y, width: width, height: height) }
}

/// The window list of one display split by what the windows are to the helper.
package struct DesktopOwnWindowSplit {
    package struct Covering {
        package var ref: DesktopWindowRef
        package var name: String
    }

    /// Windows that hide what is behind them.
    package var covering: [Covering] = []
    /// Windows the helper looks through, registered or not.
    package var passThrough: [DesktopWindowRef] = []
    /// The pass-through windows nobody registered, for one log line each.
    package var unregistered: [DesktopWindowRef] = []
}

package enum DesktopOwnWindows {
    /// What the box says and what the screen block calls the window.
    package static let label = "IronPet window"
    /// The box: a solid mid-grey, a darker 1 pt border, the name centred in white. Never black, so it cannot look like a failed capture.
    package static let fillHex = "6E6E73"
    package static let borderHex = "48484C"
    package static let hideFailure = "The IronPet window covers that point and could not be hidden. Close it, or pick another point."
    /// How long the helper waits for a hidden window to leave the screen, and how often it looks.
    package static let hideWait: TimeInterval = 0.5
    package static let hideStep: TimeInterval = 0.05

    /// Splits the window list by the registry, matching by window number. A window of ironpet's bundle that is not in the registry is
    /// pass-through and is reported in `unregistered`.
    package static func classify(list: [DesktopWindowRef], registry: [DesktopOwnWindow], ownBundleId: String) -> DesktopOwnWindowSplit {
        var split = DesktopOwnWindowSplit()
        let byNumber = Dictionary(registry.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        for ref in list where ref.app.bundleId == ownBundleId {
            if let known = byNumber[ref.windowID] {
                if known.role == .covering { split.covering.append(.init(ref: ref, name: known.name)) } else { split.passThrough.append(ref) }
            } else {
                split.passThrough.append(ref)
                split.unregistered.append(ref)
            }
        }
        return split
    }

    package static func unregisteredLine(_ ref: DesktopWindowRef) -> String {
        "Unregistered ironpet window \(ref.windowID), layer \(ref.layer.map(String.init) ?? "n/a"), left out"
    }

    /// The screen block's sentence for one covered box, in picture pixels.
    package static func blockLine(_ box: DesktopCoveredBox) -> String {
        "Covered by the \(box.name) at \(Int(box.x)),\(Int(box.y)) to \(Int(box.x + box.width)),\(Int(box.y + box.height)) (pixels). "
            + "What is behind it is not visible; acting there hides the window first."
    }

    /// The covering windows of the list that hold `point`.
    package static func covering(point: DesktopPoint, in split: DesktopOwnWindowSplit) -> [DesktopOwnWindowSplit.Covering] {
        split.covering.filter { contains($0.ref.frame, point) }
    }

    package static func contains(_ rect: DesktopRect, _ point: DesktopPoint) -> Bool {
        point.x >= rect.x && point.x < rect.x + rect.width && point.y >= rect.y && point.y < rect.y + rect.height
    }

    /// Whether a point is inside any window of the list.
    package static func holds(_ list: [DesktopWindowRef], _ point: DesktopPoint) -> Bool {
        list.contains { contains($0.frame, point) }
    }
}
