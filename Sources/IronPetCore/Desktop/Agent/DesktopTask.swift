import Foundation

/// The one standing task of the helper: what the user asked, changed only when the model calls `update_task`. It ends once, through
/// the one end path of the agent. A task has no step or time limit; its cost and running time are shown, never asked about.
package struct DesktopTask: Equatable {
    package enum Change: Equatable {
        case add(String)
        case replace(String)
    }

    package struct Revision: Equatable {
        package var change: Change
        package var at: Date
    }

    package enum Stopper: Equatable {
        case voice, esc, shortcut, helperX, taskX, mainAgent
        /// A new request replaced this task. The associated text is the new task, as the user said it.
        case replaced(String)
        /// The estimated cost reached the money limit of this amount.
        case moneyLimit(Double)
        case modeOff(DesktopModeOffReason)
    }

    package enum Ending: Equatable {
        case done(String)
        case stopped(by: Stopper)
        case failed(String)
    }

    /// The longest `update_task` sentence.
    package static let maxTaskCharacters = 300
    /// The notice step with a price, and the one with only a token count.
    package static let costStep = 1.0
    package static let tokenStep = 1_500_000

    package private(set) var text: String
    package let startedAt: Date
    package private(set) var revisions: [Revision] = []
    package var steps = DesktopSteps()
    package private(set) var cost = 0.0
    package private(set) var costSeen = false
    package private(set) var tokens = 0
    package private(set) var ending: Ending?
    /// What the model said ends the task ("game over", "17:15", "none"), or nil while it said nothing (part AY).
    package private(set) var endsWhen: String?
    private var noticesGiven = 0

    package init(text: String, startedAt: Date) {
        self.text = text
        self.startedAt = startedAt
    }

    package var isRunning: Bool { ending == nil }

    /// The end the model stated, or nil when it said none or nothing yet.
    package var activeEnd: String? {
        guard let end = endsWhen, end.lowercased() != "none" else { return nil }
        return end
    }

    /// Whether the model stated an end, even "none".
    package var endStated: Bool { endsWhen != nil }

    /// The model's `update_task` with mode end. Ignored once the task ended; empty text is no statement.
    package mutating func setEnd(_ text: String) {
        guard isRunning else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        endsWhen = String(clean.prefix(Self.maxTaskCharacters))
    }

    /// Applies the model's change. Ignored once the task ended. A replace clears the step list; an add keeps it.
    package mutating func apply(_ change: Change, at now: Date = Date()) {
        guard isRunning else { return }
        switch change {
        case .add(let more):
            let more = more.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !more.isEmpty else { return }
            text = text.isEmpty ? more : text + "; " + more
        case .replace(let new):
            let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !new.isEmpty else { return }
            text = new
            steps = DesktopSteps()
            endsWhen = nil
        }
        revisions.append(Revision(change: change, at: now))
    }

    /// Ends the task once. A second end is ignored.
    package mutating func end(_ how: Ending) {
        if ending == nil { ending = how }
    }

    /// One line per revision for the Helper log and `desktop_activity`.
    package var revisionLines: [String] {
        revisions.map {
            switch $0.change {
            case .add(let words): return "Task changed: added \(words)"
            case .replace(let words): return "Task replaced: \(words)"
            }
        }
    }

    // MARK: Cost

    /// Adds what a model step used. `cost` is nil for a provider that reports no price, `tokens` the prompt tokens it reported.
    package mutating func add(cost: Double?, tokens: Int?) {
        if let cost { self.cost += cost; costSeen = true }
        if let tokens { self.tokens += tokens }
    }

    /// The notice for the next dollar passed, or nil. With no price the step is 1.5 million tokens. It informs and never asks.
    package mutating func nextCostNotice() -> String? {
        if costSeen {
            let passed = Int(cost / Self.costStep)
            guard passed > noticesGiven else { return nil }
            noticesGiven = passed
            return String(format: "This task has cost about $%.2f so far. Say stop to end it.", Double(passed) * Self.costStep)
        }
        let passed = tokens / Self.tokenStep
        guard passed > noticesGiven else { return nil }
        noticesGiven = passed
        return "This task has used about \(Self.tokenText(tokens)) tokens so far. Say stop to end it."
    }

    static func tokenText(_ count: Int) -> String {
        count >= 1_000_000 ? String(format: "%.1f million", Double(count) / 1_000_000) : "\(count / 1000),\(String(format: "%03d", count % 1000))"
    }

    /// "Running for 14 min", or the ending's words once it ended.
    package func runningText(at now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(startedAt) / 60))
        return minutes < 1 ? "Running" : "Running for \(minutes) min"
    }
}

/// The money limit of one desktop task (`desktopControl.taskLimit`). Off keeps the amount, so turning it on again restores it.
package struct DesktopTaskLimit: Codable, Equatable {
    package var enabled = true
    package var dollars = 10.0

    package static let defaultDollars = 10.0
    /// The largest amount the field takes.
    package static let maxDollars = 1_000.0

    package init(enabled: Bool = true, dollars: Double = DesktopTaskLimit.defaultDollars) {
        self.enabled = enabled
        self.dollars = dollars
    }

    // A config file without a key keeps that key's default.
    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
        let amount = try c.decodeIfPresent(Double.self, forKey: .dollars) ?? dollars
        dollars = (amount > 0 && amount <= Self.maxDollars) ? amount : Self.defaultDollars
    }

    /// The amount to stop at, or nil while the limit is off.
    package var amount: Double? { enabled ? dollars : nil }

    /// What the dollar field means: "25", "25.50" and "$7" give that amount with two decimals. Empty text, words, zero, a negative number
    /// and anything over `maxDollars` give `previous` back.
    package static func accept(_ text: String, previous: Double) -> Double {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("$") { trimmed.removeFirst() }
        guard let value = Double(trimmed.trimmingCharacters(in: .whitespaces)), value.isFinite else { return previous }
        let rounded = (value * 100).rounded() / 100
        return rounded > 0 && rounded <= maxDollars ? rounded : previous
    }

    /// "$10.00", as the card, the voice and the Helper log write an amount.
    package static func format(_ dollars: Double) -> String { String(format: "$%.2f", dollars) }
}

/// What the cost of one step means for the task: nothing, the notice at a whole dollar, or the stop at the limit. One function decides
/// both, so the notice and the stop never come together.
package enum DesktopTaskBudget: Equatable {
    case none
    /// The task has passed this many whole dollars.
    case notice(dollars: Int)
    case stop(limit: Double)

    /// `cost` is the task's estimated cost after the step, `previous` before it, `limit` the amount to stop at or nil when it is off.
    /// A step that reaches the limit gives `.stop` and never a notice. A step that crosses several dollars gives one notice, for the last.
    package static func check(cost: Double, previous: Double, limit: Double?) -> DesktopTaskBudget {
        if let limit, cost >= limit { return .stop(limit: limit) }
        let passed = Int(cost / DesktopTask.costStep)
        guard passed > Int(previous / DesktopTask.costStep) else { return .none }
        return .notice(dollars: passed)
    }

    /// The notice text for a whole dollar, as the task wrote it before the limit existed.
    package static func noticeText(dollars: Int) -> String {
        String(format: "This task has cost about $%.2f so far. Say stop to end it.", Double(dollars) * DesktopTask.costStep)
    }

    /// "Stopped at the $10.00 limit for one task. Change it in Settings."
    package static func stopText(limit: Double) -> String {
        "Stopped at the \(DesktopTaskLimit.format(limit)) limit for one task. Change it in Settings."
    }
}
