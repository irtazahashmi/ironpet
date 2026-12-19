import Foundation

/// The one owner of the end card's life, the bubble by the flame (part AQ, S413). It starts when a card shows and ends exactly once,
/// with one reason. The flame hears the end and flies back beside the pet.
package struct DesktopEndBubble: Equatable {
    package enum Reason: String, Equatable {
        /// The card's x.
        case closed
        /// Its hold passed.
        case timedOut
        /// Another card took its place, or a new task started.
        case replaced
        /// The mode went off or the helper was closed.
        case cleared
        /// The task ended with no message to show: any card of that task goes and the flame flies home at once (part BB).
        case ended
    }

    package private(set) var isShown = false
    /// When the hold passes. Nil for a card with no hold of its own, such as a question that waits for an answer.
    package private(set) var expiry: Date?

    package init() {}

    /// A card shows. A bubble that is still up ends as `replaced`, and that end is returned.
    @discardableResult
    package mutating func shown(hold: TimeInterval?, at now: Date) -> Reason? {
        let previous = isShown ? Reason.replaced : nil
        isShown = true
        expiry = hold.map { now.addingTimeInterval($0) }
        return previous
    }

    /// The bubble ends. Returns the reason the first time, and nil for every later call and for a bubble that never showed.
    @discardableResult
    package mutating func end(_ reason: Reason) -> Reason? {
        guard isShown else { return nil }
        isShown = false
        expiry = nil
        return reason
    }

    /// True once its hold has passed.
    package func isDue(at now: Date) -> Bool {
        guard isShown, let expiry else { return false }
        return now >= expiry
    }

    /// The hold passed: the bubble ends as `timedOut`.
    @discardableResult
    package mutating func endIfDue(at now: Date) -> Reason? {
        isDue(at: now) ? end(.timedOut) : nil
    }

    /// The Helper log line for a flight back (S418).
    package static func returnedLine(_ reason: Reason?, savedSpot: Bool = false, because word: String? = nil) -> String {
        let place = savedSpot ? "its resting spot" : "the pet"
        if let word { return "Flame returned to \(place): \(word)" }
        switch reason {
        case .closed?: return "Flame returned to \(place): bubble closed"
        case .timedOut?: return "Flame returned to \(place): bubble timed out"
        case .ended?: return "Flame returned to \(place): no message"
        default: return "Flame returned to \(place): no bubble"
        }
    }
}
