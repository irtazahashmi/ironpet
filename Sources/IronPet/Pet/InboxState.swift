import Foundation
import IronPetCore
import IronPetKit
import SwiftUI

/// The short "Add a task" form under the Inbox header: a title, notes, one day chip (Today, Tomorrow or a picked date) and labels. The
/// values and the checks live in `InboxEditForm`; this adds the chip choice.
struct InboxQuickAdd: Equatable {
    enum Day: Equatable { case today, tomorrow, picked }

    var form = InboxEditForm()
    /// The chip that is on. Nothing is on when the form opens.
    private(set) var day: Day?

    /// A title is required. The store checks the same rule.
    var canSave: Bool { form.canSave }

    /// Turns a day chip on, or off when it is the one already on.
    mutating func choose(_ chip: Day, now: Date = Date(), calendar: Calendar = .current) {
        if day == chip {
            day = nil
            form.due = nil
            return
        }
        let today = calendar.startOfDay(for: now)
        switch chip {
        case .today: form.dueDate = today
        case .tomorrow: form.dueDate = calendar.date(byAdding: .day, value: 1, to: today)
        case .picked: form.dueDate = form.dueDate ?? today
        }
        day = chip
    }

    /// A date from the date picker. It turns the other chips off.
    mutating func pick(_ date: Date, calendar: Calendar = .current) {
        form.dueDate = calendar.startOfDay(for: date)
        day = .picked
    }

    /// Clears the date and the chip.
    mutating func clearDay() { day = nil; form.due = nil }
}

/// What the Inbox view shows and does, apart from the drawing: the open list with the rows ticked in this visit, the short add form, and
/// the changes a row or the details panel makes. The view calls only `TasksAPI`.
@MainActor
final class InboxState: ObservableObject {
    let tasks: TasksAPI
    @Published private(set) var visit = InboxVisit<TaskSuggestion>()
    /// The short form, when it is open.
    @Published var adding: InboxQuickAdd?
    /// A sentence for the person when the last action failed.
    @Published var error: String?
    private let now: () -> Date
    private let calendar: Calendar

    init(tasks: TasksAPI, adding: Bool = false, now: @escaping () -> Date = Date.init, calendar: Calendar = .current) {
        self.tasks = tasks
        self.adding = adding ? InboxQuickAdd() : nil
        self.now = now
        self.calendar = calendar
    }

    // MARK: List

    /// The open items grouped the way `mode` says, with the rows ticked in this visit in their old places.
    func list(mode: InboxGroupingMode, label: String? = nil, search: String = "") -> InboxVisit<TaskSuggestion>.List {
        let open = TaskSuggestion.filter(tasks.suggestions, label: label).filter {
            ListSearch.matches(search, in: [$0.title, $0.notes] + $0.labels)
        }
        return visit.list(open: open, mode: mode, now: now(), calendar: calendar, kind: { $0.originKind.rawValue }, due: \.due,
                          created: \.created)
    }

    /// The "N open" in the header and the sidebar: every open item, without the ticked ones.
    var openCount: Int { tasks.suggestions.count }

    /// Resolved today without the items ticked during this visit.
    var resolvedToday: [ResolvedSuggestion] { visit.resolvedToday(tasks.resolvedToday(now: now(), calendar: calendar)) }

    func isTicked(_ id: String) -> Bool { visit.isTicked(id) }

    /// The item as the panel shows it: the open one, or the snapshot of one ticked in this visit.
    func item(_ id: String) -> TaskSuggestion? { tasks.suggestions.first { $0.id == id } ?? visit.ticked[id] }

    // MARK: Tick and reopen

    /// The checkbox. An open item is marked done at once, and stays in its place crossed out. A ticked one is reopened and takes the
    /// place of the ticked row. Returns the id the row has afterwards.
    @discardableResult
    func toggle(_ item: TaskSuggestion) -> String {
        error = nil
        do {
            if visit.isTicked(item.id) {
                let reopened = try tasks.reopen(item.id)
                visit.reopened(oldID: item.id, newItem: reopened)
                return reopened.id
            }
            try tasks.done(item.id, agent: nil)
            visit.tick(item)
        } catch {
            self.error = error.localizedDescription
        }
        return item.id
    }

    /// The person left the Inbox: the ticked rows go, and Resolved today lists them.
    func end() { visit.end(); adding = nil }

    // MARK: Changes

    /// Moves the item to another day, or clears the date with nil. The id stays, so an open panel stays on the item.
    @discardableResult
    func setDue(_ item: TaskSuggestion, _ due: String?) -> Bool {
        change(item) { $0.due = due }
    }

    /// Today or Tomorrow as `yyyy-MM-dd`.
    func day(_ offset: Int) -> String {
        var form = InboxEditForm()
        let today = calendar.startOfDay(for: now())
        form.dueDate = calendar.date(byAdding: .day, value: offset, to: today)
        return form.due ?? ""
    }

    @discardableResult
    func setLabels(_ item: TaskSuggestion, _ labels: [String]) -> Bool { change(item) { $0.labels = labels } }

    /// Saves the title and the description typed in the panel. Nothing is written when neither changed, or the title is blank.
    @discardableResult
    func save(_ item: TaskSuggestion, title: String, notes: String) -> Bool {
        change(item) { $0.title = title; $0.notes = notes }
    }

    /// Writes an edit through `tasks.edit`, which adds the usual history note. A change that leaves every field as it was writes nothing.
    private func change(_ item: TaskSuggestion, _ body: (inout InboxEditForm) -> Void) -> Bool {
        guard let current = tasks.suggestions.first(where: { $0.id == item.id }) else { return false }
        var form = InboxEditForm(item: current)
        body(&form)
        guard form.canSave else { return false }
        let title = form.title.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        let due = form.due.flatMap { $0.isEmpty ? nil : $0 }
        if title == current.title, form.notes == current.notes, due == current.due, form.labels == current.labels { return false }
        do {
            // The user's own edit: the change log names no agent.
            try tasks.edit(EditSuggestionRequest(id: current.id, title: title, notes: form.notes, due: due, labels: form.labels), agent: nil)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func remove(_ item: TaskSuggestion) {
        do { try tasks.remove(RemoveSuggestionRequest(id: item.id), agent: nil) } catch { self.error = error.localizedDescription }
    }

    // MARK: Add a task

    /// What Escape does: it closes the short form first, then the details panel.
    enum EscapeResult: Equatable { case closedForm, closedPanel, nothing }

    func escape(panelOpen: Bool) -> EscapeResult {
        if adding != nil { cancelAdding(); return .closedForm }
        return panelOpen ? .closedPanel : .nothing
    }

    func startAdding() { error = nil; adding = InboxQuickAdd() }
    func cancelAdding() { adding = nil; error = nil }

    /// Adds the typed task and closes the form. Return in the title field and the Add task button both call it. A blank title adds nothing and the form stays.
    @discardableResult
    func submitAdding() -> Bool {
        guard var quick = adding, quick.canSave else { return false }
        quick.form.addLabel()
        do {
            try tasks.add(title: quick.form.title, notes: quick.form.notes, due: quick.form.due, labels: quick.form.labels)
            adding = nil
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// What a row says and does for VoiceOver and the keyboard, worked out from the item so a test can check it without a window.
struct InboxRowModel: Equatable {
    let title: String
    let ticked: Bool
    let secondText: String
    let due: InboxDueText

    init(item: TaskSuggestion, ticked: Bool, mode: InboxGroupingMode, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) {
        title = item.title
        self.ticked = ticked
        secondText = InboxRowText.make(mode: mode, kind: item.originKind.rawValue, others: item.otherSourcesLabel, created: item.created, now: now)
        due = InboxDueText.make(item.due, now: now, calendar: calendar, locale: locale)
    }

    /// Whether the Date and Remove buttons replace the due date: for an open row with the pointer over it or the keyboard focus in it.
    static func showsActions(ticked: Bool, hovering: Bool, focused: Bool) -> Bool { !ticked && (hovering || focused) }

    /// The accessibility action for each name in `actionNames`, so the row wires exactly these.
    enum Intent: Equatable { case toggle, changeDate, remove, show }

    static func intent(for action: String) -> Intent {
        switch action {
        case "Done", "Reopen": return .toggle
        case "Change date": return .changeDate
        case "Remove": return .remove
        default: return .show
        }
    }

    /// The checkbox's label: what a press does.
    var checkboxLabel: String { ticked ? "Reopen" : "Mark done" }
    /// The checkbox's value.
    var checkboxValue: String { ticked ? "done" : "open" }

    /// The row's accessibility actions, in order. A ticked row offers Reopen and Show details only.
    var actionNames: [String] { ticked ? ["Reopen", "Show details"] : ["Done", "Change date", "Remove", "Show details"] }

    /// What VoiceOver reads for the row.
    var label: String {
        var parts = [title]
        if ticked { parts.append("done") }
        if let text = due.text { parts.append(due.overdue ? "overdue, \(text)" : "due \(text)") }
        return parts.joined(separator: ", ")
    }
}
