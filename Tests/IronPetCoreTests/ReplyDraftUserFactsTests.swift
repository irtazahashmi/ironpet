import XCTest
@testable import IronPetCore

/// The "About the user" part of a reply draft (#680): every pinned fact, the newest other facts within the limit, no work note unless it
/// names someone in the conversation, and a line that says which names and addresses are the user's own.
@MainActor
final class ReplyDraftUserFactsTests: XCTestCase {
    private var store: EntityMemoryStore!
    private var clock = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUp() async throws {
        store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
        store.now = { [unowned self] in clock }
    }

    private func note(_ text: String, pinned: Bool = false, work: Bool = false) throws {
        clock = clock.addingTimeInterval(86_400)
        _ = try store.replace([], with: text, scope: .me, source: "chat:\(text.count)", pin: pinned, work: work).get()
    }

    private func prompt(_ conversation: String) -> String {
        let identity = store.userIdentity()
        let context = ReplyDraft.contextBlock(me: store.draftRecall(naming: conversation, bytes: 1_500),
                                              people: store.recall(.people, project: nil, bytes: 2_000, naming: conversation), tasks: [], screen: [])
        return ReplyDraft.prompt(conversation: conversation, appName: "Slack", windowTitle: "Ana Lopez", context: context, petName: "Ghost",
                                 voice: slackVoice(conversation), kind: .chat,
                                 userNames: ReplyDraft.userNames(fullName: "", configured: [], identity: identity),
                                 userAddresses: identity.identifiers)
    }

    /// The rules part as #679 builds it: a Slack rule that is on, one that is off, and a rule for another website.
    private func slackVoice(_ conversation: String) -> String {
        let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack")
        let rules = [WritingRule(text: "Short, no greeting.", scope: .app(bundleId: slack.bundleId), scopeName: "Slack", source: .user),
                     WritingRule(text: "Sign every message.", scope: .app(bundleId: slack.bundleId), scopeName: "Slack", source: .user, enabled: false),
                     WritingRule(text: "Formal and long.", scope: .website("mail.example.test"), source: .user)]
        return ReplyVoice.block(store: nil, captureEnabled: false, privacy: CapturePrivacy(), app: slack, windowTitle: "Ana Lopez", url: nil,
                                conversation: conversation, kind: .chat, rules: rules)
    }

    private static let places = ["Lisbon", "Oslo", "Quito", "Hanoi", "Accra", "Lima", "Riga", "Cusco", "Perth", "Tunis", "Dakar", "Bergen",
                                 "Krakow", "Malaga", "Nantes", "Ghent", "Turku", "Split", "Bled", "Graz", "Cork", "Lyon", "Pisa", "Bari", "Vigo",
                                 "Faro", "Braga", "Leiden", "Aarhus", "Tartu", "Kaunas", "Brno", "Pecs", "Sibiu", "Varna", "Ohrid", "Kotor",
                                 "Mostar", "Izmir", "Petra", "Aqaba", "Muscat", "Sohar", "Kandy", "Galle", "Hue", "Dalat", "Luang", "Cebu", "Iloilo"]

    // MARK: Scenario 1

    func testPinnedFactsAndTheUsersNameSurviveFiftyNewerNotes() async throws {
        store.recordUser(UserIdentity(name: "Sam Rivera", aliases: ["Sammy R"], identifiers: ["sam@example.test"]), source: "chat:a", merge: false)
        try note("Is called Sam Rivera.", pinned: true)
        try note("Was born in Porto.", pinned: true)
        // Distinct facts, since the store merges a note that restates one it has.
        for (index, place) in Self.places.enumerated() { try note("Visited \(place) in trip \(index + 1).") }

        let text = prompt("Ana Lopez\nAre you coming on Friday?")
        XCTAssertTrue(text.contains("Is called Sam Rivera."), "S1")
        XCTAssertTrue(text.contains("Was born in Porto."), "S1")
        XCTAssertTrue(text.contains("Visited \(Self.places[49]) in trip 50."), "the newest other note is there: S1")
        XCTAssertFalse(text.contains("Visited \(Self.places[0]) in trip 1."), "old notes fall out of the limit: S1")
        XCTAssertTrue(text.contains("The user is Sam Rivera."), "S1")
        XCTAssertTrue(text.contains(#"Messages from "Sam Rivera", "Sammy R", sam@example.test are the user's own."#), "S1: \(text)")
        XCTAssertTrue(text.contains("Their email addresses: sam@example.test."), "S1")
    }

    func testPinnedFactsAreNeverCutAndTheLimitCountsOnlyTheOthers() async throws {
        for index in 1...30 { try note("Pinned fact number \(index) about the user that never changes.", pinned: true) }
        try note("Likes green tea.")
        let facts = store.draftRecall(naming: "", bytes: 100)
        for index in 1...30 { XCTAssertTrue(facts.contains("Pinned fact number \(index) about"), "S1") }
        XCTAssertTrue(facts.contains("Likes green tea."), "the pinned facts do not use up the limit: S1")
        let lines = facts.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].contains("Pinned fact number 1 "), "pinned facts come first, oldest first: S1")
    }

    func testTheIdentityLineIsLeftOutWhenTheIdentityIsEmpty() async {
        let text = prompt("Ana Lopez\nAre you coming on Friday?")
        XCTAssertFalse(text.contains("In chat apps they appear as"), "S1")
        XCTAssertFalse(text.contains("are the user's own. They are one person"), "S1")
        XCTAssertTrue(text.contains("The user is the person who sends this reply."), "S1")
    }

    // MARK: Scenario 4

    func testAWorkNoteStaysOutUnlessItNamesSomeoneInTheConversation() async throws {
        try note("Paid the quarterly tax bill of 2,400 euros with Ana.", work: true)
        try note("Prefers short messages.")
        _ = try store.remember("Ana Lopez is a friend from the climbing club.", scope: .people, person: "Ana Lopez", source: "chat:b").get()

        let withoutAna = prompt("Jo Park\nAre you coming on Friday?\nJo Park\nPlease say yes")
        XCTAssertFalse(withoutAna.contains("quarterly tax bill"), "S4")
        XCTAssertTrue(withoutAna.contains("Prefers short messages."), "S4")

        let withAna = prompt("Ana Lopez\nDid the payment go through?")
        XCTAssertTrue(withAna.contains("quarterly tax bill"), "S4: \(withAna)")
    }

    func testTheUsersOwnNameDoesNotCountAsSomeoneInTheConversation() async throws {
        store.recordUser(UserIdentity(name: "Sam Rivera"), source: "chat:a", merge: false)
        try note("Sam pays the office rent every month.", work: true)
        let text = prompt("Ana Lopez\nThanks Sam\nAna Lopez\nSee you, Sam")
        XCTAssertFalse(text.contains("office rent"), "S4")
    }

    func testTheMacAccountNameCountsAsTheUsersOwnBeforeMemoryKnowsIt() async throws {
        try note("Sam pays the office rent every month.", work: true)
        let conversation = "Ana Lopez\nThanks Sam\nAna Lopez\nSee you, Sam"
        XCTAssertTrue(store.draftRecall(naming: conversation, bytes: 1_500).contains("office rent"), "without own names Sam reads as someone: S4")
        XCTAssertFalse(store.draftRecall(naming: conversation, bytes: 1_500, ownNames: ["Sam Rivera"]).contains("office rent"), "S4")
    }

    func testAWorkNoteDoesNotGetInThroughALowercaseWordThatIsAlsoAName() async throws {
        try note("Paid the quarterly tax bill of 2,400 euros.", work: true)
        _ = try store.remember("Bill Chen runs the climbing club.", scope: .people, person: "Bill Chen", source: "chat:b").get()
        let text = prompt("Bill Chen\nAre you coming on Friday?")
        XCTAssertFalse(text.contains("quarterly tax bill"), "\"bill\" in the note is not Bill Chen: S4")
    }

    func testAPersonWhoSharesTheUsersFirstNameStillCounts() async throws {
        store.recordUser(UserIdentity(name: "Ana Rivera"), source: "chat:a", merge: false)
        try note("Split the rent deposit with Ana.", work: true)
        _ = try store.remember("Ana Lopez is a friend from the climbing club.", scope: .people, person: "Ana Lopez", source: "chat:b").get()
        let text = prompt("Ana Lopez\nDid the deposit go through?")
        XCTAssertTrue(text.contains("rent deposit"), "Ana Lopez is in the conversation: S4")
    }

    // MARK: Scenario 5

    func testASlackDraftAnswersAnasLastMessageAsSam() async throws {
        store.recordUser(UserIdentity(name: "Sam Rivera"), source: "chat:a", merge: false)
        let text = prompt("Sam Rivera\nI sent the slides.\nAna Lopez\nThanks! Can you share the notes too?")
        XCTAssertTrue(text.contains(#"Messages from "Sam Rivera" are the user's own."#), "S5")
        XCTAssertTrue(text.contains("Write the reply the user would send to the last message in it."), "S5")
        XCTAssertTrue(text.contains("You always write as the user, never as another person"), "S5")
        XCTAssertTrue(text.contains("Short, no greeting."), "the Slack rule is in the prompt: S5")
        XCTAssertFalse(text.contains("Sign every message."), "a switched-off rule is not: S5")
        XCTAssertFalse(text.contains("Formal and long."), "a rule for another website is not: S5")
    }
}
