import Foundation

/// The rows of the Helper log window: what the desktop helper did lately, as text the window draws as it is. The window reads
/// `DesktopAPI.helperLog()`, which builds these from the entries `desktop_activity` reads.
package enum DesktopHelperLog {
    package struct Row: Identifiable, Equatable, Sendable {
        package let id: String
        /// "Spoken" or "Sent by the main agent".
        package let source: String
        /// The clock time the request began, such as "2:41 PM".
        package let time: String
        /// "just now" or "12 min ago".
        package let ago: String
        /// The request, as the helper heard or received it.
        package let words: String
        /// The action lines, as `desktop_activity` shows them.
        package let actions: [String]
        /// One line per model step, in order: timings and token counts. Empty for a request that made no model step.
        package let steps: [String]
        /// What the task cost so far, or in all, as an estimate: "Cost so far about $0.08 (estimate)". Nil for a request with no model step.
        package let cost: String?
        /// "Running", "Done", "Partly done", "Wrong result", "Not found", "Failed", "Stopped", "Declined" or "Handed over to <name>".
        package let ending: String
        /// What the helper answered. Nil while it runs.
        package let answer: String?

        package init(id: String, source: String, time: String, ago: String, words: String, actions: [String], steps: [String] = [], cost: String? = nil, ending: String, answer: String?) {
            self.id = id
            self.source = source
            self.time = time
            self.ago = ago
            self.words = words
            self.actions = actions
            self.steps = steps
            self.cost = cost
            self.ending = ending
            self.answer = answer
        }
    }

    /// At most 20 rows, running first and then the newest finished.
    package static func rows(from entries: [DesktopActivity.Entry], now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> [Row] {
        rows(from: entries, dropped: [], now: now, timeZone: timeZone, locale: locale)
    }

    /// The requests plus the sentences the voice gate dropped, as rows: running first, then every finished request and dropped sentence,
    /// newest first. At most 20 requests and 20 dropped sentences.
    package static func rows(from entries: [DesktopActivity.Entry], dropped: [VoiceGateDecision], now: Date,
                             timeZone: TimeZone = .current, locale: Locale = .current) -> [Row] {
        let requests = requestRows(from: entries, now: now, timeZone: timeZone, locale: locale)
        guard !dropped.isEmpty else { return requests }
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        style.timeZone = timeZone
        var stamped: [(at: Date, row: Row, running: Bool)] = []
        for (entry, row) in zip(entries.prefix(DesktopActivity.maxEntries), requests) { stamped.append((entry.at, row, entry.outcome == .running)) }
        for (index, decision) in dropped.prefix(20).enumerated() {
            let minutes = max(0, Int(now.timeIntervalSince(decision.at) / 60))
            let noise = decision.verdict?.confidence.map { String(format: "%.2f", Double($0)) }
            let ending = decision.reason.map { "Dropped: \($0)" } ?? noise.map { "Dropped by the voice gate (noise \($0))" } ?? "Dropped by the voice gate"
            stamped.append((decision.at, Row(id: "gate-\(Int(decision.at.timeIntervalSince1970 * 1000))-\(index)", source: "Spoken",
                                              time: decision.at.formatted(style), ago: minutes == 0 ? "just now" : "\(minutes) min ago",
                                              words: decision.text, actions: [], ending: ending, answer: nil), false))
        }
        let running = stamped.filter(\.running), rest = stamped.filter { !$0.running }.sorted { $0.at > $1.at }
        return (running + rest).map(\.row)
    }

    private static func requestRows(from entries: [DesktopActivity.Entry], now: Date, timeZone: TimeZone, locale: Locale) -> [Row] {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        style.timeZone = timeZone
        var seen: [String: Int] = [:]
        return entries.prefix(DesktopActivity.maxEntries).map { entry in
            let base = "\(Int(entry.at.timeIntervalSince1970 * 1000))-\(entry.source.rawValue)"
            let count = seen[base, default: 0]
            seen[base] = count + 1
            let minutes = max(0, Int(now.timeIntervalSince(entry.at) / 60))
            return Row(id: count == 0 ? base : "\(base)-\(count)",
                       source: entry.source == .voice ? "Spoken" : "Sent by the main agent",
                       time: entry.at.formatted(style),
                       ago: minutes == 0 ? "just now" : "\(minutes) min ago",
                       words: entry.request,
                       actions: entry.actions,
                       steps: entry.steps.map(\.line),
                       cost: costText(entry),
                       ending: ending(entry, minutes: minutes),
                       answer: entry.outcome == .running ? nil : entry.summary)
        }
    }

    /// The cost of a task as the log shows it: a price when the provider reports one, else the tokens, else "Cost not reported". Nil when the
    /// request made no model step.
    package static func costText(_ entry: DesktopActivity.Entry) -> String? {
        guard !entry.steps.isEmpty || entry.costSeen || entry.tokens > 0 else { return nil }
        let running = entry.outcome == .running
        if entry.costSeen { return String(format: running ? "Cost so far about $%.2f (estimate)" : "Cost about $%.2f (estimate)", entry.cost) }
        if entry.tokens > 0 { return "Used about \(DesktopTask.tokenText(entry.tokens)) tokens" + (running ? " so far" : "") }
        return "Cost not reported"
    }

    private static func ending(_ entry: DesktopActivity.Entry, minutes: Int) -> String {
        switch entry.outcome {
        case .running: return minutes < 1 ? "Running" : "Running for \(minutes) min"
        case .done:
            if let name = entry.handedTo { return "Handed over to \(name)" }
            return entry.check == .notRun ? "Not checked" : "Done"
        case .failed:
            switch entry.shortfall {
            case .partial?: return "Partly done"
            case .wrongResult?: return "Wrong result"
            case .notFound?: return "Not found"
            case nil: return entry.check == .failed ? "Not done" : "Failed"
            }
        case .stopped: return "Stopped"
        case .declined: return "Declined"
        }
    }
}
