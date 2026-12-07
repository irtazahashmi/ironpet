import XCTest
import IronPetKit
@testable import IronPetCore

/// Adding and editing inbox items by hand (#701): the store, the labels filter, the form's rules, the agent's view of an edited item, and
/// the labels field in the sync log.
@MainActor
final class InboxEditTests: XCTestCase {
    private var database: Database!
    private var store: TaskStore!
    private var api: TasksAPI!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try await super.setUp()
        database = try Database(path: nil, migrations: AppMigrations.all)
        store = TaskStore(database: database, now: { [unowned self] in now })
        api = TasksAPI(store: store)
    }

    private func automationItem(_ title: String = "Renew the permit", due: String? = "Friday") throws -> TaskSuggestion {
        try XCTUnwrap(store.file([TaskSuggestion.Draft(key: title, title: title, due: due)], automation: "gmail-watch", name: "Gmail").first?.item)
    }

    // MARK: S1

    func testAHandAddedTaskKeepsItsTitleDescriptionDueDateAndLabels() async throws {
        let item = try store.addByHand(title: "  Register the car ", notes: "Bring the papers", due: "2026-12-07", labels: ["car", "Car", " errands "])
        XCTAssertEqual(item.title, "Register the car")
        XCTAssertEqual(item.labels, ["car", "errands"], "a label repeated in another case is one label")
        let reloaded = TaskStore(database: database, now: { self.now })
        let stored = try XCTUnwrap(reloaded.suggestions.first { $0.id == item.id })
        XCTAssertEqual(stored.title, "Register the car")
        XCTAssertEqual(stored.notes, "Bring the papers")
        XCTAssertEqual(stored.due, "2026-12-07")
        XCTAssertEqual(stored.labels, ["car", "errands"])
        XCTAssertEqual(stored.originKind, .user)
        XCTAssertEqual(stored.sources.map(\.kind), [.user])
    }

    func testMoreThanFiftyHandAddedTasksAreAllKept() async throws {
        for number in 1...55 { try store.addByHand(title: "Task \(number)") }
        XCTAssertEqual(store.suggestions.count, 55, "the cap on open items is for watchers and agents")
    }

    func testAHandAddedTitleThatIsAlreadyInTheInboxIsRefused() async throws {
        try store.addByHand(title: "Register the car")
        XCTAssertThrowsError(try store.addByHand(title: "register the car."))
        XCTAssertEqual(store.suggestions.count, 1)
    }

    // MARK: S2

    func testEditingAnAutomationsTaskChangesItsValuesAndKeepsItsSource() async throws {
        let item = try automationItem()
        now += 60
        let edited = try store.edit(item.id, title: "Renew the parking permit", notes: "Online form", due: "2026-12-09", labels: ["car"])
        XCTAssertEqual(edited.title, "Renew the parking permit")
        let stored = try XCTUnwrap(store.suggestions.first { $0.id == item.id })
        XCTAssertEqual(stored.title, "Renew the parking permit")
        XCTAssertEqual(stored.due, "2026-12-09")
        XCTAssertEqual(stored.notes, "Online form")
        XCTAssertEqual(stored.labels, ["car"])
        XCTAssertEqual(stored.sources, item.sources, "the automation stays listed as a source")
        XCTAssertEqual(stored.originKind, .automation)
        XCTAssertEqual(stored.created, item.created)
    }

    func testAnEditIsAddedToTheItemsHistoryAsANoteByTheUser() async throws {
        let item = try automationItem()
        now += 60
        try store.edit(item.id, title: "Renew the parking permit", notes: "", due: "2026-12-09", labels: ["car"])
        let notes = store.notes(for: item.id)
        XCTAssertEqual(notes.map(\.by), ["user"])
        XCTAssertEqual(notes.map(\.text), ["Changed the title, due date and labels."])
        XCTAssertEqual(notes.first?.at, now)
        let detail = TaskJSON.detail(try XCTUnwrap(store.suggestions.first), api: api)
        let history = try XCTUnwrap(detail["history"] as? [[String: Any]])
        XCTAssertEqual(history.last?["by"] as? String, "user")
    }

    func testSavingWithNothingChangedWritesNoHistory() async throws {
        let item = try automationItem(due: "2026-12-04")
        try store.edit(item.id, title: item.title, notes: item.notes, due: item.due, labels: [])
        XCTAssertTrue(store.notes(for: item.id).isEmpty)
    }

    func testAMeetingsFreeTextDueDateStaysWhenOtherFieldsChange() async throws {
        let item = try automationItem(due: "Friday")
        try store.edit(item.id, title: item.title, notes: "More detail", due: "Friday", labels: [])
        XCTAssertEqual(store.suggestions.first?.due, "Friday")
        XCTAssertThrowsError(try store.edit(item.id, title: item.title, notes: "", due: "next week", labels: []), "a new due date must be a date")
    }

    // MARK: S3

    func testClearingTheDueDateLeavesNone() async throws {
        let item = try store.addByHand(title: "Register the car", due: "2026-12-07")
        try store.edit(item.id, title: item.title, notes: "", due: nil, labels: [])
        XCTAssertNil(store.suggestions.first?.due)
        XCTAssertNil(TaskStore(database: database, now: { self.now }).suggestions.first?.due)
        try store.edit(item.id, title: item.title, notes: "", due: "2026-12-08", labels: [])
        try store.edit(item.id, title: item.title, notes: "", due: "  ", labels: [])
        XCTAssertNil(store.suggestions.first?.due, "a blank date clears it too")
    }

    // MARK: S4

    func testFilteringByALabelShowsOnlyItsTasksWhateverTheCase() async throws {
        try store.addByHand(title: "Register the car", labels: ["car"])
        try store.addByHand(title: "Fix the gate", labels: ["Home"])
        try store.addByHand(title: "Wash the car", labels: ["Car", "home"])
        try store.addByHand(title: "Call Ana")
        let items = store.suggestions
        XCTAssertEqual(TaskSuggestion.filter(items, label: "car").map(\.title), ["Register the car", "Wash the car"])
        XCTAssertEqual(TaskSuggestion.filter(items, label: "HOME").map(\.title), ["Fix the gate", "Wash the car"])
        XCTAssertEqual(TaskSuggestion.filter(items, label: nil).count, 4)
        XCTAssertEqual(TaskSuggestion.labelsInUse(items), ["car", "Home"], "each label once, in its first spelling")
    }

    func testSuggestionsStartWithWhatIsTypedAndSkipLabelsAlreadyOnTheItem() async {
        var form = InboxEditForm()
        form.labels = ["car"]
        form.typedLabel = "H"
        XCTAssertEqual(form.suggestions(used: ["car", "Home", "hobby", "work"]), ["Home", "hobby"])
        form.typedLabel = ""
        XCTAssertEqual(form.suggestions(used: ["car", "Home"]), ["Home"])
        form.addLabel("HOME")
        XCTAssertEqual(form.labels, ["car", "HOME"])
        form.addLabel("home")
        XCTAssertEqual(form.labels, ["car", "HOME"])
        form.removeLabel("Car")
        XCTAssertEqual(form.labels, ["HOME"])
    }

    // MARK: S6

    func testTheAgentListsAnEditedTaskWithItsNewValues() async throws {
        let item = try automationItem()
        try store.edit(item.id, title: "Renew the parking permit", notes: "Online form", due: "2026-12-09", labels: ["car", "city"])
        let result = TaskJSON.call(api, "list", [:], by: "agent:mcp")
        guard case .success(let value) = result, let listed = (value as? [String: Any])?["items"] as? [[String: Any]] else { return XCTFail("\(result)") }
        let entry = try XCTUnwrap(listed.first)
        XCTAssertEqual(entry["title"] as? String, "Renew the parking permit")
        XCTAssertEqual(entry["notes"] as? String, "Online form")
        XCTAssertEqual(entry["due"] as? String, "2026-12-09")
        XCTAssertEqual(entry["labels"] as? [String], ["car", "city"])
        XCTAssertEqual((entry["sources"] as? [[String: Any]])?.first?["kind"] as? String, "automation")
    }

    func testAnItemWithoutLabelsListsAnEmptyArray() async throws {
        _ = try automationItem()
        guard case .success(let value) = TaskJSON.call(api, "list", [:], by: "agent:mcp"),
              let listed = (value as? [String: Any])?["items"] as? [[String: Any]] else { return XCTFail() }
        XCTAssertEqual(listed.first?["labels"] as? [String], [])
    }

    // MARK: S7

    func testATaskWithoutATitleCannotBeSaved() async throws {
        var form = InboxEditForm()
        XCTAssertFalse(form.canSave)
        form.title = "   \n"
        XCTAssertFalse(form.canSave)
        form.title = "Register the car"
        XCTAssertTrue(form.canSave)
        XCTAssertThrowsError(try store.addByHand(title: "  "))
        let item = try automationItem()
        XCTAssertThrowsError(try store.edit(item.id, title: "", notes: "", due: nil, labels: []))
        XCTAssertEqual(store.suggestions.map(\.title), [item.title])
    }

    func testEditingAnItemThatIsGoneFails() async {
        XCTAssertThrowsError(try store.edit("missing", title: "A", notes: "", due: nil, labels: []))
    }

    func testTheFormStartsFromTheItemAndReadsItsDate() async throws {
        let item = try store.addByHand(title: "Register the car", notes: "Papers", due: "2026-12-07", labels: ["car"])
        var form = InboxEditForm(item: item)
        XCTAssertEqual(form.title, "Register the car")
        XCTAssertEqual(form.labels, ["car"])
        let date = try XCTUnwrap(form.dueDate)
        XCTAssertEqual(Calendar.current.dateComponents([.year, .month, .day], from: date), DateComponents(year: 2026, month: 12, day: 7))
        XCTAssertNil(form.dueText)
        form.due = "Friday"
        XCTAssertNil(form.dueDate)
        XCTAssertEqual(form.dueText, "Friday")
        form.dueDate = nil
        XCTAssertNil(form.due)
    }

    // MARK: S8

    private func fresh() throws -> (Database, TaskStore) {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        return (database, TaskStore(database: database, now: { self.now }))
    }

    private func sync(_ a: Database, _ b: Database) throws {
        let fromA = try a.read { try SyncLog.changes($0) }, fromB = try b.read { try SyncLog.changes($0) }
        try a.write { try SyncLog.apply($0, fromB, now: self.now) }
        try b.write { try SyncLog.apply($0, fromA, now: self.now) }
    }

    func testALabelEditArrivesOnTheOtherMacAndAConcurrentTitleEditStays() async throws {
        let (a, storeA) = try fresh(), (b, storeB) = try fresh()
        let created = try XCTUnwrap(storeA.file([.init(key: "k", title: "Renew the permit", due: "2026-12-04")], automation: "gmail-watch", name: "Gmail").first?.item)
        try sync(a, b)
        storeB.reload()
        XCTAssertEqual(storeB.suggestions.map(\.title), ["Renew the permit"])

        now += 60
        try storeA.edit(created.id, title: "Renew the permit", notes: "", due: "2026-12-04", labels: ["car", "city"])
        now += 60
        try storeB.edit(created.id, title: "Renew the parking permit", notes: "", due: "2026-12-04", labels: [])
        // B never had a label, so its edit writes no labels field and cannot overwrite A's.
        try sync(a, b)
        storeA.reload()
        storeB.reload()
        for store in [storeA, storeB] {
            let item = try XCTUnwrap(store.suggestions.first)
            XCTAssertEqual(item.labels, ["car", "city"])
            XCTAssertEqual(item.title, "Renew the parking permit")
        }
    }

    func testRemovingEveryLabelSyncsAsAnEmptyList() async throws {
        let (a, storeA) = try fresh(), (b, storeB) = try fresh()
        let created = try storeA.addByHand(title: "Register the car", labels: ["car"])
        try sync(a, b)
        storeB.reload()
        XCTAssertEqual(storeB.suggestions.first?.labels, ["car"])
        now += 60
        try storeA.edit(created.id, title: created.title, notes: "", due: nil, labels: [])
        try sync(a, b)
        storeB.reload()
        XCTAssertEqual(storeB.suggestions.first?.labels, [])
    }

    func testLabelsAreLoggedAsAJSONArrayAndOnlyForItemsThatHaveThem() async throws {
        let (a, storeA) = try fresh()
        try storeA.addByHand(title: "Register the car", labels: ["car", "city"])
        try storeA.addByHand(title: "Call Ana")
        let labels = try a.read { try SyncLog.changes($0) }.filter { $0.field == "labels" }
        XCTAssertEqual(labels.count, 1, "an item that never had a label logs no labels field")
        XCTAssertEqual(labels.first?.value, #"["car","city"]"#)
    }

    // MARK: Compatibility

    func testADraftFromAClientThatKnowsNoLabelsStillDecodes() async throws {
        let json = #"{"key":"k","title":"Reply","notes":""}"#
        let draft = try JSONDecoder().decode(TaskSuggestion.Draft.self, from: Data(json.utf8))
        XCTAssertEqual(draft.labels, [])
        let request = try JSONDecoder().decode(SuggestTaskRequest.self, from: JSONEncoder().encode(SuggestTaskRequest(draft: draft, kind: .agent, sourceRef: "{}")))
        XCTAssertEqual(request.draft, draft)
    }

    func testAMacThatSendsNoLabelsDecodesOnThePhone() async throws {
        let json = #"{"id":"a","title":"Reply","created":"2026-12-01T10:00:00Z"}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(RemoteSuggestion.self, from: Data(json.utf8)).labels, [])
        let item = try store.addByHand(title: "Register the car", labels: ["car"])
        XCTAssertEqual(RemoteSuggestion(item).labels, ["car"])
    }

    func testLabelsKeepTheirCaseAndCompareWithoutIt() async {
        XCTAssertEqual(InboxLabels.clean(["Car", "car", "  ", "Home\nOffice"]), ["Car", "Home Office"])
        XCTAssertEqual(InboxLabels.parse(InboxLabels.encode(["a/b", "c"])), ["a/b", "c"])
        XCTAssertEqual(InboxLabels.encode(["a/b"]), #"["a/b"]"#)
        XCTAssertEqual(InboxLabels.parse("not json"), [])
        XCTAssertEqual(InboxLabels.parse(nil), [])
        XCTAssertEqual(InboxLabels.clean((1...20).map { "label \($0)" }).count, InboxLabels.maxLabels)
        XCTAssertTrue(InboxLabels.contains(["Car"], "CAR"))
    }
}
