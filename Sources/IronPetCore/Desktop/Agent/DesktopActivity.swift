import Foundation

/// What the desktop agent did lately, for the main agent's `desktop_activity` tool: up to 20 requests from the last hour, newest
/// first, and the one running now. An entry holds the user's words, where the request came from, the action lines (the same lines
/// `DesktopConversation.describe` writes, so never typed text, query strings or a password field's name), the outcome and the answer.
///
/// This lives in memory only and is separate from `DesktopConversation`, so "New desktop conversation" does not clear it. It ends
/// when ironpet quits.
@MainActor
package final class DesktopActivity {
    package static let maxEntries = 20
    package static let maxAge: TimeInterval = 3600
    package static let defaultLimit = 10
    package static let maxSteps = 120

    package enum Source: String, Equatable { case voice, chat }
    package enum Outcome: String, Equatable { case running, done, failed, stopped, declined }

    package struct Entry: Equatable {
        package let at: Date
        package let source: Source
        package let request: String
        package fileprivate(set) var actions: [String]
        package fileprivate(set) var outcome: Outcome
        package fileprivate(set) var summary: String
        /// The name of the agent the request was handed over to. Nil for a request that stayed with the helper.
        package fileprivate(set) var handedTo: String? = nil
        /// How `done` said the request fell short. Nil for a plain failure and for every other ending.
        package fileprivate(set) var shortfall: DesktopAgentResult.Shortfall? = nil
        /// What the check of the result found, for a done or a fast-path command. Nil for every other ending.
        package fileprivate(set) var check: DesktopEndCheck.Result? = nil
        /// One record per model step, oldest first, at most `maxSteps`. The Helper log shows them; `desktop_activity` does not.
        package fileprivate(set) var steps: [DesktopStepRecord] = []
        /// What the model steps cost, added from each step's reported price. `costSeen` is false for a provider that reports none.
        package fileprivate(set) var cost = 0.0
        package fileprivate(set) var costSeen = false
        /// The prompt tokens the steps reported.
        package fileprivate(set) var tokens = 0

        /// The ending in words, lower case: "done", "partly done", "wrong result", "not found", "failed", "stopped", "declined".
        package var endingWords: String {
            switch (outcome, shortfall) {
            case (.failed, .partial?): return "partly done"
            case (.failed, .wrongResult?): return "wrong result"
            case (.failed, .notFound?): return "not found"
            case (.failed, nil) where check == .failed: return "not done"
            case (.done, _) where check == .notRun: return "not checked"
            default: return outcome.rawValue
            }
        }
    }

    /// Applied to every action line and to the summary before they are kept. The agent sets it once a page that may not be stored was in front.
    package var redact: (String) -> String = { $0 }

    private var finished: [Entry] = []
    private var current: Entry?

    package init() {}

    /// Whether a request is running now.
    package var isRunning: Bool { current != nil }

    /// A request begins. One that never finished is dropped.
    package func start(request: String, source: Source, at now: Date) {
        current = Entry(at: now, source: source, request: Self.clip(request, 300), actions: [], outcome: .running, summary: "")
    }

    /// An action ran, as a line from `DesktopConversation.describe`. Ignored when no request runs.
    package func action(_ line: String) {
        current?.actions.append(redact(line))
    }

    /// A model step ended. Ignored when no request runs. Only the newest `maxSteps` stay.
    package func step(_ record: DesktopStepRecord) {
        guard current != nil else { return }
        current?.steps.append(record)
        if let count = current?.steps.count, count > Self.maxSteps { current?.steps.removeFirst(count - Self.maxSteps) }
    }

    /// A model call used `cost` (nil when the provider reports no price) and `tokens` prompt tokens (nil when it reports none). Ignored
    /// when no request runs.
    package func addCost(cost: Double?, tokens: Int?) {
        guard current != nil else { return }
        if let cost { current?.cost += cost; current?.costSeen = true }
        if let tokens { current?.tokens += tokens }
    }

    /// The running request was handed to the chat of `name`. Ignored when no request runs.
    package func handedOver(to name: String) {
        current?.handedTo = name
    }

    /// The request ended. `.ignored` (noise, a dropped guess) leaves no entry.
    package func finish(kind: DesktopAgentResult.Kind, summary: String, shortfall: DesktopAgentResult.Shortfall? = nil,
                        check: DesktopEndCheck.Result? = nil, at now: Date) {
        guard var entry = current else { return }
        current = nil
        entry.check = check
        switch kind {
        case .done: entry.outcome = .done
        case .failed:
            entry.outcome = .failed
            entry.shortfall = shortfall
        case .stopped: entry.outcome = .stopped
        case .declined: entry.outcome = .declined
        case .ignored: return
        }
        entry.summary = Self.clip(redact(summary), 400)
        entry.actions = Self.shorten(entry.actions)
        finished.append(entry)
        finished = Self.recent(finished, at: now)
    }

    /// The running request first, then finished ones, newest first. At most `limit` (1 to 20, default 10) and never older than an hour.
    package func entries(limit: Int? = nil, at now: Date) -> [Entry] {
        let count = min(max(limit ?? Self.defaultLimit, 1), Self.maxEntries)
        var out: [Entry] = []
        if let current { out.append(current) }
        out += Self.recent(finished, at: now).reversed()
        return Array(out.prefix(count))
    }

    private static func recent(_ entries: [Entry], at now: Date) -> [Entry] {
        let fresh = entries.filter { now.timeIntervalSince($0.at) <= maxAge }
        return Array(fresh.suffix(maxEntries))
    }

    private static func shorten(_ actions: [String]) -> [String] {
        guard actions.count > 20 else { return actions }
        return Array(actions.prefix(5)) + ["… \(actions.count - 15) more …"] + Array(actions.suffix(10))
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
