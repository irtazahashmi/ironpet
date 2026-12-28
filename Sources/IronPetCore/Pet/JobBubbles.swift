import Foundation
import IronPetKit

/// The bubbles and notification entries that the background jobs raise: the morning brief and recap, the "welcome back" summary and the
/// inbox suggestions. The Mac app's `Announcer` and the server's jobs build them here, so both show the same text.
package enum JobBubbles {
    package static let taskSuggestionsID = "task-suggestions"
    package static let digestLineLimit = 5

    // MARK: Task suggestions

    /// One info bubble for suggestions that just arrived from a meeting summary or a watcher: the count and the first title, no
    /// buttons. They stay pending until resolved in the Inbox or over MCP. Nil when there are none.
    package static func taskSuggestionsBubble(_ added: [TaskSuggestion], review: @escaping () -> Void = {}, now: Date = Date(),
                                              notificationID: String? = nil) -> BubbleDraft? {
        guard let first = added.first else { return nil }
        let title: String
        switch first.origin {
        case .meeting: title = "From your meeting"
        // The inbox scan files a meeting's items as an agent of kind meeting.
        case .automation(_, let name): title = first.originKind == .meeting ? "From your meeting" : name
        }
        let count = added.count
        return BubbleDraft(id: taskSuggestionsID, symbol: first.source.symbol, tint: .blue, title: title,
                           body: "\(count) \(count == 1 ? "item" : "items") in your inbox\n\(first.title)",
                           onTap: review, expires: now.addingTimeInterval(20), notificationID: notificationID)
    }

    /// The notification entry that keeps the suggestions after the bubble is gone. Nil when there are none.
    package static func taskSuggestionsDraft(_ added: [TaskSuggestion]) -> NotificationDraft? {
        guard let bubble = taskSuggestionsBubble(added), let first = added.first else { return nil }
        var source = NotificationItem.systemSource
        if case .automation(let id, _) = first.origin { source = id }
        let lines = added.map { "- " + $0.title }.joined(separator: "\n")
        return NotificationDraft(source: source, type: .other, title: bubble.title,
                                 summary: "\(added.count) \(added.count == 1 ? "item" : "items") in your inbox",
                                 description: lines + "\n\nAdd or skip them in the Tasks section.")
    }

    // MARK: Brief

    package static func briefID(_ kind: Brief.Kind) -> String { "digest:\(kind.rawValue)" }

    /// The notification entry of a morning brief or a day's recap from a `digest` automation.
    package static func briefDraft(_ brief: Brief, automation: Automation) -> NotificationDraft {
        NotificationDraft(source: automation.id, type: .digest, title: automation.action.title ?? brief.kind.title,
                          summary: brief.isEmpty ? "Nothing to report" : brief.lines.first.map { NotificationDraft.summary(of: $0) } ?? "",
                          description: brief.isEmpty ? "Nothing to report" : brief.lines.joined(separator: "\n"))
    }

    /// Open and a tap run `open`, which shows the brief in Notifications. Stays until the end of the day, since it comes once a day. An
    /// empty one, which only Run now shows, goes in 15 seconds.
    package static func briefBubble(_ brief: Brief, automation: Automation, now: Date, calendar: Calendar = .current,
                                    notificationID: String? = nil, open: @escaping () -> Void) -> BubbleDraft {
        var day = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        let expires: Date?
        if let seconds = automation.presentation.expiresSeconds {
            expires = now.addingTimeInterval(seconds)
        } else if brief.isEmpty {
            expires = now.addingTimeInterval(15)
        } else {
            expires = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        }
        return BubbleDraft(id: briefID(brief.kind), symbol: automation.presentation.symbol ?? brief.kind.symbol,
                           tint: brief.kind == .brief ? .orange : .indigo,
                           title: automation.action.title ?? brief.kind.title, subtitle: (brief.kind == .recap ? brief.window.start : now).formatted(day),
                           body: brief.isEmpty ? "Nothing to report" : brief.lines.prefix(4).joined(separator: "\n"),
                           actions: [.init("open", "Open", style: .primary, run: open)], onTap: open, expires: expires,
                           notificationID: notificationID)
    }

    // MARK: Welcome back

    /// "While you were away (42 min)", or "(1 h 5 min)".
    package static func awayText(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        let span = minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
        return "While you were away (\(span))"
    }

    /// A summary bubble for any digest: up to five lines, the last one "and N more" when it does not fit.
    package static func digestBubble(_ digest: ActivityDigest, id: String, title: String, subtitle: String?, petName: String,
                                     open: @escaping (ActivityDigest.Target) -> Void, showAll: @escaping () -> Void,
                                     expires: TimeInterval = 180, now: Date = Date()) -> BubbleDraft {
        let fits = digest.items.count <= digestLineLimit
        let shown = fits ? digest.items : Array(digest.items.prefix(digestLineLimit - 1))
        var lines = shown.enumerated().map { index, item in
            let line = digestLine(item, petName: petName)
            let target = item.target
            return BubbleDraft.Row(id: "line:\(index)", symbol: line.symbol, tint: line.tint, text: line.text) { if let target { open(target) } else { showAll() } }
        }
        if !fits {
            let rest = digest.items.dropFirst(shown.count).reduce(0) { $0 + $1.count }
            lines.append(BubbleDraft.Row(id: "line:more", symbol: SharedSymbols.more, tint: .secondary, text: "and \(rest) more", run: showAll))
        }
        let urgent = digest.items.contains(where: \.isUrgent)
        return BubbleDraft(id: id, symbol: urgent ? "exclamationmark.bubble.fill" : "sun.max.fill", tint: urgent ? .orange : .accent,
                           title: title, subtitle: subtitle, lines: lines, actions: [.init("show-all", "Show all", run: showAll)],
                           expires: now.addingTimeInterval(expires))
    }

    /// One line of a summary: the thing itself when there is one, a count when there are several.
    package static func digestLine(_ item: ActivityDigest.Item, petName: String) -> (symbol: String, tint: BubbleTint, text: String) {
        let n = item.count
        let first = item.events.first
        let name = first?.title ?? ""
        switch item.kind {
        case .sessionNeedsInput:
            return (SharedSymbols.approval, .orange, n == 1 ? "\(name) is waiting for you" : "\(n) agents are waiting for you")
        case .sessionFailed:
            return ("xmark.octagon.fill", .red, n == 1 ? "\(name) failed" : "\(n) agents failed")
        case .sessionDone:
            return (SharedSymbols.done, .green, n == 1 ? "\(name) finished" : "\(n) agents finished")
        case .alertOpened:
            let failing = item.isUrgent
            let symbol = n == 1 ? (first?.extra[ActivityEvent.AlertKey.symbol] ?? "bell.fill") : "bell.badge.fill"
            return (symbol, failing ? .red : .orange, n == 1 ? alertText(first) : "\(n) new alerts")
        case .alertResolved:
            return ("checkmark.seal.fill", .green, n == 1 ? "Cleared: " + alertText(first) : "\(n) alerts cleared")
        case .taskSuggested:
            return (SharedSymbols.tasks, .accent, n == 1 ? "New in your inbox: \(name)" : "\(n) new inbox items")
        case .meetingSummary:
            return ("doc.text.fill", .green, n == 1 ? "Meeting summary ready: \(name)" : "\(n) meeting summaries ready")
        case .chatFinished:
            return ("bubble.left.fill", .accent, name.isEmpty ? "\(petName) finished your task" : name)
        case .automationBubble:
            let tint: BubbleTint
            switch first?.extra[ActivityEvent.AutomationKey.tint] {
            case "good": tint = .green
            case "bad": tint = .red
            case "warn": tint = .orange
            default: tint = .cyan
            }
            guard n == 1, let first else { return ("bell.fill", .cyan, "\(n) updates from automations") }
            let detail = first.detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return ("bell.fill", tint, detail.isEmpty || detail == first.title ? first.title : "\(first.title): \(detail)")
        default:
            return ("sparkle", .secondary, n == 1 ? name : "\(n) more updates")
        }
    }

    /// "CI failed: irtaza/ironpet #84", from the alert's label and what it is about.
    private static func alertText(_ event: ActivityEvent?) -> String {
        guard let event else { return "" }
        let about = event.detail.isEmpty ? event.title : event.detail
        return event.extra[ActivityEvent.AlertKey.label].map { "\($0): \(about)" } ?? about
    }
}
