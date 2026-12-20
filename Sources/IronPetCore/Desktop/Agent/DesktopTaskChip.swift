import Foundation

/// The chip that shows the running task by the helper: the task cut to one line and, with Show task time on, how long it has run. It always has an x, which stops
/// the task and leaves desktop mode on. It is a card of its own kind, so it stacks below an approval or notice card.
package struct DesktopTaskChip: Equatable {
    /// The longest task text the chip shows.
    package static let maxCharacters = 48

    package var task: String
    /// How long the task has run, or nil when `desktopControl.showTaskTime` is off. The chip then shows the task text only.
    package var running: String?
    /// The x always shows.
    package let closable = true

    package static func make(task: DesktopTask, now: Date, showTime: Bool) -> DesktopTaskChip {
        let time = showTime ? runningText(seconds: now.timeIntervalSince(task.startedAt)) : nil
        // An end the model stated shows on the second line, with the time when that is on (part AY).
        let until = task.activeEnd.map { "until " + clipEnd($0) }
        let line = [time, until].compactMap { $0 }.joined(separator: ", ")
        return DesktopTaskChip(task: clip(task.text), running: line.isEmpty ? nil : line)
    }

    /// "12 min", "1 h 5 min", or "under 1 min".
    package static func runningText(seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds / 60))
        if minutes < 1 { return "under 1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func clipEnd(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > 32 ? String(flat.prefix(31)).trimmingCharacters(in: .whitespaces) + "…" : flat
    }

    static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > maxCharacters else { return flat }
        return String(flat.prefix(maxCharacters - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The card the panel draws: two lines, no buttons.
    package var card: DesktopCard { .task(task, running: running) }
}
