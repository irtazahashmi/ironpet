import Foundation

/// Where the one flame is (S338, S341, S347). The avatar panel is the flame: it rests beside the pet, flies to each action, stays where
/// the last task ended while its end bubble shows, and then flies back beside the pet (part AQ). Every state shows at most one flame. Points are the flame's centre in AppKit screen coordinates.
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
        /// Where the last step or task ended. It stays while the end bubble shows, then flies back beside the pet (part AQ). A new request, a
    /// display change, a new rest or the mode off also end it.
        case stayed(DesktopPoint)
    }

    package private(set) var state = State.hidden
    /// The spot beside the pet, kept up to date while the flame is away, so a display change or a new show can return to it.
    package private(set) var restPoint: DesktopPoint?
    /// True while the flame flies back to its rest spot, so its arrival is a rest and not a stop at a target.
    package private(set) var returning = false
    /// The flame's own resting spot (part AR), when he dragged it somewhere. It rests there and returns there, and it does not follow the pet.
    package private(set) var home: DesktopPoint?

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
        let rest = home ?? rest
        restPoint = rest
        returning = false
        state = .rest(rest)
    }

    /// Sets or clears the saved spot. It changes no state: a flame that is away keeps flying where it was going.
    package mutating func setHome(_ point: DesktopPoint?) {
        home = point
        if let point { restPoint = point }
    }

    /// He dropped the flame at `point` (S428): it is the new resting spot and the flame is there, with no flight. An end bubble that was
    /// showing ends as closed and finds the flame already at rest.
    package mutating func moveHome(to point: DesktopPoint) {
        home = point
        restPoint = point
        returning = false
        if state != .hidden { state = .rest(point) }
    }

    /// The saved spot was reset: the flame flies from where it is to the spot beside the pet. Returns whether it flew. Call `setHome(nil)` first.
    @discardableResult
    package mutating func resetHome(rest: DesktopPoint) -> Bool {
        home = nil
        restPoint = rest
        switch state {
        case .rest(let p):
            if p == rest { return false }
            returning = true
            state = .flying(from: p, to: rest)
            return true
        case .stayed, .at, .flying:
            return flyBack(rest: rest)
        case .hidden:
            return false
        }
    }

    /// The flame may be dragged when it rests or stayed after a task, and no task runs (S428).
    package func canDrag(taskRunning: Bool) -> Bool {
        guard !taskRunning else { return false }
        switch state {
        case .rest, .stayed: return true
        case .hidden, .flying, .at: return false
        }
    }

    /// An action's target or the pointer anchor: it flies from where it is. A request starts from where the last one stayed.
    package mutating func fly(to target: DesktopPoint) {
        let from = point ?? target
        returning = false
        state = from == target ? .at(target) : .flying(from: from, to: target)
    }

    /// The flight is over.
    package mutating func arrived() {
        guard case .flying(_, let to) = state else { return }
        state = returning ? .rest(to) : .at(to)
        returning = false
    }

    /// A step or the task is done: it stays at the point it has.
    package mutating func finished() {
        switch state {
        case .at(let p), .stayed(let p), .flying(_, let p): state = .stayed(p)
        case .hidden, .rest: break
        }
    }

    /// The mode turned off, or the helper was closed.
    package mutating func hide() {
        returning = false
        state = .hidden
    }

    /// A task ended with no bubble to wait for: the same flame flies back at once. Returns whether it flew (S414).
    @discardableResult
    package mutating func finishedWithoutBubble(rest: DesktopPoint) -> Bool {
        finished()
        return flyBack(rest: rest)
    }

    /// The end bubble ended (part AQ, S414, S417). `closed` and `timedOut` fly the flame that stayed back to the rest spot, unless a task
    /// runs. `replaced` keeps it where it is: the next task flies from there. `cleared` hides it. Returns whether it flew back.
    @discardableResult
    package mutating func bubbleEnded(reason: DesktopEndBubble.Reason, rest: DesktopPoint, taskRunning: Bool) -> Bool {
        switch reason {
        case .cleared:
            hide()
            return false
        case .replaced:
            return false
        case .closed, .timedOut:
            guard !taskRunning else { return false }
            if case .stayed = state { return flyBack(rest: rest) }
            return false
        case .ended:
            // The ended task's flame goes home at once, wherever it stands (part BB). A stop reaches here while the task unwinds, so a
            // running task does not hold it back.
            return flyBack(rest: rest)
        }
    }

    private mutating func flyBack(rest: DesktopPoint) -> Bool {
        let rest = home ?? rest
        restPoint = rest
        switch state {
        case .stayed(let p), .at(let p):
            if p == rest { state = .rest(rest); return false }
            returning = true
            state = .flying(from: p, to: rest)
            return true
        case .flying(let from, _):
            returning = true
            state = .flying(from: from, to: rest)
            return true
        case .hidden, .rest:
            return false
        }
    }

    /// The pet moved: a flame resting beside it follows. A flame that is elsewhere stays, and only the rest spot moves.
    package mutating func petMoved(rest: DesktopPoint) {
        // A saved spot does not follow the pet.
        guard home == nil else { return }
        restPoint = rest
        if case .rest = state { state = .rest(rest) }
        // A flight back follows the pet to its new spot.
        if returning, case .flying(let from, _) = state { state = .flying(from: from, to: rest) }
    }

    /// The displays changed. A flame that is no longer on any display goes back beside the pet.
    package mutating func displaysChanged(_ displays: [DesktopRect], rest: DesktopPoint) {
        let rest = home ?? rest
        restPoint = rest
        guard isAway, let point, !displays.contains(where: { $0.contains(point) }) else { return }
        returning = false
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
