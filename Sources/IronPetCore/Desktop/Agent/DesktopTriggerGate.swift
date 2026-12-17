import Foundation

/// Decides whether a trigger event may fire a rule now. Pure: the agent passes the clock and what it is doing.
package struct DesktopTriggerGate {
    /// Two events closer than this are one: only the first fires.
    package static let spacing: TimeInterval = 1

    package enum Verdict: Equatable {
        case fire
        /// A sending rule waits for its 2 s. An event then cancels it, whatever the event is.
        case cancelCountdown
        case ignore
    }

    private var lastFired: Date?

    package init() {}

    /// `busy` is a request that runs or a question that waits. `counting` is the wait before a sending rule. A `fire` starts the spacing.
    package mutating func admit(at now: Date, modeOn: Bool, busy: Bool, counting: Bool) -> Verdict {
        if counting { return .cancelCountdown }
        guard modeOn, !busy else { return .ignore }
        if let lastFired, now.timeIntervalSince(lastFired) < Self.spacing { return .ignore }
        lastFired = now
        return .fire
    }
}
