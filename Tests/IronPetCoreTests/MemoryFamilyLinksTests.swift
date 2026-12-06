import XCTest
@testable import IronPetCore

/// The user's family and close relations: the scan links them from the user's page, the person page shows what they are to the user, the
/// user's page lists them, and family facts about the user are pinned.
@MainActor
final class MemoryFamilyLinksTests: XCTestCase {
    private var store: EntityMemoryStore!
    private var index: MemoryIndex!
    private var reflector: MemoryReflector!
    private var threads: [String: ChatThread] = [:]
    private var answers: [String] = []
    private var prompts: [String] = []
    private let clock = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUp() async throws {
        index = MemoryIndex(database: try Database(path: nil, migrations: AppMigrations.all))
        store = EntityMemoryStore(database: index.database, index: index)
        store.now = { [unowned self] in clock }
        reflector = MemoryReflector(store: store, index: index) { [unowned self] prompt, _ in
            prompts.append(prompt)
            return .success(answers.isEmpty ? #"{"notes":[],"links":[]}"# : answers.removeFirst())
        }
        reflector.config = { Config.Memory() }
        reflector.now = { [unowned self] in clock }
        reflector.threads = { [unowned self] in threads[$0] }
        reflector.recentThreads = { [unowned self] in Array(threads.values) }
        reflector.digestAgent = { "claude" }
        reflector.petName = { "Ghost" }
    }

    /// One scan of a new chat in which the user says `said`, answered with `answer`.
    @discardableResult
    private func scan(_ said: String, _ answer: String) async -> MemoryReflector.Outcome {
        let id = "t\(threads.count + 1)"
        threads[id] = ChatThread(id: id, title: "t", workspace: "/tmp", updatedAt: clock,
                                 items: [.init(kind: .user(said)), .init(kind: .assistant("Noted."))], agent: "claude")
        answers = [answer]
        return await reflector.reflectNow(.thread(id))
    }

    private func familyLinks() -> [MemoryLink] {
        (try? store.links("me", type: nil).get())?.filter { FamilyRelation(rawValue: $0.type) != nil } ?? []
    }

    // MARK: Scenario 3

    func testASonNamedInChatGetsAPageLinkedToTheUserWithHisNoteAndTheUsersPageListsHim() async throws {
        let outcome = await scan("Leo is my son, he plays chess on Tuesdays", #"""
            {"notes":[{"scope":"people","person":"Leo","text":"Plays chess on Tuesdays."},
                      {"scope":"me","text":"Has a son, Leo.","work":false,"pinned":true}],
             "entities":[{"name":"Leo","type":"person"}],
             "links":[{"from":"me","type":"son","to":"Leo"}]}
            """#)
        XCTAssertNil(outcome.error)

        let leo = try store.page("Leo").get()
        XCTAssertEqual(leo.entity.type, .person)
        XCTAssertEqual(leo.claims.map(\.text), ["Plays chess on Tuesdays."])
        XCTAssertEqual(familyLinks().map { [$0.from, $0.type, $0.to] }, [["me", "son", leo.entity.id]])

        let leoPage = try XCTUnwrap(store.detail(leo.entity.id))
        XCTAssertEqual(leoPage.relationToUser, .son)
        XCTAssertEqual(leoPage.relationLabel, "Your son")
        XCTAssertTrue(leoPage.markdown.contains("Relation to you: son"), leoPage.markdown)

        let me = try XCTUnwrap(store.detail("me"))
        XCTAssertEqual(me.family.map(\.name), ["Leo"])
        XCTAssertEqual(me.family.map(\.relation), ["Son"])
        XCTAssertEqual(me.linkGroups.first?.title, "Family", "the family comes first on the user's page")
        XCTAssertTrue(me.markdown.contains("## Family\n\n- Leo (son)"), me.markdown)
        XCTAssertEqual(store.pinnedClaims(of: "me").map(\.text), ["Has a son, Leo."])
    }

    func testTheUsersOwnNameAndTheOfFormLinkTheFamilyMemberToTheUser() async throws {
        store.recordUser(UserIdentity(name: "Sam Rivera", identifiers: ["sam.rivera@example.com"]), source: "chat:x")
        await scan("Leo is my son", #"""
            {"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"Leo","type":"son_of","to":"Sam Rivera"}]}
            """#)
        let leo = try store.page("Leo").get()
        XCTAssertEqual(familyLinks().map { [$0.from, $0.type, $0.to] }, [["me", "son", leo.entity.id]])
        XCTAssertNil(store.entities().first { $0.name == "Sam Rivera" && $0.type == .person }, "the user's name is the user's page")
    }

    func testTheUserAsTheSourceOfAnOfLinkGivesTheInverseRelation() async throws {
        await scan("I am Ana's son", #"""
            {"notes":[],"entities":[{"name":"Ana Rivera","type":"person"}],"links":[{"from":"me","type":"son_of","to":"Ana Rivera"}]}
            """#)
        let ana = try store.page("Ana Rivera").get()
        XCTAssertEqual(familyLinks().map { [$0.type, $0.to] }, [["parent", ana.entity.id]])
        XCTAssertEqual(store.detail(ana.entity.id)?.relationToUser, .parent)
    }

    func testAFamilyLinkToAPageThatIsNotAPersonIsDropped() async {
        await scan("Acme is my baby", #"""
            {"notes":[{"scope":"me","text":"Founded Acme in 2019.","work":true}],
             "entities":[{"name":"Acme","type":"org"}],"links":[{"from":"me","type":"child","to":"Acme"}]}
            """#)
        XCTAssertEqual(familyLinks(), [])
        XCTAssertEqual(store.pinnedClaims(of: "me"), [], "a note naming a company is not pinned as a family fact")
    }

    func testAFamilyLinkBetweenTwoOtherPeopleIsNotTheUsersFamily() async throws {
        await scan("Leo and Ana are siblings", #"""
            {"notes":[],"entities":[{"name":"Leo","type":"person"},{"name":"Ana","type":"person"}],
             "links":[{"from":"Leo","type":"sibling","to":"Ana"}]}
            """#)
        XCTAssertEqual(familyLinks(), [])
        let leo = try store.page("Leo").get()
        XCTAssertNil(store.detail(leo.entity.id)?.relationToUser)
        XCTAssertEqual(store.detail("me")?.family, [])
    }

    func testAnAutomationAnswerLinksNoFamilyToTheUser() async {
        answers = [#"""
            {"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"me","type":"son","to":"Leo"}]}
            """#]
        await reflector.reflectNow(.automation(id: "a", name: "Inbox", answer: "Ana: my son Leo is sick today", agent: "claude"))
        XCTAssertNoThrow(try store.page("Leo").get(), "the pass ran")
        XCTAssertEqual(familyLinks(), [], "a \"my son\" in fetched mail is the writer's son")
    }

    func testAMeetingSummaryLinksNoFamilyToTheUser() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("family-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "Ana said her son Leo is sick.".write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        answers = [#"{"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"me","type":"son","to":"Leo"}]}"#]
        await reflector.reflectNow(.meeting(folder, agent: "claude"))
        XCTAssertNoThrow(try store.page("Leo").get(), "the pass ran")
        XCTAssertEqual(familyLinks(), [], "a meeting summary reports what other people said")
    }

    func testScreenTextLinksAFamilyMemberToTheUser() async throws {
        reflector.config = { var memory = Config.Memory(); memory.learnFromScreen = true; return memory }
        reflector.captures = { [unowned self] in
            [StoredCapture(id: 1, at: clock, app: "a", appName: "Messages", window: "Leo", trigger: "timer", text: "Leo: love you, mum")]
        }
        answers = [#"{"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"Leo","type":"son","to":"me"}]}"#]
        await reflector.reflectNow(.screen(agent: "claude"))
        let leo = try store.page("Leo").get()
        XCTAssertEqual(familyLinks().map { [$0.type, $0.to] }, [["son", leo.entity.id]])
    }

    func testACompanyLinkTypedParentIsNotFamily() async throws {
        await scan("Globex owns Acme", #"""
            {"notes":[],"entities":[{"name":"Acme","type":"org"},{"name":"Globex","type":"org"}],"links":[{"from":"Globex","type":"parent","to":"Acme"}]}
            """#)
        let acme = try store.page("Acme").get()
        XCTAssertEqual(store.detail(acme.entity.id)?.linkGroups.map(\.title), ["Parent (from)"])
        XCTAssertNil(store.detail(acme.entity.id)?.relationToUser)
        // A merge into the user's page can carry such a link over as it is.
        store.link(from: "me", to: acme.entity.id, type: "partner", source: "chat:x")
        XCTAssertEqual(store.detail("me")?.family, [], "a company is not family")
        XCTAssertNil(store.detail(acme.entity.id)?.relationToUser)
    }

    func testTwoRelationsToOnePersonListThemOnceOnTheUsersPage() async throws {
        await scan("Leo is my son", #"{"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"me","type":"child","to":"Leo"}]}"#)
        store.now = { [unowned self] in clock.addingTimeInterval(60) }
        await scan("Leo is my son", #"{"notes":[],"entities":[{"name":"Leo","type":"person"}],"links":[{"from":"Leo","type":"son","to":"me"}]}"#)
        XCTAssertEqual(store.detail("me")?.family.map(\.name), ["Leo"])
        XCTAssertEqual(store.detail("me")?.family.map(\.relation), ["Son"], "the newest relation")
        let leo = try store.page("Leo").get()
        XCTAssertEqual(store.detail(leo.entity.id)?.relationToUser, .son)
    }

    // MARK: Scenario 4, family part

    func testTheUsersSpouseIsPinnedOnTheUsersPage() async throws {
        await scan("My wife Jo Rivera and I just moved", #"""
            {"notes":[{"scope":"me","text":"Is married to Jo Rivera.","work":false,"pinned":true}],
             "entities":[{"name":"Jo Rivera","type":"person"}],
             "links":[{"from":"me","type":"wife","to":"Jo Rivera"}]}
            """#)
        XCTAssertEqual(store.pinnedClaims(of: "me").map(\.text), ["Is married to Jo Rivera."])
        XCTAssertTrue(store.recall(.me, project: nil, bytes: 400, naming: "").components(separatedBy: "\n")[0].contains("Is married to Jo Rivera."))
        let jo = try store.page("Jo Rivera").get()
        XCTAssertEqual(store.detail(jo.entity.id)?.relationLabel, "Your wife")
        XCTAssertEqual(store.detail("me")?.family.map(\.relation), ["Wife"])
    }

    func testAFamilyFactThatNamesTheLinkedPersonIsPinnedWhenTheAnswerLeftTheFlagOut() async throws {
        await scan("My husband Alex Moreno cooks on Sundays", #"""
            {"notes":[{"scope":"me","text":"Is married to Alex Moreno.","work":false},
                      {"scope":"me","text":"Likes green tea.","work":false}],
             "entities":[{"name":"Alex Moreno","type":"person"}],
             "links":[{"from":"Alex Moreno","type":"husband","to":"me"}]}
            """#)
        XCTAssertEqual(store.pinnedClaims(of: "me").map(\.text), ["Is married to Alex Moreno."])
    }

    func testANoteThatOnlyMentionsAFamilyMemberIsNotPinned() async throws {
        await scan("My son Will is starting school", #"""
            {"notes":[{"scope":"me","text":"Will move to Berlin next year.","work":false},
                      {"scope":"me","text":"Took Will to the dentist on Monday.","work":false}],
             "entities":[{"name":"Will","type":"person"}],
             "links":[{"from":"me","type":"son","to":"Will"}]}
            """#)
        XCTAssertEqual(store.pinnedClaims(of: "me"), [])
        XCTAssertTrue(MemoryReflector.isFamilyFact("Has two kids, Will and May.", naming: ["Will"]))
        XCTAssertTrue(MemoryReflector.isFamilyFact("Is married to Alex Moreno.", naming: ["Alex Moreno"]))
        XCTAssertTrue(MemoryReflector.isFamilyFact("Is engaged to Alex.", naming: ["Alex"]))
        XCTAssertTrue(MemoryReflector.isFamilyFact("Has a stepson, Leo.", naming: ["Leo"]))
        XCTAssertFalse(MemoryReflector.isFamilyFact("Asked Wilson about the reason for the delay.", naming: ["Wilson"]))
    }

    func testAgentsReadAFamilyLinkAsWhatThePersonIsToTheUser() async throws {
        let link = MemoryLink(type: "parent", from: "me", to: "person:ana", count: 1, firstSeen: clock, lastSeen: clock, sources: [])
        XCTAssertEqual(MemoryMCP.linkJSON(link)["relationToUser"] as? String, "parent")
        let company = MemoryLink(type: "partner", from: "me", to: "org:acme", count: 1, firstSeen: clock, lastSeen: clock, sources: [])
        XCTAssertNil(MemoryMCP.linkJSON(company)["relationToUser"], "a partner company is not family")
        let work = MemoryLink(type: "works_at", from: "person:ana", to: "org:acme", count: 1, firstSeen: clock, lastSeen: clock, sources: [])
        XCTAssertNil(MemoryMCP.linkJSON(work)["relationToUser"])
    }

    func testAFamilyFactTheUserUnpinnedIsNotPinnedAgainThroughTheLink() async throws {
        let answer = #"""
            {"notes":[{"scope":"me","text":"Is married to Alex Moreno.","work":false}],
             "entities":[{"name":"Alex Moreno","type":"person"}],
             "links":[{"from":"me","type":"husband","to":"Alex Moreno"}]}
            """#
        await scan("My husband Alex Moreno", answer)
        let fact = try XCTUnwrap(store.pinnedClaims(of: "me").first)
        XCTAssertTrue(store.setPinned(fact.id, false))
        await scan("My husband Alex Moreno", answer)
        XCTAssertEqual(store.pinnedClaims(of: "me"), [])
    }

    // MARK: The prompt

    func testThePromptAsksForFamilyLinksFromMeAndKeepsPersonalFacts() async {
        await scan("Leo is my son", #"{"notes":[],"links":[]}"#)
        let prompt = try? XCTUnwrap(prompts.last)
        XCTAssertTrue(prompt?.contains(#"{"from":"me","type":"son","to":"Leo"}"#) == true)
        XCTAssertTrue(prompt?.contains("Personal facts last too") == true)
        XCTAssertTrue(prompt?.contains(#"{"from":"me","type":"wife","to":"Mia Park"}"#) == true, "the example has a family link")
        XCTAssertTrue(prompt?.contains("a person the user knows (a colleague, a friend or a family member)") == true)
    }

    // MARK: Parsing the relation

    func testRelationFormsTheModelMayWrite() async {
        func relation(_ from: String, _ type: String, _ to: String) -> String? {
            FamilyRelation.toUser(from: from, type: type, to: to).map { "\($0.person) \($0.relation.rawValue)" }
        }
        XCTAssertEqual(relation("me", "son", "leo"), "leo son")
        XCTAssertEqual(relation("leo", "son", "me"), "leo son")
        XCTAssertEqual(relation("leo", "son_of", "me"), "leo son")
        XCTAssertEqual(relation("leo", "is_son_of", "me"), "leo son")
        XCTAssertEqual(relation("me", "has_son", "leo"), "leo son")
        XCTAssertEqual(relation("leo", "has_son", "me"), "leo parent")
        XCTAssertEqual(relation("me", "son_of", "ana"), "ana parent")
        XCTAssertEqual(relation("me", "mother_of", "leo"), "leo child")
        XCTAssertEqual(relation("me", "married_to", "jo"), "jo spouse")
        XCTAssertEqual(relation("me", "mom", "ana"), "ana mother")
        XCTAssertNil(relation("me", "works_with", "leo"))
        XCTAssertNil(relation("leo", "son", "ana"), "neither end is the user")
        XCTAssertNil(relation("me", "son", "me"))
    }
}
