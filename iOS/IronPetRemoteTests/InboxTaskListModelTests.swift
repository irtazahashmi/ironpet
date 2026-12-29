import IronPetKit
import XCTest
@testable import IronPetRemote

/// The iPhone Inbox as a task list (#1356), over the phone's own database and over the demo Mac (the remote-client path).
@MainActor
final class InboxTaskListModelTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        let name = "inbox-task-list-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func localModel() -> InboxModel {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "none")
        let model = InboxModel(client: client, events: NoEvents(), onUnauthorized: {})
        model.local = LocalInboxSource(inbox: agent.inbox, database: agent.database)
        model.localOnly = true
        // The phone keeps the grouping in the app's defaults, which an earlier run on this simulator may have changed.
        model.grouping = .date
        return model
    }

    private func add(_ model: InboxModel, _ form: InboxForm) async throws -> RemoteSuggestion {
        let error = await model.save(form, editing: nil)
        XCTAssertNil(error)
        return try XCTUnwrap(model.items.first { $0.title == form.title })
    }

    private func group(of id: String, in model: InboxModel) -> (kind: String, index: Int)? {
        for group in model.groups { if let index = group.items.firstIndex(where: { $0.id == id }) { return (group.kind, index) } }
        return nil
    }

    private func day(_ offset: Int) -> String { InboxDueChoice.date(Calendar.current.date(byAdding: .day, value: offset, to: Date())!).text()! }

    /// S1: a tick keeps the item in place, drops the counts, and Resolved today lists it once the person leaves the tab.
    func testTickingCrossesAnItemOutInPlaceAndItJoinsResolvedTodayOnLeaving() async throws {
        let model = localModel()
        await model.reload()
        let first = try await add(model, InboxForm(title: "Call Anna", due: day(0)))
        let second = try await add(model, InboxForm(title: "Send notes", due: day(0)))
        XCTAssertEqual(model.openCount, 2)
        let before = try XCTUnwrap(group(of: first.id, in: model))

        await model.done(first)
        XCTAssertEqual(model.openCount, 1, "N open drops by one")
        XCTAssertEqual(group(of: first.id, in: model)?.index, before.index, "it stays in its place")
        XCTAssertTrue(model.isTicked(first.id))
        let list = model.list
        XCTAssertEqual(list.count(of: try XCTUnwrap(list.groups.first { $0.kind == before.kind })), 1, "the group count drops by one")
        XCTAssertTrue(model.resolvedToday.isEmpty, "not in Resolved today during the visit")
        XCTAssertEqual(InboxPhoneRow(item: first, mode: .date, groupKind: before.kind, ticked: true).checkboxLabel, "Reopen")

        await model.endVisit()
        XCTAssertNil(group(of: first.id, in: model), "the ticked row goes when the visit ends")
        XCTAssertEqual(model.resolvedToday.map(\.title), ["Call Anna"])
        XCTAssertEqual(model.items.map(\.id), [second.id])
    }

    /// S2: a second tap reopens it in the same place with its due, labels, notes and sources, and the count goes up.
    func testASecondTapReopensTheItemInTheSamePlace() async throws {
        let model = localModel()
        await model.reload()
        let item = try await add(model, InboxForm(title: "Call Anna", notes: "about Oslo", due: day(2), labels: ["work"]))
        _ = try await add(model, InboxForm(title: "Other", due: day(2)))
        let place = try XCTUnwrap(group(of: item.id, in: model))

        await model.toggle(item)
        XCTAssertTrue(model.isTicked(item.id))
        await model.toggle(item)

        let back = try XCTUnwrap(model.items.first { $0.title == "Call Anna" })
        XCTAssertEqual(back.id, InboxReopen.id(after: item.id))
        XCTAssertEqual([back.notes, back.due ?? "", back.labels.joined()], ["about Oslo", day(2), "work"])
        XCTAssertEqual(back.sources, item.sources)
        XCTAssertEqual(model.openCount, 2)
        XCTAssertFalse(model.isTicked(back.id))
        let now = try XCTUnwrap(group(of: back.id, in: model))
        XCTAssertEqual([now.kind, "\(now.index)"], [place.kind, "\(place.index)"], "same group and place")
        XCTAssertEqual(model.groups.flatMap(\.items).filter { $0.title == "Call Anna" }.count, 1, "not doubled")
        XCTAssertTrue(model.resolvedToday.isEmpty)
    }

    /// S3 and S4: the quick form saves a task under the date it picked, and a blank title cannot be added.
    func testAddingATaskForTomorrowPutsItUnderTomorrow() async throws {
        let model = localModel()
        await model.reload()
        var quick = InboxPhoneQuickAdd()
        XCTAssertFalse(quick.canAdd, "Add task is disabled while the title is blank")
        quick.title = "   "
        XCTAssertFalse(quick.canAdd)
        quick.title = "Book a room"
        XCTAssertTrue(quick.canAdd)
        quick.toggle(.tomorrow)
        let error = await model.save(quick.form(), editing: nil)
        XCTAssertNil(error)
        let item = try XCTUnwrap(model.items.first)
        XCTAssertEqual(model.groups.first { $0.items.contains { $0.id == item.id } }?.heading, "Tomorrow")
        XCTAssertEqual(model.openCount, 1)
    }

    /// An item just added or edited is where a reload puts it, with its created time and sources kept.
    func testAnAddedOrEditedItemIsWhereAReloadPutsIt() async throws {
        let model = localModel()
        await model.reload()
        let first = try await add(model, InboxForm(title: "First", due: day(3)))
        let second = try await add(model, InboxForm(title: "Second", due: day(3)))
        _ = await model.setDue(first, .date(Calendar.current.date(byAdding: .day, value: 3, to: Date())!))
        let before = model.groups.flatMap(\.items).map(\.id)
        XCTAssertEqual(before, [second.id, first.id], "the newer item is first")
        await model.reload()
        XCTAssertEqual(model.groups.flatMap(\.items).map(\.id), before)
        XCTAssertGreaterThan(model.items[0].created, Date().addingTimeInterval(-60), "it has its real created time")
    }

    /// S5 and S6: changing the due date moves the row, from the details sheet or the swipe, without opening the details.
    func testChangingTheDueDateMovesTheRow() async throws {
        let model = localModel()
        await model.reload()
        let item = try await add(model, InboxForm(title: "Pay rent", due: day(0)))
        XCTAssertEqual(model.groups.first?.heading, "Today")
        var error = await model.setDue(item, .tomorrow)
        XCTAssertNil(error)
        XCTAssertEqual(model.groups.first?.heading, "Tomorrow")
        error = await model.setDue(model.items[0], .date(Calendar.current.date(byAdding: .day, value: -3, to: Date())!))
        XCTAssertEqual(model.groups.first?.heading, "Overdue")
        error = await model.setDue(model.items[0], .none)
        XCTAssertEqual(model.groups.first?.heading, "No due date")
        XCTAssertNil(model.items[0].due)
        XCTAssertEqual(model.items[0].title, "Pay rent", "only the date changed")
    }

    /// S7: the Inbox opens By date until the person picks another grouping, which is kept.
    func testTheInboxOpensByDateAndKeepsASavedChoice() async throws {
        let store = InboxGroupingStore(key: InboxGroupingStore.phoneKey)
        let saved = UserDefaults.standard.string(forKey: InboxGroupingStore.phoneKey)
        defer { UserDefaults.standard.set(saved, forKey: InboxGroupingStore.phoneKey) }
        UserDefaults.standard.removeObject(forKey: InboxGroupingStore.phoneKey)
        let blank = InboxModel(client: IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "none"), events: NoEvents(), onUnauthorized: {})
        XCTAssertEqual(blank.grouping, .date)
        store.mode = .source
        let again = InboxModel(client: IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "none"), events: NoEvents(), onUnauthorized: {})
        XCTAssertEqual(again.grouping, .source)
    }

    /// S10: the title and the description edited in the sheet save through the phone's own edit backend.
    func testTitleAndDescriptionEditedInTheSheetSave() async throws {
        let model = localModel()
        await model.reload()
        let item = try await add(model, InboxForm(title: "Call Anna", due: day(1), labels: ["work"]))
        var form = item.form
        form.title = "Call Anna about Oslo"
        form.notes = "Ask for the venue"
        let error = await model.save(form, editing: item)
        XCTAssertNil(error)
        await model.reload()
        XCTAssertEqual([model.items[0].title, model.items[0].notes], ["Call Anna about Oslo", "Ask for the venue"])
        XCTAssertEqual([model.items[0].due ?? "", model.items[0].labels.joined()], [day(1), "work"], "the rest is kept")
        XCTAssertEqual(model.items.count, 1)
    }

    /// S11: Remove takes the item off the list, and a removed item is not in Resolved today.
    func testRemoveTakesTheItemOff() async throws {
        let model = localModel()
        await model.reload()
        let item = try await add(model, InboxForm(title: "Old"))
        await model.remove(item)
        XCTAssertTrue(model.items.isEmpty)
        await model.reload()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.resolvedToday.isEmpty)
    }

    // MARK: Demo mode, the remote-client path

    /// Demo mode ticks, reopens, dates and adds against the demo data through the client.
    func testTheDemoTicksReopensDatesAndAdds() async throws {
        let mac = DemoMac()
        defer { mac.shutdown() }
        let model = InboxModel(client: mac.makeClient(), events: NoEvents(), onUnauthorized: {})
        await model.reload()
        let count = model.openCount
        let item = try XCTUnwrap(model.items.first)

        await model.done(item)
        XCTAssertEqual(model.openCount, count - 1)
        XCTAssertTrue(model.isTicked(item.id))
        await model.reload()
        XCTAssertTrue(model.isTicked(item.id), "a reload keeps the tick for this visit")
        await model.endVisit()
        XCTAssertTrue(model.resolvedToday.contains { $0.id == item.id })

        await model.reload()
        XCTAssertFalse(model.items.contains { $0.id == item.id })
        // Ticked and reopened in one visit.
        let other = try XCTUnwrap(model.items.first)
        await model.done(other)
        await model.reopen(other.id)
        XCTAssertEqual(model.openCount, count - 1)
        let back = try XCTUnwrap(model.items.first { $0.title == other.title })
        XCTAssertEqual([back.due, back.notes], [other.due, other.notes])

        let error = await model.setDue(back, .tomorrow)
        XCTAssertNil(error)
        XCTAssertEqual(model.items.first { $0.title == other.title }?.due, InboxDueChoice.tomorrow.text())

        let added = await model.save(InboxForm(title: "Pack the demo", due: day(0)), editing: nil)
        XCTAssertNil(added)
        XCTAssertEqual(model.openCount, count)
    }
}
