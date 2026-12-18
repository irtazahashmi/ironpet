import Foundation

/// The text of one window as the reply watcher reads it.
package struct DesktopLines: Equatable {
    /// The app the lines came from (bundle id, else name), so later reads stay on that app.
    package var app: String
    package var lines: [String]

    package init(app: String, lines: [String]) {
        self.app = app
        self.lines = lines
    }
}

/// Waits for a reply to show up in a window, without any model call. It reads the window's text every 0.4 s and returns once text
/// that was not there at the start has appeared and then stayed the same for 2 s.
package enum DesktopReplyWatcher {
    package static let interval: TimeInterval = 0.4
    package static let settle: TimeInterval = 2
    package static let defaultLimit: TimeInterval = 60
    package static let maxLimit: TimeInterval = 180
    package static let minLimit: TimeInterval = 3
    /// The longest text handed to the model. Longer text keeps its end, where the reply is.
    package static let maxCharacters = 20_000

    package enum Ending: Equatable { case settled, timedOut, stopped, noWindow }

    package struct Outcome: Equatable {
        package var ending: Ending
        package var lines: [String]
        /// The user is in another app when the wait ends.
        package var leftApp: Bool
        package var limit: TimeInterval

        /// What the model reads.
        package var text: String {
            let body = lines.joined(separator: "\n")
            let shown = body.count > DesktopReplyWatcher.maxCharacters ? "…" + body.suffix(DesktopReplyWatcher.maxCharacters) : body
            var out: String
            switch ending {
            case .noWindow: return "error: no window to watch"
            case .stopped: return "stopped by the user"
            case .settled: out = "New text in the window:\n" + shown
            case .timedOut:
                out = lines.isEmpty
                    ? "No reply: no new text appeared in \(Int(limit)) seconds."
                    : "Time limit reached, the text was still changing. New text so far:\n" + shown
            }
            if leftApp { out += DesktopReplyWatcher.leftAppSentence }
            return out
        }
    }

    /// What a wait says when the user went to another app while it ran.
    package static let leftAppSentence = "\n\nThe user is in another app now. Finish with done if you can; do not act in that app."

    /// The longest wait the model asked for, kept between 3 and 180 seconds. 60 when it gave none.
    package static func limit(from value: Any?) -> TimeInterval {
        min(maxLimit, max(minLimit, DesktopToolCall.number(value) ?? defaultLimit))
    }

    /// Clocks and counters ("12s", "3 min ago") change by themselves, so digits do not count when lines are compared.
    static func key(_ line: String) -> String {
        line.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
    }

    /// `read` takes the app to read, or nil for the app in front, and returns nil when it cannot read. The first read fixes the app,
    /// so a switch to another app does not count as a reply. `sleep` and `now` are injected so a test runs without waiting.
    package static func watch(
        limit: TimeInterval,
        read: (String?) async -> DesktopLines?,
        now: () -> Date,
        sleep: (TimeInterval) async -> Void,
        shouldStop: () -> Bool
    ) async -> Outcome {
        guard let first = await read(nil) else { return Outcome(ending: .noWindow, lines: [], leftApp: false, limit: limit) }
        let before = Set(first.lines.map(key))
        let started = now()
        var new: [String] = []
        var changedAt = started
        var ending = Ending.timedOut
        while now().timeIntervalSince(started) < limit {
            await sleep(interval)
            if shouldStop() { ending = .stopped; break }
            guard let next = await read(first.app) else { continue }
            let current = next.lines.filter { !before.contains(key($0)) }
            if current.map(key) != new.map(key) { changedAt = now() }
            new = current
            if !new.isEmpty, now().timeIntervalSince(changedAt) >= settle { ending = .settled; break }
        }
        if ending != .settled, shouldStop() { ending = .stopped }
        let leftApp = await read(nil).map { $0.app != first.app } ?? false
        return Outcome(ending: ending, lines: new, leftApp: leftApp, limit: limit)
    }
}

extension DesktopReplyWatcher {
    /// Every line of text in a window, uncut and in reading order: static text, headings and text areas. Hidden nodes and password
    /// fields are skipped. Static text has no useful children, so the walk stops there.
    package static func textLines(in root: AXNode, maxNodes: Int = 6000) -> [String] {
        var out: [String] = []
        var visited = 0
        func walk(_ node: AXNode, _ depth: Int) {
            guard visited < maxNodes, depth < 60, !node.hidden else { return }
            visited += 1
            if ["StaticText", "TextArea", "Heading"].contains(node.role), node.subrole?.contains("Secure") != true,
               let value = node.value ?? (node.role == "TextArea" ? nil : node.title) {
                out += value.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            if node.role == "StaticText" { return }
            for child in node.children { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }
}
