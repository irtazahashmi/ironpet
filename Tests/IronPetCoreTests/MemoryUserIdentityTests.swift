import XCTest
@testable import IronPetCore

/// The memory scan learns who the user is: their names and addresses go on the `me` page, later mentions land there, and a person
/// page that is the user merges into it. The scan runs through an agent, so each pass here gets a canned answer.
@MainActor
final class MemoryUserIdentityTests: XCTestCase {
    private var store: EntityMemoryStore!
    private var index: MemoryIndex!
    private var reflector: MemoryReflector!
    private var threads: [String: ChatThread] = [:]
    private var captures: [StoredCapture] = []
    private var answers: [String] = []
    private var config = Config.Memory()
    private let clock = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUp() async throws {
        index = MemoryIndex(database: try Database(path: nil, migrations: AppMigrations.all))
        store = EntityMemoryStore(database: index.database, index: index)
        store.now = { [unowned self] in clock }
        reflector = MemoryReflector(store: store, index: index) { [unowned self] _, _ in
            .success(answers.isEmpty ? #"{"notes":[],"links":[]}"# : answers.removeFirst())
        }
        config.learnFromScreen = true
        reflector.config = { [unowned self] in config }
        reflector.now = { [unowned self] in clock }
        reflector.threads = { [unowned self] in threads[$0] }
        reflector.recentThreads = { [unowned self] in Array(threads.values) }
        reflector.captures = { [unowned self] in captures }
        reflector.digestAgent = { "claude" }
        reflector.petName = { "Ghost" }
    }

    private func screen(_ text: String) {
        captures = [StoredCapture(id: 1, at: clock, app: "com.apple.mail", appName: "Mail", window: "Inbox", trigger: "timer", text: text)]
    }

    private func chat(_ text: String) {
        threads["t1"] = ChatThread(id: "t1", title: "t", workspace: "/tmp", updatedAt: clock, items: [.init(kind: .user(text))], agent: "claude")
    }

    private var people: [MemoryEntity] { store.entities().filter { $0.type == .person } }

    // MARK: Scenario 1

    func testAMailInboxGivesTheUsersNameAndBothAddressesAndNoPersonPage() async throws {
        screen("Mail. Inbox. Sam Rivera <sam.rivera@example.com>. Work: sam@acme.example. From: Ana Silva, Re: invoices")
        // The model also lists the user as a person, which must not make a page.
        answers = [#"""
        {"notes":[{"scope":"people","person":"Ana Silva","text":"Sends the monthly invoices.","replaces":[]}],
         "entities":[{"name":"Sam Rivera","type":"person","identifiers":["sam@acme.example"]},{"name":"Ana Silva","type":"person"}],
         "links":[],
         "user":{"name":"Sam Rivera","aliases":[],"identifiers":["sam.rivera@example.com","sam@acme.example"]}}
        """#]
        let outcome = await reflector.reflectNow(.screen(agent: "claude"))
        XCTAssertNil(outcome.error)

        let user = store.userIdentity()
        XCTAssertEqual(user.name, "Sam Rivera")
        XCTAssertEqual(Set(user.identifiers), ["sam.rivera@example.com", "sam@acme.example"])
        XCTAssertEqual(people.map(\.name), ["Ana Silva"], "no separate person page for Sam Rivera")
        XCTAssertEqual(store.page("About me").map(\.entity.id), .success("me"), "the built-in name still finds the page")
    }

    // MARK: Scenario 2

    func testAPersonPageThatIsTheUserMergesIntoMeWithItsFactsAndLinks() async throws {
        _ = try store.remember("Reviews the Acme invoices on Fridays.", scope: .people, person: "Sam", source: "chat:old").get()
        _ = try store.remember("Pays invoices 30 days after receipt.", scope: .org, entity: "Acme", source: "chat:old").get()
        let sam = try XCTUnwrap(people.first { $0.name == "Sam" })
        store.link(from: sam.id, to: "org:acme", type: "works_at", source: "chat:old")

        chat("I'm Sam Rivera, by the way")
        answers = [#"{"notes":[],"entities":[],"links":[],"user":{"name":"Sam Rivera","aliases":["Sam"]}}"#]
        let outcome = await reflector.reflectNow(.thread("t1"))
        XCTAssertNil(outcome.error)

        XCTAssertTrue(people.isEmpty, "the Sam page is gone")
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Reviews the Acme invoices on Fridays."])
        let links = try store.links("me", type: nil).get()
        XCTAssertEqual(links.map { "\($0.from) \($0.type) \($0.to)" }, ["me works_at org:acme"])
        XCTAssertTrue(outcome.saved.contains("merged the page Sam into the user's page"), "\(outcome.saved)")
        XCTAssertEqual(store.userIdentity().name, "Sam Rivera")
    }

    // MARK: Later mentions

    func testLaterMentionsOfTheUsersNamesAndAddressesLandOnMe() async throws {
        store.recordUser(.init(name: "Sam Rivera", aliases: ["Sammy"], identifiers: ["sam@acme.example"]), source: "chat:a")

        XCTAssertEqual(store.noteMention(.init(name: "S. Rivera", type: .person, identifiers: ["SAM@acme.example"]), source: "chat:b"), .success("me"))
        XCTAssertEqual(store.noteMention(.init(name: "Sammy", type: .person), source: "chat:b"), .success("me"))
        _ = try store.remember("Prefers short emails.", scope: .people, person: "Sam Rivera", source: "chat:b").get()
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Prefers short emails."])
        XCTAssertTrue(people.isEmpty)

        // A note the model files under the user's address goes on `me` through the reflector too.
        chat("note this")
        answers = [#"""
        {"notes":[{"scope":"people","person":"Rivera","text":"Runs every morning.","replaces":[]}],
         "entities":[{"name":"Rivera","type":"person","identifiers":["sam@acme.example"]}],"links":[]}
        """#]
        _ = await reflector.reflectNow(.thread("t1"))
        XCTAssertEqual(Set(store.claims(of: "me").map(\.text)), ["Prefers short emails.", "Runs every morning."])
        XCTAssertTrue(people.isEmpty)
    }

    func testRecordUserKeepsTheFirstNameAndAddsLaterOnesAsAliases() async {
        let first = store.recordUser(.init(name: "Sam Rivera", identifiers: ["Sam@Example.com", "not an address", "a@b"]), source: "chat:a")
        XCTAssertEqual(first.added, ["Sam Rivera", "sam@example.com"])
        store.recordUser(.init(name: "Samuel Rivera", aliases: ["Sam", "PR 12"]), source: "chat:b")
        XCTAssertEqual(store.userIdentity(), .init(name: "Sam Rivera", aliases: ["Samuel Rivera", "Sam"], identifiers: ["sam@example.com"]))
        XCTAssertEqual(store.recordUser(.init(name: "sam rivera"), source: "chat:c").added, [], "nothing new")
    }

    func testAPersonPageMatchingTheUsersAddressMerges() async throws {
        _ = store.noteMention(.init(name: "S. R.", type: .person, identifiers: ["sam@acme.example"]), source: "chat:a")
        XCTAssertEqual(people.count, 1)
        let update = store.recordUser(.init(identifiers: ["sam@acme.example"]), source: "chat:b")
        XCTAssertEqual(update.merged, ["S. R."])
        XCTAssertTrue(people.isEmpty)
        XCTAssertNil(store.userIdentity().name, "an address alone names nobody")
    }

    func testAnAutomationAnswerNeverSetsTheUser() async {
        answers = [#"{"notes":[],"links":[],"user":{"name":"Ana Silva","identifiers":["ana@acme.com"]}}"#]
        _ = await reflector.reflectNow(.automation(id: "a1", name: "Mail watcher", answer: "Ana Silva wrote again", agent: "claude"))
        XCTAssertEqual(store.userIdentity(), .init())
    }

    func testOutsideTextCannotFileAPeopleNoteOnTheUser() async {
        store.recordUser(.init(name: "Sam Rivera"), source: "chat:a")
        screen("Sam Rivera likes long meetings")
        answers = [#"{"notes":[{"scope":"people","person":"Sam Rivera","text":"Likes long meetings.","replaces":[]}],"links":[]}"#]
        let outcome = await reflector.reflectNow(.screen(agent: "claude"))
        XCTAssertTrue(store.claims(of: "me").isEmpty)
        XCTAssertEqual(outcome.dropped, ["Likes long meetings. (outside text may not write me.md)"])
    }

    func testAScreenPassNamingAPersonAsTheUserLeavesTheirPage() async throws {
        _ = try store.remember("Sends the monthly invoices.", scope: .people, person: "Ana Silva", source: "chat:old").get()
        screen("Mail. Inbox. Ana Silva <ana@acme.example>")
        answers = [#"{"notes":[],"links":[],"user":{"name":"Ana Silva","identifiers":["ana@acme.example"]}}"#]
        let outcome = await reflector.reflectNow(.screen(agent: "claude"))
        XCTAssertEqual(people.map(\.name), ["Ana Silva"], "outside text never merges a page into me")
        XCTAssertEqual(store.claims(of: EntityMatcher.personID("Ana Silva")).map(\.text), ["Sends the monthly invoices."])
        XCTAssertTrue(store.claims(of: "me").isEmpty)
        XCTAssertFalse(outcome.saved.contains { $0.hasPrefix("merged") })
    }

    func testANameLearnedFromTheScreenNeverMergesAPageOnALaterChat() async throws {
        _ = try store.remember("Sends the monthly invoices.", scope: .people, person: "Ana Silva", source: "chat:old").get()
        screen("Mail. Inbox. Ana Silva")
        answers = [#"{"notes":[],"links":[],"user":{"name":"Ana Silva"}}"#]
        _ = await reflector.reflectNow(.screen(agent: "claude"))
        XCTAssertEqual(store.userIdentity().name, "Ana Silva", "the screen pass records the name")

        chat("my work address is sam@acme.example")
        answers = [#"{"notes":[],"links":[],"user":{"identifiers":["sam@acme.example"]}}"#]
        let outcome = await reflector.reflectNow(.thread("t1"))
        XCTAssertEqual(people.map(\.name), ["Ana Silva"], "only the names this chat gave can merge a page")
        XCTAssertFalse(outcome.saved.contains { $0.hasPrefix("merged") })
    }

    func testAOneWordAliasDoesNotCatchAColleagueWhoHasIt() async throws {
        XCTAssertEqual(try store.noteMention(.init(name: "Sam Lee", type: .person, aliases: ["Sam"]), source: "chat:a").get(), "person:sam lee")
        let update = store.recordUser(.init(name: "Sam Rivera", aliases: ["Sam"]), source: "chat:b")
        XCTAssertEqual(update.merged, [])
        XCTAssertEqual(people.map(\.name), ["Sam Lee"])
        XCTAssertEqual(store.noteMention(.init(name: "Sam", type: .person), source: "chat:c"), .success("person:sam lee"))
        _ = try store.remember("Owns the build server.", scope: .people, person: "Sam", source: "chat:c").get()
        XCTAssertTrue(store.claims(of: "me").isEmpty, "Sam is not the user while Sam Lee also has the name")
        XCTAssertEqual(store.noteMention(.init(name: "Sam Rivera", type: .person), source: "chat:c"), .success("me"))
    }

    // MARK: The user corrects the page

    func testTheUserSetsTheirNameAndTheWrongOneIsNotLearnedAgain() async throws {
        store.recordUser(.init(name: "Ana Silva", aliases: ["A. Silva"]), source: "screen")
        XCTAssertEqual(try store.setUserName("Sam Rivera").get(), .init(name: "Sam Rivera", aliases: ["A. Silva"], identifiers: []))
        XCTAssertEqual(store.entities().first { $0.type == .me }?.id, "me", "the page id stays")
        XCTAssertEqual(store.page("about me").map(\.entity.id), .success("me"))

        store.recordUser(.init(name: "Ana Silva"), source: "screen")
        XCTAssertEqual(store.userIdentity().aliases, ["A. Silva"], "the replaced name does not come back as an alias")
        XCTAssertEqual(store.noteMention(.init(name: "Ana Silva", type: .person), source: "chat:x"), .success("person:ana silva"))

        // Setting the name back takes it off the list of rejected values.
        XCTAssertEqual(try store.setUserName("Ana Silva").get().name, "Ana Silva")
        XCTAssertEqual(try store.setUserName("  ").get().name, nil, "an empty name clears it")
        XCTAssertEqual(store.entities().first { $0.type == .me }?.name, EntityMemoryStore.defaultUserName)
    }

    func testRenamePageOnMeSetsTheUsersName() async throws {
        let me = try XCTUnwrap(store.entities().first { $0.type == .me })
        XCTAssertEqual(try store.renamePage(me.ref, to: "Sam Rivera").get().name, "Sam Rivera")
        XCTAssertEqual(store.userIdentity().name, "Sam Rivera")
    }

    func testTheUserRemovesAWrongAliasOrAddressAndTheScanDoesNotAddItBack() async {
        store.recordUser(.init(name: "Sam Rivera", aliases: ["Sammy"], identifiers: ["sam@example.com", "ana@acme.example"]), source: "screen")
        XCTAssertTrue(store.removeFromUser("Sammy"))
        XCTAssertTrue(store.removeFromUser("ana@acme.example"))
        XCTAssertFalse(store.removeFromUser("me"), "the built-in aliases stay")
        XCTAssertFalse(store.removeFromUser("nobody"))
        XCTAssertEqual(store.userIdentity(), .init(name: "Sam Rivera", aliases: [], identifiers: ["sam@example.com"]))

        let update = store.recordUser(.init(name: "Sam Rivera", aliases: ["Sammy"], identifiers: ["ANA@acme.example"]), source: "screen")
        XCTAssertEqual(update.added, [])
        XCTAssertEqual(store.userIdentity(), .init(name: "Sam Rivera", aliases: [], identifiers: ["sam@example.com"]))

        store.forgetEverything()
        store.recordUser(.init(name: "Sam Rivera", aliases: ["Sammy"]), source: "chat:a")
        XCTAssertEqual(store.userIdentity().aliases, ["Sammy"], "Forget Everything also forgets what the user removed")
    }

    // MARK: Parsing and merging

    func testParseUser() async {
        XCTAssertEqual(MemoryReflector.parseUser(#"{"notes":[],"user":{"name":" Sam Rivera ","aliases":["Sam",""],"identifiers":["sam@x.example",3]}}"#),
                       .init(name: "Sam Rivera", aliases: ["Sam"], identifiers: ["sam@x.example"]))
        XCTAssertNil(MemoryReflector.parseUser(#"{"notes":[]}"#))
        XCTAssertNil(MemoryReflector.parseUser(#"{"notes":[],"user":{"name":""}}"#))
    }

    func testMergePagesAcceptsMeAsTheKeptPageForPersonPagesOnly() async throws {
        _ = try store.remember("Likes tea.", scope: .people, person: "Sam", source: "chat:a").get()
        _ = try store.remember("Ships weekly.", scope: .project, entity: "Lighthouse", source: "chat:a").get()
        guard case .failure = store.mergePages(["Lighthouse"], into: "me") else { return XCTFail("a project page must not merge into me") }
        guard case .failure = store.mergePages(["me"], into: "Sam") else { return XCTFail("me must not merge into another page") }
        let merge = try store.mergePages(["Sam"], into: "me").get()
        XCTAssertEqual(merge.kept.id, "me")
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Likes tea."])
        XCTAssertTrue(merge.kept.aliases.contains("Sam"))
    }
}
