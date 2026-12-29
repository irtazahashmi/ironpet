import Foundation

/// What one row of the iPhone's Inbox says, worked out from the item so a unit test can read it without drawing the row.
public struct InboxPhoneRow: Equatable {
    public var title: String
    /// The due date text, red when `overdue`. Nil when there is none, and when the group heading already says it (Today, Tomorrow).
    public var due: String?
    public var overdue: Bool
    /// The source name, or for By source the time the item arrived.
    public var detail: String
    public var ticked: Bool

    public init(item: RemoteSuggestion, mode: InboxGroupingMode, groupKind: String, ticked: Bool, now: Date = Date(), calendar: Calendar = .current,
                locale: Locale = .current, relative: ((Date, Date) -> String)? = nil) {
        title = item.title
        self.ticked = ticked
        let due = InboxDueText.make(item.due, now: now, calendar: calendar, locale: locale)
        let headingSaysIt = mode == .date && (groupKind == "due-1" || groupKind == "due-2")
        self.due = headingSaysIt ? nil : due.text
        overdue = due.overdue && !headingSaysIt
        detail = InboxRowText.make(mode: mode, kind: item.groupKind, others: item.otherSourcesLabel, created: item.created, now: now, relative: relative)
    }

    /// The label of the round checkbox.
    public var checkboxLabel: String { ticked ? "Reopen" : "Mark done" }

    /// The actions VoiceOver offers on a row.
    public static let accessibilityActions = ["Show details", "Change date", "Remove"]

    /// What VoiceOver reads for the row: the title, the state, the due date and the source.
    public var spoken: String {
        ([title, ticked ? "Done" : nil, due.map { overdue ? "Overdue, \($0)" : "Due \($0)" }, detail] as [String?]).compactMap { $0 }.joined(separator: ". ")
    }
}

/// The due choices of the swipe action and the details sheet.
public enum InboxDueChoice: Equatable, Sendable {
    case today, tomorrow, date(Date), none

    /// The `yyyy-MM-dd` text the edit backend stores, or nil for no due date.
    public func text(now: Date = Date(), calendar: Calendar = .current) -> String? {
        var form = InboxForm()
        switch self {
        case .none: return nil
        case .today: form.dueDate = now
        case .tomorrow: form.dueDate = calendar.date(byAdding: .day, value: 1, to: now)
        case .date(let date): form.dueDate = date
        }
        return form.due
    }
}

/// The state of the short "Add a task" form: a title, notes, one due choice a second tap clears, and labels.
public struct InboxPhoneQuickAdd: Equatable {
    public var title = ""
    public var notes = ""
    /// Nothing is picked when the form opens.
    public private(set) var due: InboxDueChoice?
    public var labels: [String] = []

    public init() {}

    /// Add task is off while the title is blank.
    public var canAdd: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Picks `choice`, or clears it when it is the one already picked.
    public mutating func toggle(_ choice: InboxDueChoice) {
        due = due == choice ? nil : choice
    }

    /// Sets the choice without toggling, for a date the picker changed. Nil clears it.
    public mutating func set(_ choice: InboxDueChoice?) { due = choice }

    public mutating func addLabel(_ label: String) { labels = InboxLabels.clean(labels + [label]) }

    public func form(now: Date = Date(), calendar: Calendar = .current) -> InboxForm {
        InboxForm(title: title, notes: notes, due: due?.text(now: now, calendar: calendar), labels: labels)
    }
}
