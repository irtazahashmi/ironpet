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
    private var noticesGiven = 0

    package init(text: String, startedAt: Date) {
        self.text = text
        self.startedAt = startedAt
    }

    package var isRunning: Bool { ending == nil }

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
