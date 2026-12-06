import XCTest
@testable import IronPetCore

/// Facts about the user that do not change: the scan pins them, recall lists them first, and a fact the user unpinned or edited is never
/// pinned by the scan again. Also the work tag the scan puts on each note on the user's page.
@MainActor
final class MemoryPinnedFactsTests: XCTestCase {
    private var store: EntityMemoryStore!
    private var index: MemoryIndex!
    private var reflector: MemoryReflector!
    private var threads: [String: ChatThread] = [:]
    /// Answers the fake agent gives, in order. Out of answers, it says there is nothing to keep.
    private var answers: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUp() async throws {
        index = MemoryIndex(database: try Database(path: nil, migrations: AppMigrations.all))
        store = EntityMemoryStore(database: index.database, index: index)
        store.now = { [unowned self] in clock }
        reflector = MemoryReflector(store: store, index: index) { [unowned self] _, _ in
            .success(answers.isEmpty ? #"{"notes":[],"links":[]}"# : answers.removeFirst())
        }
        reflector.config = { Config.Memory() }
        reflector.now = { [unowned self] in clock }
        reflector.threads = { [unowned self] in threads[$0] }
        reflector.recentThreads = { [unowned self] in Array(threads.values) }
        reflector.digestAgent = { "claude" }
        reflector.petName = { "Ghost" }
    }

    /// One scan of a new chat that answers with `answer`.
    @discardableResult
    private func scan(_ answer: String) async -> MemoryReflector.Outcome {
        let id = "t\(threads.count + 1)"
        threads[id] = ChatThread(id: id, title: "t", workspace: "/tmp", updatedAt: clock,
                                 items: [.init(kind: .user("something about me")), .init(kind: .assistant("Noted."))], agent: "claude")
        answers = [answer]
        return await reflector.reflectNow(.thread(id))
    }

    private func claim(_ text: String) -> MemoryClaim? {
        store.claims(of: "me").first { $0.text == text }
    }

    // MARK: Scenario 4

    func testTheScanPinsStableFactsAndRecallListsThemFirstAfterManyNewerNotes() async throws {
        await scan(#"""
            {"notes":[{"scope":"me","text":"Was born on 12 March 1988.","work":false,"pinned":true},
                      {"scope":"me","text":"Is married to Jo Rivera.","work":false,"pinned":true},
                      {"scope":"me","text":"Likes green tea.","work":false}]}
            """#)
        XCTAssertEqual(claim("Was born on 12 March 1988.")?.pinned, true)
        XCTAssertEqual(claim("Is married to Jo Rivera.")?.pinned, true)
        XCTAssertEqual(claim("Likes green tea.")?.pinned, false)
        XCTAssertEqual(store.pinnedClaims(of: "me").map(\.text), ["Was born on 12 March 1988.", "Is married to Jo Rivera."])

        for day in 1...40 {
            clock = clock.addingTimeInterval(86_400)
            _ = try store.remember("Note \(day) likes item \(day).", scope: .me, source: "chat:x\(day)").get()
        }
        let recalled = store.recall(.me, project: nil, bytes: 400, naming: "")
        let lines = recalled.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].contains("Was born on 12 March 1988."), recalled)
        XCTAssertTrue(lines[1].contains("Is married to Jo Rivera."), recalled)
        XCTAssertTrue(lines[2].contains("Note 40 likes item 40."), "the newest other note follows the pinned ones: \(recalled)")
        XCTAssertFalse(recalled.contains("Likes green tea."), "older unpinned notes fall out of the budget")
        XCTAssertTrue(lines.last?.hasPrefix("(") == true, "a line says how many notes were left out")
    }

    func testPinnedClaimsStayEvenWhenTheyAloneFillTheBudget() throws {
        let note = try store.remember("Has Portuguese and Canadian citizenship.", scope: .me, source: "chat:a").get()
        let pinned = try XCTUnwrap(claim(note.text))
        XCTAssertTrue(store.setPinned(pinned.id, true))
        _ = try store.remember("Likes green tea.", scope: .me, source: "chat:b").get()
        let recalled = store.recall(.me, project: nil, bytes: 10, naming: "")
        XCTAssertTrue(recalled.hasPrefix(pinned.note.line), recalled)
        XCTAssertFalse(recalled.contains("green tea"))
    }

    func testAPinThatTheScanGivesAgainPinsTheNoteAlreadyThere() async {
        await scan(#"{"notes":[{"scope":"me","text":"Was born in Porto.","work":false}]}"#)
        XCTAssertEqual(claim("Was born in Porto.")?.pinned, false)
        await scan(#"{"notes":[{"scope":"me","text":"Was born in Porto.","work":false,"pinned":true}]}"#)
        XCTAssertEqual(claim("Was born in Porto.")?.pinned, true)
        XCTAssertEqual(store.claims(of: "me").count, 1)
    }

    func testOnlyNotesOnTheUsersPageArePinned() async {
        await scan(#"{"notes":[{"scope":"org","entity":"Acme","text":"Was founded in 1999.","pinned":true,"work":true}]}"#)
        let acme = store.claims(of: "org:acme")
        XCTAssertEqual(acme.map(\.text), ["Was founded in 1999."])
        XCTAssertEqual(acme.first?.pinned, false)
        XCTAssertEqual(acme.first?.work, false)
    }

    // MARK: Scenario 5

    func testAFactTheUserUnpinnedIsNotPinnedAgainByTheNextScan() async throws {
        let answer = #"{"notes":[{"scope":"me","text":"Was born on 12 March 1988.","work":false,"pinned":true}]}"#
        await scan(answer)
        let born = try XCTUnwrap(claim("Was born on 12 March 1988."))
        XCTAssertTrue(born.pinned)
        XCTAssertTrue(store.setPinned(born.id, false))

        await scan(answer)
        XCTAssertEqual(claim("Was born on 12 March 1988.")?.pinned, false)
        // Forgotten and learned again, it comes back unpinned too.
        _ = store.forget("12 March 1988", scope: .me, source: "user")
        XCTAssertNil(claim("Was born on 12 March 1988."))
        await scan(answer)
        XCTAssertEqual(claim("Was born on 12 March 1988.")?.pinned, false)
        XCTAssertTrue(store.pinnedClaims(of: "me").isEmpty)
    }

    func testAFactTheUserEditedWhilePinnedIsNotPinnedAgainInEitherWording() async throws {
        await scan(#"{"notes":[{"scope":"me","text":"Was born in Porto, Portugal.","work":false,"pinned":true}]}"#)
        let porto = try XCTUnwrap(claim("Was born in Porto, Portugal."))
        let edited = try store.editClaim(porto.id, to: "Was born in Lisbon, Portugal.").get()
        XCTAssertTrue(edited.pinned, "an edit keeps the pin the user set")
        XCTAssertTrue(store.setPinned(edited.id, false))

        await scan(#"{"notes":[{"scope":"me","text":"Was born in Lisbon, Portugal.","work":false,"pinned":true}]}"#)
        XCTAssertEqual(claim("Was born in Lisbon, Portugal.")?.pinned, false)
        await scan(#"{"notes":[{"scope":"me","text":"Was born in Porto, Portugal.","work":false,"pinned":true}]}"#)
        XCTAssertEqual(claim("Was born in Porto, Portugal.")?.pinned, false)
        XCTAssertTrue(store.isUnpinned("Was born in Porto, Portugal.", entity: "me"))
    }

    func testCleanupMergeSkipsPinnedClaims() throws {
        _ = try store.remember("Was born on 12 March 1988.", scope: .me, source: "chat:a").get()
        _ = try store.remember("Likes green tea.", scope: .me, source: "chat:a").get()
        let born = try XCTUnwrap(claim("Was born on 12 March 1988."))
        let tea = try XCTUnwrap(claim("Likes green tea."))
        XCTAssertTrue(store.setPinned(born.id, true))
        XCTAssertThrowsError(try store.merge("me", replacing: [born.id, tea.id], with: "Likes tea.", source: "digest:merge").get())
        XCTAssertEqual(claim("Was born on 12 March 1988.")?.pinned, true)
    }

    // MARK: Scenario 6

    func testTheScanTagsEachNoteOnTheUsersPageAsWorkOrNot() async {
        await scan(#"""
            {"notes":[{"scope":"me","text":"Sam reviews the Acme invoices on Fridays.","work":true},
                      {"scope":"me","text":"Sam prefers short emails.","work":false}]}
            """#)
        XCTAssertEqual(claim("Sam reviews the Acme invoices on Fridays.")?.work, true)
        XCTAssertEqual(claim("Sam prefers short emails.")?.work, false)
    }

    func testANoteWithoutATagIsNotWorkAndAnEditKeepsTheTag() async throws {
        await scan(#"{"notes":[{"scope":"me","text":"Prefers dark mode."},{"scope":"me","text":"Owns the billing service.","work":true}]}"#)
        XCTAssertEqual(claim("Prefers dark mode.")?.work, false)
        let billing = try XCTUnwrap(claim("Owns the billing service."))
        XCTAssertEqual(try store.editClaim(billing.id, to: "Owns the billing and invoicing services.").get().work, true)
    }

    func testOldNotesDefaultToNotWork() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-pinned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ironpet.db")
        let before = try Database(path: file, migrations: AppMigrations.all.filter { $0.version < 630 })
        try before.write { db in
            try db.execute("INSERT INTO memory_entities(id, type, name, aliases, identifiers, mentions, ref) VALUES('me', 'me', 'About me', '', '', 0, 'page_aaaaaa')")
            try db.execute("INSERT INTO memory_claims(entity, text, date, sources, pinned, ref) VALUES('me', 'Uses vim.', '2026-01-01', 'chat:a', 0, 'claim_aaaaaa')")
        }
        let old = EntityMemoryStore(database: try Database(path: file, migrations: AppMigrations.all))
        XCTAssertEqual(old.claims(of: "me").map(\.text), ["Uses vim."])
        XCTAssertEqual(old.claims(of: "me").map(\.work), [false])
    }
}
