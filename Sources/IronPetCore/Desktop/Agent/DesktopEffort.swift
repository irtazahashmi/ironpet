import Foundation

/// How hard the model thinks (part BA): the three levels the helper offers. `high` is the most.
package enum DesktopEffortLevel: String, Codable, CaseIterable, Comparable, Identifiable, Sendable {
    case low, medium, high

    package var id: String { rawValue }
    package var displayName: String { rawValue.capitalized }

    private var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }

    package static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    /// The level one step higher, or nil at `high`.
    package var raised: DesktopEffortLevel? {
        switch self {
        case .low: return .medium
        case .medium: return .high
        case .high: return nil
        }
    }

    /// A level from the model's words or a stored value, case and spaces ignored. Nil for anything else.
    package static func parse(_ value: Any?) -> DesktopEffortLevel? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        return DesktopEffortLevel(rawValue: text)
    }
}

/// Why the effort of a step is what it is. The raw values are the `effortSource` of a saved frame.
package enum DesktopEffortSource: String, Equatable, Sendable {
    /// The level the picker in Settings gives, at the start of a request and after a reset.
    case picker
    /// The model called `set_effort`.
    case model
    /// The model asked for more than the highest level the user allows.
    case clamped
    /// A refused partial `done` raised it one level.
    case refusedDone = "refused_done"
    /// A refused `done` found it already at the highest level.
    case atMax = "at_max"

    /// What the Helper log says in brackets.
    package var logText: String {
        switch self {
        case .picker: return "picker"
        case .model: return "set by the model"
        case .clamped: return "clamped to max"
        case .refusedDone: return "raised: refused done"
        case .atMax: return "at max, no raise"
        }
    }
}

/// How a provider can change effort in the middle of a request without writing the prompt cache again.
package enum DesktopEffortSupport: Equatable, Sendable {
    /// It cannot: `set_effort` is not offered and the level stays at the start for the task.
    case none
    /// A change goes in with the next message (an effort-only system message, or a `configuration_update` item).
    case perMessage
    /// A change goes with the next `turn/start` (the ChatGPT plan through Codex).
    case nextTurn
}

/// The effort of one request (task): the start level and the highest level from Settings, the level in force, and what has been sent. The
/// loop owns it; a provider never holds a level, it reads the changes from the history (`DesktopMessage.Result.effort`).
package struct DesktopEffort: Equatable, Sendable {
    /// What a refused `done` did to the level.
    package enum Raise: Equatable, Sendable {
        case raised(DesktopEffortLevel)
        /// Already at the highest level the user allows.
        case atMax
        /// The provider cannot change effort, or the task turned it off.
        case unavailable
    }

    package let support: DesktopEffortSupport
    package private(set) var start: DesktopEffortLevel
    package private(set) var max: DesktopEffortLevel
    package private(set) var current: DesktopEffortLevel
    package private(set) var source: DesktopEffortSource = .picker
    /// The level the history already carries: the start, or the last level that went out with a result.
    package private(set) var sent: DesktopEffortLevel
    private var disabled = false

    /// A start above the maximum is the maximum.
    package init(start: DesktopEffortLevel, max: DesktopEffortLevel, support: DesktopEffortSupport) {
        let clamped = Swift.min(start, max)
        self.support = support
        self.start = clamped
        self.max = max
        current = clamped
        sent = clamped
    }

    /// `set_effort` is offered, and a change can be sent.
    package var offered: Bool { support != .none && !disabled }

    /// The level to send with the next result, or nil when it is the one the history already carries.
    package var unsent: DesktopEffortLevel? { current == sent ? nil : current }

    package mutating func markSent() { sent = current }

    /// A compaction rewrote the history, so what it carried may be gone: the level goes out again with the next result.
    package mutating func forgetSent() { sent = start }

    /// The model refused a change (`configuration_update` answered 400): the tool is off for the rest of the task, and the level goes back
    /// to what the history carried before the change.
    package mutating func disable() {
        disabled = true
        current = start
        sent = start
        source = .picker
    }

    /// A new request, a redirect, or the end of the task: back to the start level. The reset goes out like any change.
    package mutating func reset() {
        current = start
        source = .picker
    }

    package struct SetResult: Equatable, Sendable {
        package var text: String
        package var isError: Bool
    }

    /// `set_effort`. The last call of a step wins.
    package mutating func set(level raw: Any?) -> SetResult {
        guard offered else { return SetResult(text: "set_effort is not available.", isError: true) }
        guard let asked = DesktopEffortLevel.parse(raw) else {
            return SetResult(text: "set_effort needs level low, medium or high.", isError: true)
        }
        let level = Swift.min(asked, max)
        let when = support == .nextTurn ? "from the next turn" : "for the next steps"
        if level == current { return SetResult(text: "Effort is already \(level.rawValue).", isError: false) }
        current = level
        source = asked > max ? .clamped : .model
        let note = asked > max ? " (the highest the user allows)" : ""
        return SetResult(text: "Effort is now \(level.rawValue) \(when)\(note).", isError: false)
    }

    /// A refused partial or failed `done` raises the level one step within the maximum. It stays raised until the model sets another.
    package mutating func raiseAfterRefusedDone() -> Raise {
        guard offered else { return .unavailable }
        guard let next = current.raised, next <= max else {
            source = .atMax
            return .atMax
        }
        current = next
        source = .refusedDone
        return .raised(next)
    }

    /// "Step 8: effort high (set by the model)". No model name, no key.
    package func stepLine(_ step: Int) -> String { "Step \(step): effort \(current.rawValue) (\(source.logText))" }

    /// The level a history ends at: the last level a result carries, else `start`.
    package static func level(in history: [DesktopMessage], start: DesktopEffortLevel) -> DesktopEffortLevel {
        for message in history.reversed() {
            guard case .results(let results, _) = message else { continue }
            for result in results.reversed() {
                if let text = result.effort, let level = DesktopEffortLevel(rawValue: text) { return level }
            }
        }
        return start
    }
}

/// What the two pickers of Settings do to each other (decision 1): the start never goes above the maximum.
package enum DesktopEffortPickers {
    /// A new start level. It is held to the maximum.
    package static func choosingStart(_ level: DesktopEffortLevel, max: DesktopEffortLevel) -> (start: DesktopEffortLevel, max: DesktopEffortLevel) {
        (Swift.min(level, max), max)
    }

    /// A new maximum. A start above it comes down with it.
    package static func choosingMax(_ level: DesktopEffortLevel, start: DesktopEffortLevel) -> (start: DesktopEffortLevel, max: DesktopEffortLevel) {
        (Swift.min(start, level), level)
    }
}

extension DesktopStallGuard {
    /// At high effort the model may think for 60 seconds with no token. The window never gets shorter than the one set.
    package func forEffort(_ level: DesktopEffortLevel) -> DesktopStallGuard {
        guard level == .high else { return self }
        var copy = self
        copy.thinkingStallSeconds = Swift.max(thinkingStallSeconds, 60)
        return copy
    }
}
