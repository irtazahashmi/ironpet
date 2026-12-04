import Foundation

/// Active time by app over a range, for the Time view.
package struct TimeSummary: Equatable {
    package struct Row: Equatable, Identifiable {
        package var name: String
        package var minutes: Int
        package var id: String { name }
    }

    package var since: Date
    package var until: Date
    package var totalMinutes: Int
    package var apps: [Row]

    package init(since: Date, until: Date, totalMinutes: Int, apps: [Row]) {
        self.since = since
        self.until = until
        self.totalMinutes = totalMinutes
        self.apps = apps
    }
}

/// One recurring routine a review found.
package struct ReviewRoutine: Codable, Equatable, Identifiable {
    /// Stable across weeks for the same routine, such as `review-prs`.
    package var key: String
    package var title: String
    package var minutes: Int
    /// Dated things the review saw, such as "Tuesday: 48 minutes on PR #412".
    package var evidence: [String]
    package var why: String
    package var improvement: String
    /// The inbox item filed for it, when one was.
    package var suggestionID: String?
    package var id: String { key }

    package init(key: String, title: String, minutes: Int, evidence: [String], why: String, improvement: String, suggestionID: String? = nil) {
        self.key = key
        self.title = title
        self.minutes = minutes
        self.evidence = evidence
        self.why = why
        self.improvement = improvement
        self.suggestionID = suggestionID
    }
}

/// A weekly review as kept in the Reviews list, one per week.
package struct WeeklyReviewRecord: Codable, Equatable, Identifiable {
    /// The Monday the week starts, as `yyyy-MM-dd`.
    package var id: String
    package var weekStart: Date
    package var postedAt: Date
    package var activeMinutes: Int
    package var previousMinutes: Int?
    /// The report as posted to the chat, in Markdown.
    package var report: String
    package var routines: [ReviewRoutine]

    package init(id: String, weekStart: Date, postedAt: Date, activeMinutes: Int, previousMinutes: Int? = nil, report: String, routines: [ReviewRoutine]) {
        self.id = id
        self.weekStart = weekStart
        self.postedAt = postedAt
        self.activeMinutes = activeMinutes
        self.previousMinutes = previousMinutes
        self.report = report
        self.routines = routines
    }
}

/// The weekly review and the Time view, as the UI sees them. The app wires the closures once the stores exist, so a client without
/// screen capture gets empty answers.
@MainActor
package final class ReviewAPI {
    /// The id of the built-in automation that runs the review. Its inbox items carry it as their automation origin.
    package static let automationID = "time-review"

    package init() {}

    /// Fires when a review is added or the time ledger may have changed.
    package let changes = ChangeSignal()

    /// The active-time ledger. Nil where there is no screen capture.
    package var ledger: TimeLedger?
    /// Whether screen capture is on. The review and the ledger need it.
    package var captureEnabled: () -> Bool = { false }
    /// The kept reviews, newest first.
    package var loadReviews: () -> [WeeklyReviewRecord] = { [] }
    /// The open inbox items, to find the one an "Automate this" press names.
    package var suggestions: () -> [TaskSuggestion] = { [] }
    /// Opens the active agent's chat and sends the prompt. The app wires it to the chat. `title` names the routine for a busy bubble.
    package var startChat: (_ prompt: String, _ title: String) -> Void = { _, _ in }
    /// Why the review cannot run now (screen capture is off, or no time is counted yet), for Settings. Nil when it can.
    package var reasonSource: () -> String? = { nil }
    package var unavailableReason: String? { reasonSource() }

    /// Hands an inbox item from the review to the active agent as a chat: the routine, what the review saw and its proposal. The
    /// prompt tells the agent to ask before it creates anything, and this call creates nothing. Returns false when the id is not an open
    /// item of the review.
    @discardableResult
    package func automate(_ suggestionID: String) -> Bool {
        guard let item = suggestions().first(where: { $0.id == suggestionID }), isReviewSuggestion(item) else { return false }
        startChat(AutomateHandoff.prompt(for: item), item.title)
        return true
    }

    package var now: () -> Date = Date.init
    package var calendar: () -> Calendar = { Calendar.current }
    package var projectRules: () -> [Config.Review.ProjectRule] = { [] }

    package func reviews() -> [WeeklyReviewRecord] { loadReviews() }

    /// Active time by app since the start of today.
    package func timeToday() -> TimeSummary {
        let calendar = calendar(), now = now()
        return summary(since: calendar.startOfDay(for: now), until: now)
    }

    /// Active time by app since the start of this week (Monday).
    package func timeThisWeek() -> TimeSummary {
        var calendar = calendar()
        calendar.firstWeekday = 2
        let now = now()
        let start = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
        return summary(since: start, until: now)
    }

    package func summary(since: Date, until: Date) -> TimeSummary {
        guard let ledger else { return TimeSummary(since: since, until: until, totalMinutes: 0, apps: []) }
        let report = ledger.report(since: since, until: until, groupBy: .app)
        return TimeSummary(since: since, until: until, totalMinutes: Int((report.totalSeconds / 60).rounded()),
                           apps: report.groups.map { TimeSummary.Row(name: $0.name, minutes: $0.minutes) })
    }

    /// True for an inbox item the weekly review filed, which gets the "Automate this" button.
    package func isReviewSuggestion(_ item: TaskSuggestion) -> Bool {
        if case .automation(let id, _) = item.origin { return id == Self.automationID }
        return false
    }
}

#if canImport(Combine)
import Combine

extension ReviewAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
