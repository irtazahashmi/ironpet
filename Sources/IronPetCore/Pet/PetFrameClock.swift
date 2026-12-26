import Foundation

/// Decides how long the pet's timer sleeps before the next tick, so a pet that stands still costs no 30 Hz work.
package enum PetFrameClock {
    /// The pointer's distance, as far as the eye-follow cares.
    package enum Pointer: Equatable, Sendable {
        /// The pet cannot follow the pointer (not idle, no look frames, or the pet is hidden).
        case notFollowing
        /// The pet follows the pointer, which is outside the follow range now.
        case far
        /// The pet follows the pointer, which is inside the follow range now.
        case near
    }

    package struct State: Equatable, Sendable {
        package var hidden: Bool
        package var sleeping: Bool
        package var reduceMotion: Bool
        /// The pet is dragged or zoomed: the run row plays.
        package var dragging: Bool
        /// A row that does not loop is still playing.
        package var playingOnce: Bool
        /// Seconds until the current frame ends. Nil when the frame never changes by itself.
        package var untilNextFrame: TimeInterval?
        package var pointer: Pointer

        package init(hidden: Bool = false, sleeping: Bool = false, reduceMotion: Bool = false, dragging: Bool = false,
                     playingOnce: Bool = false, untilNextFrame: TimeInterval? = nil, pointer: Pointer = .notFollowing) {
            self.hidden = hidden; self.sleeping = sleeping; self.reduceMotion = reduceMotion; self.dragging = dragging
            self.playingOnce = playingOnce; self.untilNextFrame = untilNextFrame; self.pointer = pointer
        }
    }

    /// The fastest the timer fires while the pet moves smoothly.
    package static let smooth: TimeInterval = 1.0 / 30
    /// How often the timer checks the pointer while the pet follows it with its eyes.
    package static let pointerNear: TimeInterval = 0.1
    package static let pointerFar: TimeInterval = 0.5
    /// The slowest the timer sleeps. It still checks the 10 minute sleep threshold and the menu bar anchor.
    package static let heartbeat: TimeInterval = 1

    /// Seconds until the pet's next tick.
    package static func nextDelay(_ state: State) -> TimeInterval {
        if state.hidden || state.sleeping || state.reduceMotion { return heartbeat }
        if state.dragging || state.playingOnce { return smooth }
        var delay = heartbeat
        if let remaining = state.untilNextFrame { delay = min(delay, max(remaining, smooth)) }
        switch state.pointer {
        case .near: delay = min(delay, pointerNear)
        case .far: delay = min(delay, pointerFar)
        case .notFollowing: break
        }
        return delay
    }
}

/// Moves what follows the pet (the bubbles, the desktop helper) only when the pet's anchor changed.
package struct AnchorFollower {
    private var last: (frame: DesktopRect, menuBar: Bool)?

    package init() {}

    /// Calls `move` when `frame` or `anchoredToMenuBar` differs from the last call. Returns whether it did.
    @discardableResult
    package mutating func update(_ frame: DesktopRect, anchoredToMenuBar: Bool, move: (DesktopRect, Bool) -> Void) -> Bool {
        if let last, last.frame == frame, last.menuBar == anchoredToMenuBar { return false }
        last = (frame, anchoredToMenuBar)
        move(frame, anchoredToMenuBar)
        return true
    }
}
