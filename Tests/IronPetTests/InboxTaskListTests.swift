import IronPetCore
@testable import IronPetKit
import XCTest
@testable import IronPet

/// The Mac's Inbox as a task list (#1356): ticking and reopening, the short add form, the changes a row and the details panel make, the
/// row's accessibility, and the saved grouping. The state sits over a `TasksAPI` on a temporary database.
@MainActor
final class InboxTaskListTests: XCTestCase {
    /// Noon on a Tuesday in the local time zone, so Today, Tomorrow and "This week" are fixed.
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 12))!
    private var calendar: Calendar { .current }

    private func make() -> (InboxState, TasksAPI) {
        let api = APITestSupport.makeAPI(now: { self.now }).tasks
        return (InboxState(tasks: api, now: { self.now }), api)
    }

    private func day(_ offset: Int) -> String {
        var form = InboxEditForm()
        form.dueDate = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))
        return form.due ?? ""
    }

    @discardableResult
    private func add(_ api: TasksAPI, _ title: String, due: Int? = nil, notes: String = "", labels: [String] = []) throws -> TaskSuggestion {
        try api.add(title: title, notes: notes, due: due.map(day), labels: labels)
    }

    private func titles(_ list: InboxVisit<TaskSuggestion>.List, _ heading: String) -> [String] {
        list.groups.first { $0.title == heading }?.items.map(\.title) ?? []
    }

    // S1
    func testATickedItemStaysCrossedOutInItsGroupAndLeavesTheCounts() async throws {
        let (state, api) = make()
        let a = try add(api, "Reply to Sam", due: 0)
        try add(api, "Decide on the build", due: 0)
        try add(api, "Send the notes", due: 1)
        var list = state.list(mode: .date)
        XCTAssertEqual(state.openCount, 3)
        XCTAssertEqual(list.openCount, 3)
        let today = try XCTUnwrap(list.groups.first { $0.title == "Today" })
        XCTAssertEqual(list.count(of: today), 2)

        state.toggle(a)

        list = state.list(mode: .date)
        XCTAssertEqual(state.openCount, 2)
        XCTAssertEqual(list.openCount, 2)
        XCTAssertTrue(state.isTicked(a.id))
        XCTAssertEqual(titles(list, "Today").sorted(), ["Decide on the build", "Reply to Sam"], "the ticked row keeps its group")
        XCTAssertEqual(list.count(of: try XCTUnwrap(list.groups.first { $0.title == "Today" })), 1)
        XCTAssertEqual(list.tickedIDs, [a.id])
        XCTAssertFalse(state.resolvedToday.contains { $0.id == a.id }, "not under Resolved today during the visit")
        XCTAssertTrue(api.resolvedToday(now: now).contains { $0.id == a.id }, "the tick is written at once")

        state.end()
        XCTAssertTrue(state.resolvedToday.contains { $0.id == a.id }, "under Resolved today after leaving")
        XCTAssertFalse(state.isTicked(a.id))
        XCTAssertEqual(titles(state.list(mode: .date), "Today"), ["Decide on the build"])
    }

    // S2
    func testASecondTickReopensTheItemInTheSamePlaceWithEverythingItHad() async throws {
        let (state, api) = make()
        let item = try add(api, "Write the report", due: 1, notes: "Use the Q4 numbers", labels: ["work"])
        try add(api, "Other", due: 1)
        let before = state.list(mode: .date).groups.first { $0.title == "Tomorrow" }?.items.map(\.title)

        state.toggle(item)
        let newID = state.toggle(item)

        XCTAssertNotEqual(newID, item.id, "a reopened item is a new record")
        XCTAssertEqual(newID, InboxReopen.id(after: item.id))
        let reopened = try XCTUnwrap(api.suggestions.first { $0.id == newID })
        XCTAssertEqual([reopened.title, reopened.notes, reopened.due ?? ""], [item.title, item.notes, item.due ?? ""])
        XCTAssertEqual(reopened.labels, item.labels)
        XCTAssertEqual(reopened.sources, item.sources)
        XCTAssertEqual(state.openCount, 2)
        let list = state.list(mode: .date)
        XCTAssertEqual(list.openCount, 2)
        XCTAssertTrue(list.tickedIDs.isEmpty)
        XCTAssertEqual(list.groups.first { $0.title == "Tomorrow" }?.items.map(\.title), before, "same place")
        XCTAssertFalse(state.resolvedToday.contains { $0.id == item.id }, "the old id is not under Resolved today")
        XCTAssertFalse(state.isTicked(newID))
    }

    // S3 and S4
    func testTheShortFormAddsAnItemUnderTomorrowAndCloses() async throws {
        let (state, api) = make()
        state.startAdding()
        XCTAssertFalse(try XCTUnwrap(state.adding).canSave)
        state.adding?.form.title = "Book a room for the team day"
        state.adding?.choose(.tomorrow, now: now, calendar: calendar)

        XCTAssertTrue(state.submitAdding())

        XCTAssertNil(state.adding, "the form is closed")
        let item = try XCTUnwrap(api.suggestions.first)
        XCTAssertEqual(item.title, "Book a room for the team day")
        XCTAssertEqual(item.due, day(1))
        XCTAssertEqual(titles(state.list(mode: .date), "Tomorrow"), ["Book a room for the team day"])
    }

    func testTheDayChipsAreOneChoiceAndASecondClickClearsIt() async {
        var quick = InboxQuickAdd()
        XCTAssertNil(quick.day, "nothing is picked when the form opens")
        quick.choose(.today, now: now, calendar: calendar)
        XCTAssertEqual(quick.form.due, day(0))
        quick.choose(.tomorrow, now: now, calendar: calendar)
        XCTAssertEqual(quick.day, .tomorrow)
        XCTAssertEqual(quick.form.due, day(1))
        quick.choose(.tomorrow, now: now, calendar: calendar)
        XCTAssertNil(quick.day)
        XCTAssertNil(quick.form.due)
        quick.pick(calendar.date(byAdding: .day, value: 9, to: now)!, calendar: calendar)
        XCTAssertEqual(quick.day, .picked)
        XCTAssertEqual(quick.form.due, day(9))
    }

    func testABlankTitleCannotBeAddedAndCancelAddsNothing() async throws {
        let (state, api) = make()
        state.startAdding()
        state.adding?.form.title = "   "
        XCTAssertFalse(try XCTUnwrap(state.adding).canSave, "Add task is disabled")
        XCTAssertFalse(state.submitAdding(), "Return adds nothing")
        XCTAssertNotNil(state.adding, "the form stays")
        XCTAssertTrue(api.suggestions.isEmpty)

        state.adding?.form.title = "Typed and then cancelled"
        state.cancelAdding()
        XCTAssertNil(state.adding, "the line is back")
        XCTAssertTrue(api.suggestions.isEmpty)
    }

    func testALabelTypedInTheFormIsSavedWithTheTask() async throws {
        let (state, api) = make()
        state.startAdding()
        state.adding?.form.title = "Pay the rent"
        state.adding?.form.typedLabel = "home"
        XCTAssertTrue(state.submitAdding())
        XCTAssertEqual(api.suggestions.first?.labels, ["home"])
    }

    // S5 and S6
    func testChangingTheDueMovesTheRowAndKeepsTheItemsId() async throws {
        let (state, api) = make()
        let item = try add(api, "Reply to Sam", due: 0, notes: "Final number", labels: ["work"])
        XCTAssertEqual(titles(state.list(mode: .date), "Today"), ["Reply to Sam"])

        XCTAssertTrue(state.setDue(item, day(1)))

        let list = state.list(mode: .date)
        XCTAssertEqual(titles(list, "Tomorrow"), ["Reply to Sam"])
        XCTAssertTrue(titles(list, "Today").isEmpty)
        let moved = try XCTUnwrap(state.item(item.id))
        XCTAssertEqual(moved.id, item.id, "the panel stays on the item")
        XCTAssertEqual([moved.notes, moved.labels.first ?? ""], ["Final number", "work"])
        XCTAssertTrue(state.setDue(moved, nil))
        XCTAssertEqual(titles(state.list(mode: .date), "No due date"), ["Reply to Sam"])
    }

    func testSettingTheSameDueWritesNothing() async throws {
        let (state, api) = make()
        let item = try add(api, "Same", due: 0)
        XCTAssertFalse(state.setDue(item, day(0)))
        XCTAssertTrue(api.notes(for: item.id).isEmpty)
    }

    // S7
    func testTheInboxOpensByDateUnlessAGroupingWasSaved() async {
        let suite = makeTestDefaults("ironpet-inbox-task-list").defaults
        let saved = InboxView.groupingDefaults
        defer { InboxView.groupingDefaults = saved }
        InboxView.groupingDefaults = suite
        XCTAssertEqual(InboxView.savedGrouping, .date)
        InboxGroupingStore(defaults: suite, key: InboxGroupingStore.macKey).mode = .source
        XCTAssertEqual(InboxView.savedGrouping, .source, "the view reads the store")
        InboxGroupingStore(defaults: suite, key: InboxGroupingStore.macKey).mode = .none
        XCTAssertEqual(InboxView.savedGrouping, .none)
    }

    // S9
    func testTheRowModelLabelsTheCheckboxAndListsTheActions() async throws {
        let item = TaskSuggestion(id: "a", title: "Register the car", due: day(-1), origin: .automation(id: "agent:chat", name: "x"), created: now)
        let open = InboxRowModel(item: item, ticked: false, mode: .date, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(open.checkboxLabel, "Mark done")
        XCTAssertEqual(open.checkboxValue, "open")
        XCTAssertEqual(open.actionNames, ["Done", "Change date", "Remove", "Show details"])
        XCTAssertEqual(open.due.text, "Yesterday")
        XCTAssertTrue(open.due.overdue)
        XCTAssertTrue(open.label.contains("overdue, Yesterday"))
        let done = InboxRowModel(item: item, ticked: true, mode: .date, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(done.checkboxLabel, "Reopen")
        XCTAssertEqual(done.checkboxValue, "done")
        XCTAssertEqual(done.actionNames, ["Reopen", "Show details"])
        XCTAssertTrue(done.label.contains("done"))
    }

    func testTheSecondTextFollowsTheGrouping() async {
        let item = TaskSuggestion(id: "a", title: "T", origin: .automation(id: "agent:chat", name: "x"), created: now.addingTimeInterval(-180))
        let byDate = InboxRowModel(item: item, ticked: false, mode: .date, now: now)
        let bySource = InboxRowModel(item: item, ticked: false, mode: .source, now: now)
        XCTAssertNotEqual(byDate.secondText, bySource.secondText)
        XCTAssertTrue(bySource.secondText.contains("3"), "By source says when it arrived: \(bySource.secondText)")
    }

    // S10
    func testTitleAndDescriptionEditedInThePanelAreSavedWithAHistoryNote() async throws {
        let (state, api) = make()
        let item = try add(api, "Reply to Sam", due: 0, notes: "old")
        XCTAssertTrue(state.save(item, title: "Reply to Sam today", notes: "new text"))
        let saved = try XCTUnwrap(api.suggestions.first { $0.id == item.id })
        XCTAssertEqual([saved.title, saved.notes], ["Reply to Sam today", "new text"])
        XCTAssertEqual(saved.due, item.due)
        XCTAssertEqual(api.notes(for: item.id).count, 1, "the usual history note")
        XCTAssertEqual(api.notes(for: item.id).first?.by, "user")
    }

    func testAnEditWithNothingChangedWritesNothing() async throws {
        let (state, api) = make()
        let item = try add(api, "Reply to Sam", due: 0, notes: "keep")
        XCTAssertFalse(state.save(item, title: "Reply to Sam", notes: "keep"))
        XCTAssertFalse(state.save(item, title: "  Reply to Sam  ", notes: "keep"), "the same title with spaces is no change")
        XCTAssertFalse(state.save(item, title: "   ", notes: "keep"), "a blank title is refused")
        XCTAssertTrue(api.notes(for: item.id).isEmpty)
        XCTAssertEqual(api.suggestions.first?.title, "Reply to Sam")
    }

    func testRemoveTakesTheItemOffTheList() async throws {
        let (state, api) = make()
        let item = try add(api, "Wrong item")
        state.remove(item)
        XCTAssertTrue(api.suggestions.isEmpty)
        XCTAssertEqual(state.openCount, 0)
    }

    func testLabelsChangeThroughTheSameEditPath() async throws {
        let (state, api) = make()
        let item = try add(api, "Tag me", labels: ["a"])
        XCTAssertTrue(state.setLabels(item, ["a", "b"]))
        XCTAssertEqual(api.suggestions.first?.labels, ["a", "b"])
        XCTAssertFalse(state.setLabels(try XCTUnwrap(state.item(item.id)), ["a", "b"]))
    }

    // The origin line (text defect: "Gmail watcher watcher")
    func testTheOriginLineNeverDoublesTheWordWatcher() async throws {
        XCTAssertEqual(TaskStore.suggestedByReason("Gmail"), "Suggested by the Gmail watcher")
        XCTAssertEqual(TaskStore.suggestedByReason("Gmail watcher"), "Suggested by the Gmail watcher")
        XCTAssertEqual(TaskStore.suggestedByReason("PR Watcher "), "Suggested by the PR Watcher")
        let (_, api) = make()
        let draft = TaskSuggestion.Draft(key: "m1", title: "Reply to Sam")
        let item = try XCTUnwrap(api.suggest(SuggestTaskRequest(draft: draft, kind: .automation, sourceRef: ""), agent: .default).first)
        let stored = TaskStore.refText(["ref": "gmail", "reason": TaskStore.suggestedByReason("Gmail watcher")])
        var copy = item
        copy.sourceRef = stored
        let line = copy.originLine.plain(time: "6 min ago")
        XCTAssertEqual(line, "Suggested by the Gmail watcher, 6 min ago")
        XCTAssertFalse(line.lowercased().contains("watcher watcher"))
    }

    // S6: hover or keyboard focus shows the row buttons
    func testTheRowButtonsShowOnHoverOrFocusForAnOpenRowOnly() async {
        XCTAssertFalse(InboxRowModel.showsActions(ticked: false, hovering: false, focused: false))
        XCTAssertTrue(InboxRowModel.showsActions(ticked: false, hovering: true, focused: false))
        XCTAssertTrue(InboxRowModel.showsActions(ticked: false, hovering: false, focused: true))
        XCTAssertFalse(InboxRowModel.showsActions(ticked: true, hovering: true, focused: true), "a crossed-out row has no buttons")
    }

    // S4: Escape and Return
    func testEscapeClosesTheFormThenThePanelAndReturnAddsOnlyWithATitle() async throws {
        let (state, api) = make()
        XCTAssertEqual(state.escape(panelOpen: false), .nothing)
        XCTAssertEqual(state.escape(panelOpen: true), .closedPanel)
        state.startAdding()
        state.adding?.form.title = "Typed"
        XCTAssertEqual(state.escape(panelOpen: true), .closedForm, "the form closes before the panel")
        XCTAssertNil(state.adding)
        XCTAssertTrue(api.suggestions.isEmpty, "Escape adds nothing")
        state.startAdding()
        XCTAssertFalse(state.submitAdding(), "Return with a blank title adds nothing")
        state.adding?.form.title = "Real task"
        XCTAssertTrue(state.submitAdding())
        XCTAssertEqual(api.suggestions.map(\.title), ["Real task"])
    }

    // S9
    func testEveryActionNameMapsToOneIntent() async {
        XCTAssertEqual(InboxRowModel.intent(for: "Done"), .toggle)
        XCTAssertEqual(InboxRowModel.intent(for: "Reopen"), .toggle)
        XCTAssertEqual(InboxRowModel.intent(for: "Change date"), .changeDate)
        XCTAssertEqual(InboxRowModel.intent(for: "Remove"), .remove)
        XCTAssertEqual(InboxRowModel.intent(for: "Show details"), .show)
    }
}
