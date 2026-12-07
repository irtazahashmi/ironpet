import Foundation
import IronPetKit

/// The state of the form that adds an inbox item or edits an open one. The view binds to it and draws `canSave`; the rules live here so a
/// test can check them without a window.
package struct InboxEditForm: Equatable {
    /// A blank form for a new item.
    package init() {}

    /// A form filled from an open item.
    package init(item: TaskSuggestion) {
        title = item.title
        notes = item.notes
        due = item.due
        labels = item.labels
    }

    package var title = ""
    /// The description.
    package var notes = ""
    /// `yyyy-MM-dd`, or the text an item arrived with ("Friday" from a meeting) until the user picks a date. Nil is no due date.
    package var due: String?
    package var labels: [String] = []
    /// What the user has typed in the label field and not yet added.
    package var typedLabel = ""

    /// A title is required. The store checks the same rule.
    package var canSave: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // MARK: Due date

    /// The due date as a date, or nil when there is none or the text is not a `yyyy-MM-dd` date.
    package var dueDate: Date? {
        get { due.flatMap { Self.formatter.date(from: $0) } }
        set { due = newValue.map { Self.formatter.string(from: $0) } }
    }

    /// Text from a meeting that is not a date. It stays on the item until the user picks a date or clears it.
    package var dueText: String? {
        guard let due, !due.isEmpty, dueDate == nil else { return nil }
        return due
    }

    private static var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    // MARK: Labels

    /// Adds the typed label, or the one given, unless the item has it in any case. Clears the field.
    package mutating func addLabel(_ label: String? = nil) {
        let text = label ?? typedLabel
        typedLabel = ""
        labels = InboxLabels.clean(labels + [text])
    }

    package mutating func removeLabel(_ label: String) {
        labels.removeAll { InboxLabels.contains([$0], label) }
    }

    /// The labels already in use that start with what the user typed, for the suggestions under the field.
    package func suggestions(used: [String]) -> [String] {
        InboxLabels.suggestions(typed: typedLabel, used: used, chosen: labels)
    }
}

extension TaskSuggestion {
    /// Every label on `items`, once each, sorted.
    package static func labelsInUse(_ items: [TaskSuggestion]) -> [String] { InboxLabels.inUse(items.map(\.labels)) }

    /// The items that carry `label` in any case. With no label, all of them.
    package static func filter(_ items: [TaskSuggestion], label: String?) -> [TaskSuggestion] {
        guard let label, !label.isEmpty else { return items }
        return items.filter { InboxLabels.contains($0.labels, label) }
    }
}
