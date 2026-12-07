import XCTest
@testable import IronPetKit

/// The standalone phone adds and edits inbox items with labels, and logs the edits so the next sync takes them to the Mac (#701).
final class StandaloneInboxEditTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func newDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-inbox-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return directory
    }

    private func form(_ title: String, notes: String = "", due: String? = nil, labels: [String] = []) -> InboxForm {
        InboxForm(title: title, notes: notes, due: due, labels: labels)
    }

    private func logged(_ database: StandaloneDatabase) throws -> [Change] {
        let node = try XCTUnwrap(database.nodeID)
        return try database.changes().filter { $0.nodeID == node && $0.recordType == SyncLog.inboxItem }
    }

    // MARK: S1p

    func testAnItemAddedWithTitleDescriptionDueDateAndLabelsListsWithThem() async throws {
        let inbox = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        let added = try await inbox.addByHand(form("Book the MOT", notes: "Ask for the winter tyres", due: "2026-12-24", labels: ["car", "Home"]))
        let items = try await inbox.items()
        XCTAssertEqual(items, [InboxEntry(id: added.id, title: "Book the MOT", due: "2026-12-24", notes: "Ask for the winter tyres", labels: ["car", "Home"])])
        XCTAssertTrue(added.id.hasPrefix("inbox_"))
    }

    // MARK: S7p

    func testAFormWithoutATitleCannotBeSavedOrStored() async throws {
        let inbox = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        XCTAssertFalse(form("").canSave)
        XCTAssertFalse(form("  \n ").canSave)
        XCTAssertTrue(form("x").canSave)
        do {
            _ = try await inbox.addByHand(form("   "))
            XCTFail("a blank title was stored")
        } catch let error as InboxFormError {
            XCTAssertEqual(error.message, "The title is empty.")
        }
        let items = try await inbox.items()
        XCTAssertTrue(items.isEmpty)
    }

    func testTheRulesMatchTheMacs() throws {
        XCTAssertThrowsError(try form(String(repeating: "a", count: 201)).validated())
        XCTAssertThrowsError(try form("a", notes: String(repeating: "é", count: 2049)).validated(), "4096 bytes, not characters")
        XCTAssertThrowsError(try form("a", due: "next week").validated())
        XCTAssertThrowsError(try form("a", due: "2026-13-40").validated())
        XCTAssertEqual(try form("a", due: "Friday").validated(keepingDue: "Friday").due, "Friday", "text an item arrived with stays until changed")
        XCTAssertEqual(try form("one\ntwo").validated().title, "one two")
    }

    func testALabelStillInTheFieldIsSavedWithTheForm() throws {
        var typed = form("a", labels: ["car"])
        typed.typedLabel = "  home "
        XCTAssertEqual(try typed.validated().labels, ["car", "home"])
    }

    // MARK: Editing and S3p

    func testEditingChangesEveryFieldAndKeepsTheItemInPlace() async throws {
        let inbox = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", notes: "soon", due: "2026-12-07"))
        try await inbox.deliver(QueuedInboxItem(id: "phone-2", title: "Pay rent"))
        try await inbox.edit(id: "phone-1", form("Call Anna about Oslo", notes: "before lunch", due: "2026-12-08", labels: ["work"]))
        let items = try await inbox.items()
        XCTAssertEqual(items.map(\.id), ["phone-1", "phone-2"])
        XCTAssertEqual(items[0], InboxEntry(id: "phone-1", title: "Call Anna about Oslo", due: "2026-12-08", notes: "before lunch", labels: ["work"]))
    }

    func testClearingTheDueDateLeavesNone() async throws {
        let inbox = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", due: "2026-12-07"))
        var edited = form("Call Anna", due: "2026-12-07")
        edited.due = nil
        try await inbox.edit(id: "phone-1", edited)
        let items = try await inbox.items()
        XCTAssertNil(items[0].due)
    }

    func testADoneItemCannotBeEditedAndAMissingOneSaysSo() async throws {
        let inbox = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        try await inbox.markDone(id: "phone-1")
        for id in ["phone-1", "nope"] {
            do {
                try await inbox.edit(id: id, form("Changed"))
                XCTFail("\(id) was edited")
            } catch let error as AgentError {
                XCTAssertEqual(error.message, "There is no open inbox item with that id.")
            }
        }
    }

    // MARK: The log

    func testAnEditLogsOnlyTheFieldsThatChangedAsTheUsersAndALabelsFieldAsAJSONArray() async throws {
        let database = StandaloneDatabase(directory: try newDirectory())
        let inbox = LocalInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", notes: "soon", due: "2026-12-07"))
        let before = try logged(database).count
        try await inbox.edit(id: "phone-1", form("Call Anna", notes: "soon", due: "2026-12-07", labels: ["car", "home"]))
        let added = Array(try logged(database).dropFirst(before))
        XCTAssertEqual(added.map(\.field), ["labels"])
        XCTAssertEqual(added.first?.value, #"["car","home"]"#)
        XCTAssertNil(added.first?.agentID, "the user's edit, not the agent's")

        try await inbox.edit(id: "phone-1", form("Call Anna", notes: "soon", due: nil, labels: []))
        let cleared = Array(try logged(database).dropFirst(before + 1))
        XCTAssertEqual(Set(cleared.map(\.field)), ["due", "labels"])
        XCTAssertEqual(cleared.first { $0.field == "due" }?.value, "null")
        XCTAssertEqual(cleared.first { $0.field == "labels" }?.value, "[]")
    }

    func testAnItemNeverLabelledLogsNoLabelsField() async throws {
        let database = StandaloneDatabase(directory: try newDirectory())
        let inbox = LocalInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        try await inbox.edit(id: "phone-1", form("Call Anna today"))
        XCTAssertFalse(try logged(database).contains { $0.field == "labels" })
    }

    // MARK: Sync from the other side

    func testLabelsAndEditsFromAnotherDeviceShowOnThePhone() async throws {
        let a = StandaloneDatabase(directory: try newDirectory()), b = StandaloneDatabase(directory: try newDirectory())
        let inbox = LocalInboxRemote(database: a)
        let added = try await inbox.addByHand(form("Book the MOT", labels: ["car"]))
        try b.apply(try a.changes())
        let other = LocalInboxRemote(database: b)
        let seen = try await other.items()
        XCTAssertEqual(seen.map(\.labels), [["car"]])
        XCTAssertEqual(seen.map(\.id), [added.id])

        try await other.edit(id: added.id, form("Book the MOT", notes: "winter tyres", due: "2026-12-24", labels: ["car", "home"]))
        try a.apply(try b.changes())
        let back = try await inbox.items()
        XCTAssertEqual(back, [InboxEntry(id: added.id, title: "Book the MOT", due: "2026-12-24", notes: "winter tyres", labels: ["car", "home"])])
    }

    // MARK: Existing phone data

    func testAPhoneDatabaseBeforeLabelsKeepsItsItemsAndGainsTheColumn() async throws {
        let directory = try newDirectory()
        // The inbox file an older build wrote has no `labels` key.
        let old = #"[{"id":"phone-1","title":"Call Anna","notes":"about Oslo","due":"2026-12-07","done":false}]"#
        try Data(old.utf8).write(to: directory.appendingPathComponent(StandaloneDatabase.inboxFile))
        let database = StandaloneDatabase(directory: directory)
        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertEqual(items, [InboxEntry(id: "phone-1", title: "Call Anna", due: "2026-12-07", notes: "about Oslo", labels: [])])
        let columns = try database.database.read { try $0.rows("PRAGMA table_info(standalone_inbox)").compactMap { $0[1] as? String } }
        XCTAssertTrue(columns.contains("labels"))
    }

    func testAPhoneDatabaseAtMigration633UpgradesWithItsRows() async throws {
        let file = try newDirectory().appendingPathComponent("old.db")
        let old = try Database(path: file, migrations: StandaloneDatabase.migrations.filter { $0.version <= 633 })
        try old.write { db in
            try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done) VALUES('phone-1', 'Call Anna', 'soon', '2026-12-07', 0)")
        }
        let upgraded = try Database(path: file, migrations: StandaloneDatabase.migrations)
        let row = try upgraded.read { try XCTUnwrap($0.rows("SELECT title, notes, due, labels FROM standalone_inbox").first) }
        XCTAssertEqual(row[0] as? String, "Call Anna")
        XCTAssertEqual(row[2] as? String, "2026-12-07")
        XCTAssertNil(row[3] ?? nil)
    }

    // MARK: The agent's inbox tools (S6p)

    func testTheAgentListsTheEditedTitleDescriptionDueDateAndLabels() async throws {
        let database = StandaloneDatabase(directory: try newDirectory())
        let remote = LocalInboxRemote(database: database)
        try await remote.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        try await remote.edit(id: "phone-1", form("Call Anna about Oslo", notes: "before lunch", due: "2026-12-08", labels: ["work", "calls"]))
        let inbox = PhoneInbox(store: MemoryInboxQueueStore(), remote: remote)
        let list = try await XCTUnwrap(InboxTools.all(inbox).first { $0.name == "inbox_list" }).run([:])
        XCTAssertEqual(list, "- phone-1: Call Anna about Oslo (due 2026-12-08) [labels: work, calls]\n  description: before lunch")
    }

    func testTheAgentListsAnItemWithNothingExtraOnOneLine() async throws {
        let remote = LocalInboxRemote(database: StandaloneDatabase(directory: try newDirectory()))
        try await remote.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        let inbox = PhoneInbox(store: MemoryInboxQueueStore(), remote: remote)
        let list = try await XCTUnwrap(InboxTools.all(inbox).first { $0.name == "inbox_list" }).run([:])
        XCTAssertEqual(list, "- phone-1: Call Anna")
    }

    // MARK: S4p

    func testFilteringByALabelKeepsOnlyItsItemsInAnyCase() {
        let items = [RemoteSuggestion(id: "a", title: "MOT", labels: ["car"]), RemoteSuggestion(id: "b", title: "Boiler", labels: ["home"]),
                     RemoteSuggestion(id: "c", title: "Tyres", labels: ["Car", "home"]), RemoteSuggestion(id: "d", title: "Plain")]
        XCTAssertEqual(RemoteSuggestion.filter(items, label: "car").map(\.id), ["a", "c"])
        XCTAssertEqual(RemoteSuggestion.filter(items, label: "home").map(\.id), ["b", "c"])
        XCTAssertEqual(RemoteSuggestion.filter(items, label: nil).count, 4)
        XCTAssertEqual(RemoteSuggestion.labelsInUse(items), ["car", "home"])
    }
}
