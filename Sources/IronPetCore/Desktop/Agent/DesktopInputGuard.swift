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
    /// Smaller pointer moves are a jostled mouse, not the user taking over.
    package static let mouseTravel = 40.0

    private var lastEscape = Date.distantPast
    private var travel = 0.0

    package init() {}

    /// `running` is true while the request thinks or acts. `confirming` is true while the pill asks a question, when typing the
    /// answer or moving the mouse to its button must not pause anything.
    package mutating func handle(_ event: Event, at now: Date, running: Bool, confirming: Bool) -> Verdict {
        if case .key(let code) = event, code == Self.escapeCode {
            if now.timeIntervalSince(lastEscape) < Self.doubleEscape, running || confirming {
                lastEscape = .distantPast
                return .stop
            }
            lastEscape = now
            return .none
        }
        guard running, !confirming else {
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

    package mutating func reset() {
        travel = 0
        lastEscape = .distantPast
    }
}
