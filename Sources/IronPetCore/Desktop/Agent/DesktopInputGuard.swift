import Foundation

/// Decides what the user's own keyboard and mouse do to a running request: moving the mouse or pressing a key pauses it, and Esc
/// twice stops it. The events the agent posts go to one app's process only, so they never reach this.
package struct DesktopInputGuard {
    package enum Event: Equatable {
        case key(code: UInt16)
        /// The pointer moved by this many points since the last event.
        case mouseMoved(distance: Double)
        case mouseDown
        case scroll
    }

    package enum Verdict: Equatable { case none, pause, stop }

    package static let escapeCode: UInt16 = 53
    /// Two Esc presses this close together stop the request.
    package static let doubleEscape: TimeInterval = 0.6
    /// After a question is answered the hand is still on the mouse, so for this long only the keyboard pauses.
    package static let confirmGrace: TimeInterval = 2
    /// Smaller pointer moves are a jostled mouse, not the user taking over.
    package static let mouseTravel = 40.0

    /// The value ironpet puts in the user-data field of every system mouse event it posts itself (a drag), so the guard can tell them from the user's.
    package static let ownEventMarker: Int64 = 0x4952_4F4E

    private var lastEscape = Date.distantPast
    private var travel = 0.0
    private var confirmedAt = Date.distantPast

    package init() {}

    /// `running` is true while the request thinks or acts. `confirming` is true while the pill asks a question, when typing the
    /// answer or moving the mouse to its button must not pause anything.
    /// `waiting` is true while the agent watches for a reply: nothing is pressed then, so the user may use the Mac, and only Esc twice
    /// stops it.
    package mutating func handle(_ event: Event, at now: Date, running: Bool, confirming: Bool, waiting: Bool = false) -> Verdict {
        if case .key(let code) = event, code == Self.escapeCode {
            if now.timeIntervalSince(lastEscape) < Self.doubleEscape, running || confirming || waiting {
                lastEscape = .distantPast
                return .stop
            }
            lastEscape = now
            return .none
        }
        var keyDown = false
        if case .key = event { keyDown = true }
        guard running, !confirming, !waiting, keyDown || now.timeIntervalSince(confirmedAt) > Self.confirmGrace else {
            travel = 0
            return .none
        }
        if case .mouseMoved(let distance) = event {
            travel += distance
            if travel < Self.mouseTravel { return .none }
        }
        travel = 0
        return .pause
    }

    /// A question was just answered.
    package mutating func confirmed(at now: Date) {
        confirmedAt = now
        travel = 0
    }

    package mutating func reset() {
        confirmedAt = .distantPast
        travel = 0
        lastEscape = .distantPast
    }
}
