import XCTest
import IronPetKit
@testable import IronPetCore

/// Inbox items link to memory pages (#728): which names become links, which stay plain text, the Inbox list on a page, and how the links
/// follow a rename, a merge and a delete. Mentions are read from the pages as they are now, so every way an item changes is covered by
/// the same query.
@MainActor
final class InboxMentionsTests: XCTestCase {
    private var dir: URL!
    private var memory: EntityMemoryStore!
    private var store: TaskStore!
    private var api: TasksAPI!
    private var savedExport: URL!
    private var savedLegacy: URL!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try await super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-mentions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        savedExport = EntityMemoryStore.exportDirectory
        savedLegacy = LegacyMemoryFiles.directory
        EntityMemoryStore.exportDirectory = dir.appendingPathComponent("memory-export")
        LegacyMemoryFiles.directory = dir.appendingPathComponent("memory")
        memory = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
        let database = try Database(path: nil, migrations: AppMigrations.all)
        store = TaskStore(database: database, now: { [unowned self] in now })
        api = TasksAPI(store: store)
        api.linkablePages = { [unowned self] in memory.linkablePages() }
    }

    override func tearDown() async throws {
        EntityMemoryStore.exportDirectory = savedExport
        LegacyMemoryFiles.directory = savedLegacy
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    @discardableResult
    private func page(_ type: EntityType, _ name: String, aliases: [String] = [], facts: [String] = ["Is a thing"]) throws -> String {
        let id = type.rawValue + ":" + EntityMatcher.normalize(name)
        _ = try memory.importPage(id: id, type: type, name: name, identifiers: [], mentions: 3,
                                  notes: facts.map { MemoryNote(text: $0, date: nil, source: "chat:a") })
        if !aliases.isEmpty {
            try memory.database.write { try $0.execute("UPDATE memory_entities SET aliases = ? WHERE id = ?", [aliases.joined(separator: "\n"), id]) }
        }
        return id
    }

    private func words(_ text: String, _ mentions: [InboxMention]) -> [String] { mentions.map { String(text[$0.range]) } }

    // MARK: S1, S2

    func testNamesOfExistingPagesLinkAndOtherWordsStayPlain() async throws {
        let project = try page(.project, "IronPet")
        let person = try page(.person, "Aleksandar")
        let text = "For IronPet, Aleksandar needs to add feature XYZ"
        let found = api.mentions(in: text)
        XCTAssertEqual(words(text, found), ["IronPet", "Aleksandar"])
        XCTAssertEqual(found.map(\.page), [project, person])
        XCTAssertEqual(memory.entities().count, 3, "the user's page, the project and the person: nothing was created")
    }

    func testATopicPageLinksAMultiWordName() async throws {
        let topic = try page(.topic, "feature XYZ")
        let text = "For IronPet, Aleksandar needs to add feature XYZ"
        try page(.project, "IronPet")
        let found = api.mentions(in: text)
        XCTAssertEqual(words(text, found), ["IronPet", "feature XYZ"])
        XCTAssertEqual(found.last?.page, topic)
    }

    func testNamesMatchCaseInsensitivelyAndOnWholeWordsOnly() async throws {
        try page(.person, "Ana")
        XCTAssertEqual(words("ask ANA, then", api.mentions(in: "ask ANA, then")), ["ANA"])
        XCTAssertEqual(api.mentions(in: "Buy a banana for Anaconda").count, 0)
        XCTAssertEqual(words("Ana's laptop", api.mentions(in: "Ana's laptop")), ["Ana"])
    }

    func testTheLongestNameWinsWhereTwoStartAtTheSameWord() async throws {
        let long = try page(.project, "Rabbit Checkout")
        try page(.project, "Rabbit")
        let found = api.mentions(in: "Ship Rabbit Checkout today")
        XCTAssertEqual(found.map(\.page), [long])
    }

    func testThePlainWordMeDoesNotLinkToTheUsersPage() async throws {
        XCTAssertEqual(api.mentions(in: "Remind me about me").count, 0)
    }

    // MARK: S3, S4

    func testANameTwoPagesShareStaysPlainText() async throws {
        try page(.person, "Anna")
        try page(.org, "Anna")
        XCTAssertEqual(api.mentions(in: "Call Anna").count, 0)
        try page(.person, "Dana")
        XCTAssertEqual(api.mentions(in: "Call Dana").count, 1, "an unshared name still links")
    }

    func testAnAliasLinksToItsPage() async throws {
        let id = try page(.person, "Ana Petrović", aliases: ["Ana"])
        let found = api.mentions(in: "Ask Ana to review")
        XCTAssertEqual(found.map(\.page), [id])
        XCTAssertEqual(api.mentions(in: "Ask Ana Petrovic to review").map(\.page), [id], "accents fold like the matcher's names")
    }

    func testAStubPersonWithNoFactIsNotLinked() async throws {
        _ = memory.noteMention(.init(name: "Zed Quill", type: .person), source: "chat:a")
        XCTAssertEqual(api.mentions(in: "Call Zed Quill").count, 0)
    }

    // MARK: S5, S6

    func testAnItemIsOnThePageUntilItIsDoneOrResolved() async throws {
        let project = try page(.project, "IronPet")
        let open = try store.addByHand(title: "Ship IronPet 2")
        let other = try store.addByHand(title: "Buy milk")
        XCTAssertEqual(api.items(mentioning: project).map(\.id), [open.id])
        _ = other
        try store.done(open.id)
        XCTAssertEqual(api.items(mentioning: project).count, 0)

        let second = try store.addByHand(title: "Review IronPet docs")
        XCTAssertEqual(api.items(mentioning: project).map(\.id), [second.id])
        _ = try store.resolve(second.id, reason: "PR merged", by: "test")
        XCTAssertEqual(api.items(mentioning: project).count, 0)
    }

    func testNotesCountAndThePageCanBeAskedByRef() async throws {
        let project = try page(.project, "IronPet")
        let ref = try XCTUnwrap(memory.entities().first { $0.id == project }?.ref)
        let item = try store.addByHand(title: "Write the release notes", notes: "Mention IronPet and the phone")
        XCTAssertEqual(api.items(mentioning: ref).map(\.id), [item.id])
    }

    func testEditingATitleToDropANameRemovesTheItemFromThatPage() async throws {
        let person = try page(.person, "Aleksandar")
        let project = try page(.project, "IronPet")
        let item = try store.addByHand(title: "Aleksandar adds XYZ to IronPet")
        XCTAssertEqual(api.items(mentioning: person).count, 1)
        _ = try api.edit(EditSuggestionRequest(id: item.id, title: "Add XYZ to IronPet"), agent: nil)
        XCTAssertEqual(api.items(mentioning: person).count, 0)
        XCTAssertEqual(api.items(mentioning: project).count, 1)
    }

    // MARK: S7

    func testARenamedPageKeepsItsLinksAndAMergedPageLinksToTheKeptPage() async throws {
        let checkout = try page(.project, "Rabbit Checkout")
        let old = try page(.project, "Checkout v2")
        let item = try store.addByHand(title: "Fix the Checkout v2 totals")
        XCTAssertEqual(api.items(mentioning: old).map(\.id), [item.id])

        _ = try memory.mergePages([old], into: checkout).get()
        XCTAssertEqual(api.items(mentioning: checkout).map(\.id), [item.id], "the merged page's name is an alias of the kept page")
        let text = item.title
        XCTAssertEqual(api.mentions(in: text).map(\.page), [checkout])

        _ = try memory.renamePage(checkout, to: "Checkout").get()
        XCTAssertEqual(api.items(mentioning: checkout).map(\.id), [item.id], "the old name stays as an alias")
    }

    func testADeletedPagesMentionsBecomePlainText() async throws {
        let project = try page(.project, "IronPet")
        try store.addByHand(title: "Ship IronPet")
        XCTAssertTrue(memory.deletePage(project, source: MemoryNote.userSource))
        XCTAssertEqual(api.mentions(in: "Ship IronPet").count, 0)
        XCTAssertEqual(api.items(mentioning: project).count, 0)
    }

    // MARK: S8

    func testNoMatchingPageLeavesTheItemAsItIsAndCreatesNoPage() async throws {
        let before = memory.entities().count
        let item = try store.addByHand(title: "Plan the offsite with the team")
        XCTAssertEqual(api.mentions(in: item.title).count, 0)
        XCTAssertEqual(item.title, "Plan the offsite with the team")
        XCTAssertEqual(memory.entities().count, before)
    }

    func testWithoutMemoryNothingLinks() async throws {
        let bare = TasksAPI(store: store)
        XCTAssertEqual(bare.mentions(in: "Ship IronPet").count, 0)
        XCTAssertEqual(bare.items(mentioning: "project:ironpet").count, 0)
    }

    // MARK: S9

    func testEveryWayAnItemEntersOrChangesIsSeenByTheSameQuery() async throws {
        let project = try page(.project, "IronPet")
        // A watcher automation.
        _ = store.file([TaskSuggestion.Draft(key: "a", title: "Reply about IronPet")], automation: "gmail", name: "Gmail")
        // An agent through inbox_add.
        _ = store.suggest(TaskSuggestion.Draft(key: "b", title: "IronPet crashes on launch"), agent: .agent, sourceRef: "mcp")
        // The user's add form.
        let byHand = try api.add(title: "Update the IronPet icon")
        // An agent filling in notes later.
        let plain = try api.add(title: "Pay the invoice")
        _ = store.fill(plain.id, url: nil, due: nil, notes: "It is for IronPet hosting", by: .default)
        XCTAssertEqual(api.items(mentioning: project).count, 4)
        // The user's edit form drops the name.
        _ = try api.edit(EditSuggestionRequest(id: byHand.id, title: "Update the icon"), agent: nil)
        XCTAssertEqual(api.items(mentioning: project).count, 3)
    }

    func testMatchingStaysFastWithHundredsOfPagesAndItems() async throws {
        for number in 0..<300 { try page(.topic, "Topic \(number) name") }
        let target = try page(.project, "IronPet")
        for number in 0..<300 { try store.addByHand(title: "Item \(number) about topic \(number) name", notes: number % 3 == 0 ? "IronPet" : "") }
        let started = Date()
        XCTAssertEqual(api.items(mentioning: target).count, 100)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    // MARK: Display

    func testSegmentsJoinBackToTheTextAndLinksRoundTrip() async throws {
        let project = try page(.project, "project/with space & id")
        let text = "For project/with space & id, ok"
        let index = api.mentionIndex()
        let runs = index.segments(in: text)
        XCTAssertEqual(runs.map(\.text).joined(), text)
        let link = try XCTUnwrap(runs.first { $0.page != nil }.flatMap { InboxMentionLink.url(page: $0.page!) })
        XCTAssertEqual(InboxMentionLink.page(from: link), project)
        XCTAssertNil(InboxMentionLink.page(from: URL(string: "https://example.com")!))
    }

    func testMarkdownLinksTheNameAndLeavesTheRestAlone() async throws {
        let id = try page(.project, "IronPet")
        let url = try XCTUnwrap(InboxMentionLink.url(page: id)).absoluteString
        XCTAssertEqual(api.mentionIndex().markdown("a *b* IronPet\nc"), "a *b* [IronPet](\(url))\nc")
        try page(.topic, "red*blue")
        XCTAssertEqual(api.mentionIndex().markdown("see red*blue"), "see red*blue")
    }

    // MARK: Phone wire (#728)

    func testThePhoneGetsTheTitleInRunsWithPageRefs() async throws {
        let projectID = try page(.project, "IronPet")
        let personID = try page(.person, "Aleksandar")
        let item = try store.addByHand(title: "For IronPet, Aleksandar needs to add feature XYZ")
        let wire = RemoteSuggestion(item, mentions: api.mentionIndex())
        let projectRef = try XCTUnwrap(api.linkablePages().first { $0.id == projectID }?.ref)
        let personRef = try XCTUnwrap(api.linkablePages().first { $0.id == personID }?.ref)
        XCTAssertTrue(projectRef.hasPrefix("page_"))
        XCTAssertEqual(wire.titleRuns, [RemoteTextRun(text: "For "), RemoteTextRun(text: "IronPet", page: projectRef), RemoteTextRun(text: ", "),
                                        RemoteTextRun(text: "Aleksandar", page: personRef), RemoteTextRun(text: " needs to add feature XYZ")])
        XCTAssertEqual(wire.titleRuns.map(\.text).joined(), item.title, "the rest of the text is unchanged")
        XCTAssertTrue(wire.notesRuns.isEmpty)
    }

    func testAnItemWithNoMentionsSendsNoRunsAndEncodesAsBefore() async throws {
        try page(.project, "IronPet")
        let item = try store.addByHand(title: "Buy milk", notes: "Two litres")
        let wire = RemoteSuggestion(item, mentions: api.mentionIndex())
        XCTAssertTrue(wire.titleRuns.isEmpty)
        XCTAssertTrue(wire.notesRuns.isEmpty)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        XCTAssertNil(json["title_runs"])
        XCTAssertNil(json["notes_runs"])
    }

    func testNotesAreSentInRunsToo() async throws {
        let id = try page(.project, "IronPet")
        let item = try store.addByHand(title: "Plan", notes: "Ask about IronPet tomorrow")
        let wire = RemoteSuggestion(item, mentions: api.mentionIndex())
        XCTAssertTrue(wire.titleRuns.isEmpty)
        XCTAssertEqual(wire.notesRuns.map(\.text), ["Ask about ", "IronPet", " tomorrow"])
        XCTAssertEqual(wire.notesRuns.compactMap(\.page), [try XCTUnwrap(api.linkablePages().first { $0.id == id }?.ref)])
    }

    func testAMemoryPageListsOnlyTheOpenItemsThatNameIt() async throws {
        let id = try page(.project, "IronPet")
        let ref = try XCTUnwrap(api.linkablePages().first { $0.id == id }?.ref)
        let open = try store.addByHand(title: "Ship IronPet")
        let done = try store.addByHand(title: "Rename IronPet")
        try store.addByHand(title: "Buy milk")
        XCTAssertEqual(api.items(mentioning: ref).map(\.id).sorted(), [open.id, done.id].sorted())
        try api.done(done.id)
        XCTAssertEqual(api.items(mentioning: ref).map { RemoteMemoryInboxItem(id: $0.id, title: $0.title) }, [RemoteMemoryInboxItem(id: open.id, title: "Ship IronPet")])
    }
}
