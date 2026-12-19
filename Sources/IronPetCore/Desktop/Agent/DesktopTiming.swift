import Foundation

/// The timings of one request, written to the log as a table when it ends. A row has a step name, milliseconds and a note.
/// Notes say how an action ran. They never hold typed text, element names or the request.
package final class DesktopTiming: @unchecked Sendable {
    package struct Row: Equatable {
        package var step: String
        package var ms: Double
        package var note: String
    }

    /// The shortcut press, which every total counts from.
    package let started: Date
    /// When the user's last word ended, if known. A typed request has none.
    package var lastWord: Date?
    private let clock: () -> Date
    private let lock = NSLock()
    private var stored: [Row] = []

    package init(started: Date = Date(), clock: @escaping () -> Date = { Date() }) {
        self.started = started
        self.clock = clock
    }

    package var rows: [Row] { lock.lock(); defer { lock.unlock() }; return stored }

    package func add(_ step: String, ms: Double, note: String = "") {
        lock.lock(); stored.append(Row(step: step, ms: ms, note: note)); lock.unlock()
    }

    package func add(_ step: String, since start: Date, note: String = "") {
        add(step, ms: clock().timeIntervalSince(start) * 1000, note: note)
    }

    /// The table for the log. `path` says how the request ran ("fast path, no model call", "Anthropic claude-sonnet-5-5").
    package func table(path: String, result: String) -> String {
        let now = clock()
        var out = "Desktop agent request [\(path)]\n"
        out += Self.pad("step", 34) + Self.lpad("ms", 8) + "  note\n"
        for row in rows { out += Self.pad(row.step, 34) + Self.lpad(String(format: "%.0f", row.ms), 8) + (row.note.isEmpty ? "" : "  " + row.note) + "\n" }
        out += Self.pad("total (from shortcut)", 34) + Self.lpad(String(format: "%.0f", now.timeIntervalSince(started) * 1000), 8) + "\n"
        if let lastWord { out += Self.pad("total (from last word)", 34) + Self.lpad(String(format: "%.0f", now.timeIntervalSince(lastWord) * 1000), 8) + "\n" }
        out += "result: \(result)"
        return out
    }

    /// The table cut at line breaks into parts of at most `limit` characters, each with its own heading, and `footer` on the last one.
    package func tableParts(path: String, result: String, footer: String, limit: Int = 800) -> [String] {
        let lines = table(path: path, result: result).split(separator: "\n", omittingEmptySubsequences: false).map(String.init) + [footer]
        var parts: [String] = [], current = ""
        for line in lines {
            if !current.isEmpty, current.count + line.count + 1 > limit { parts.append(current); current = "" }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { parts.append(current) }
        guard parts.count > 1 else { return parts }
        return parts.enumerated().map { "Desktop agent request [\(path)] part \($0.offset + 1) of \(parts.count)\n" + $0.element }
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? String(text.prefix(width - 1)) + " " : text + String(repeating: " ", count: width - text.count)
    }

    private static func lpad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
    }
}
