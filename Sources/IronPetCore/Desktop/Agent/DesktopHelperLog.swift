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
        /// "Running", "Done", "Failed", "Stopped", "Declined" or "Handed over to <name>".
        package let ending: String
        /// What the helper answered. Nil while it runs.
        package let answer: String?

        package init(id: String, source: String, time: String, ago: String, words: String, actions: [String], ending: String, answer: String?) {
            self.id = id
            self.source = source
            self.time = time
            self.ago = ago
            self.words = words
            self.actions = actions
            self.ending = ending
            self.answer = answer
        }
    }

    /// At most 20 rows, running first and then the newest finished.
    package static func rows(from entries: [DesktopActivity.Entry], now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> [Row] {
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
                       ending: ending(entry),
                       answer: entry.outcome == .running ? nil : entry.summary)
        }
    }

    private static func ending(_ entry: DesktopActivity.Entry) -> String {
        switch entry.outcome {
        case .running: return "Running"
        case .done: return entry.handedTo.map { "Handed over to \($0)" } ?? "Done"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .declined: return "Declined"
        }
    }
}
