import Foundation

/// Where the one flame is (S338, S341, S347). The avatar panel is the flame: it rests beside the pet, flies to each action and stays where
/// the last step or task ended. Every state shows at most one flame. Points are the flame's centre in AppKit screen coordinates.
package struct DesktopFlamePosition: Equatable {
    package enum State: Equatable {
        /// Nothing shows: the mode is off, or the helper was closed.
        case hidden
        /// Beside the pet, at part F's spot.
        case rest(DesktopPoint)
        /// Moving to its next target.
        case flying(from: DesktopPoint, to: DesktopPoint)
        /// At the target of the current action.
        case at(DesktopPoint)
        /// Where the last step or task ended. It stays until the next request, a display change, a new rest or the mode off.
        case stayed(DesktopPoint)
    }

    package private(set) var state = State.hidden
    /// The spot beside the pet, kept up to date while the flame is away, so a display change or a new show can return to it.
    package private(set) var restPoint: DesktopPoint?

    package init() {}

    /// The flame that shows now: 1, or 0 while hidden. No state holds two.
    package var visibleFlames: Int { state == .hidden ? 0 : 1 }

    /// Where the flame is, or where it is flying to. Nil while hidden.
    package var point: DesktopPoint? {
        switch state {
        case .hidden: return nil
        case .rest(let p), .at(let p), .stayed(let p): return p
        case .flying(_, let to): return to
        }
    }

    /// True while the flame is not beside the pet.
    package var isAway: Bool {
        switch state {
        case .hidden, .rest: return false
        case .flying, .at, .stayed: return true
        }
    }

    /// The mode turned on, or the helper shows for a request outside it: the flame is beside the pet.
    package mutating func show(rest: DesktopPoint) {
        restPoint = rest
        state = .rest(rest)
    }

    /// An action's target or the pointer anchor: it flies from where it is. A request starts from where the last one stayed.
    package mutating func fly(to target: DesktopPoint) {
        let from = point ?? target
        state = from == target ? .at(target) : .flying(from: from, to: target)
    }

    /// The flight is over.
    package mutating func arrived() {
        if case .flying(_, let to) = state { state = .at(to) }
    }

    /// A step or the task is done: it stays at the point it has.
    package mutating func finished() {
        switch state {
        case .at(let p), .stayed(let p), .flying(_, let p): state = .stayed(p)
        case .hidden, .rest: break
        }
    }

    /// The mode turned off, or the helper was closed.
    package mutating func hide() { state = .hidden }

    /// The pet moved: a flame resting beside it follows. A flame that is elsewhere stays, and only the rest spot moves.
    package mutating func petMoved(rest: DesktopPoint) {
        restPoint = rest
        if case .rest = state { state = .rest(rest) }
    }

    /// The displays changed. A flame that is no longer on any display goes back beside the pet.
    package mutating func displaysChanged(_ displays: [DesktopRect], rest: DesktopPoint) {
        restPoint = rest
        guard isAway, let point, !displays.contains(where: { $0.contains(point) }) else { return }
        state = .rest(rest)
    }

    /// The flame's centre kept inside its display: 4 pt from each edge, and `DesktopStatusPlacement.labelRoom` above the bottom for the label.
    package static func clamp(_ point: DesktopPoint, in display: DesktopRect) -> DesktopPoint {
        let halfWidth = 12.0, halfHeight = 14.0, margin = 4.0
        let minX = display.x + margin + halfWidth
        let maxX = max(display.x + display.width - margin - halfWidth, minX)
        let minY = display.y + DesktopStatusPlacement.labelRoom + halfHeight
        let maxY = max(display.y + display.height - margin - halfHeight, minY)
        return DesktopPoint(x: min(max(point.x, minX), maxX), y: min(max(point.y, minY), maxY))
    }

    /// The side a card takes beside a flame at `point`: the one facing the middle of the display it is on (part F's rule).
    package static func cardSide(at point: DesktopPoint, display: DesktopRect) -> DesktopHelperSide {
        point.x >= display.x + display.width / 2 ? .left : .right
    }
}
