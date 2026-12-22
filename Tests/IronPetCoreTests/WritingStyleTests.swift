import XCTest
import IronPetKit
@testable import IronPetCore

/// Writing rules: the store and its tombstones, scope resolution, the one-time profile migration, the API and the draft prompt part.
final class WritingStyleTests: XCTestCase {
    private var folder: URL!
    private var database: Database!
    private var store: WritingStyleStore!
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack")
    private let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("writing-style-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        database = try Database(path: folder.appendingPathComponent("ironpet.db"), migrations: WritingStyleStore.migrations)
        store = WritingStyleStore(database: database)
    }

    override func tearDown() {
        store = nil
        database = nil
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private var slackScope: WritingRuleScope { .app(bundleId: slack.bundleId) }

    private func voice(app: CaptureApp, url: String? = nil, rules: [WritingRule]? = nil) -> String {
        ReplyVoice.block(store: nil, captureEnabled: false, privacy: CapturePrivacy(), app: app, windowTitle: nil, url: url,
                         conversation: "Ana: are you free?", kind: .chat, rules: rules ?? store.rules(), now: t0)
    }

    private func prompt(app: CaptureApp, url: String? = nil, kind: ReplyKind = .chat, tone: String = "Short and friendly.") -> String {
        ReplyDraft.prompt(conversation: "Ana: are you free?", appName: app.name, windowTitle: nil, context: "", petName: "Ghost", tone: tone,
                          voice: voice(app: app, url: url), kind: kind)
    }

    // MARK: Store

    func testRulesSurviveANewStoreOverTheSameDatabase() throws {
        let rule = try store.add("No greeting", scope: slackScope, scopeName: "Slack", source: .sent, now: t0)
        let again = WritingStyleStore(database: database)
        XCTAssertEqual(again.rules(), [rule])
        XCTAssertEqual(rule.scopeName, "Slack")
        XCTAssertTrue(rule.id.hasPrefix("wr_"))
        XCTAssertEqual(rule.created, t0)
        XCTAssertEqual(rule.updated, t0)
        XCTAssertTrue(rule.enabled)
        XCTAssertFalse(rule.edited)
    }

    func testEditSetsEditedAndUpdatedAndToggleKeepsTheText() throws {
        let rule = try store.add("No greeting", scope: slackScope, source: .sent, now: t0)
        let edited = try store.edit(rule.id, text: "  No greeting, ever  ", now: t0.addingTimeInterval(60))
        XCTAssertEqual(edited.text, "No greeting, ever")
        XCTAssertTrue(edited.edited)
        XCTAssertEqual(edited.updated, t0.addingTimeInterval(60))
        XCTAssertEqual(edited.created, t0)
        let off = try store.setEnabled(rule.id, false, now: t0.addingTimeInterval(120))
        XCTAssertFalse(off.enabled)
        XCTAssertEqual(off.text, "No greeting, ever")
        XCTAssertThrowsError(try store.edit(rule.id, text: "   ")) { XCTAssertEqual($0 as? WritingStyleError, .empty) }
        XCTAssertThrowsError(try store.setEnabled("wr_missing", true)) { XCTAssertEqual($0 as? WritingStyleError, .notFound("wr_missing")) }
    }

    func testTheSameTextTwiceInOneScopeIsADuplicateButAnotherScopeIsFine() throws {
        try store.add("No greeting", scope: slackScope, source: .user)
        XCTAssertThrowsError(try store.add("no greeting.", scope: slackScope, source: .sent)) {
            guard case .duplicate = $0 as? WritingStyleError else { return XCTFail("\($0)") }
        }
        XCTAssertNoThrow(try store.add("No greeting", scope: .all, source: .user))
        XCTAssertEqual(store.rules().count, 2)
    }

    // MARK: Tombstones (scenario 4)

    func testADeletedRuleIsRejectedWhenLearningOffersItAgainInTheSameScope() throws {
        let rule = try store.add("No greeting in Slack", scope: slackScope, source: .edits, now: t0)
        try store.delete(rule.id, now: t0.addingTimeInterval(10))
        XCTAssertTrue(store.rules().isEmpty)
        XCTAssertEqual(store.tombstones(), [WritingRuleTombstone(id: rule.id, scope: slackScope, text: "no greeting in slack", deleted: t0.addingTimeInterval(10))])
        XCTAssertTrue(store.isDeleted("  No  greeting in SLACK. ", scope: slackScope))
        XCTAssertFalse(store.isDeleted("No greeting in Slack", scope: .all), "a tombstone holds only for its scope")
        XCTAssertFalse(store.isDeleted("No greeting in Slack", scope: .app(bundleId: "com.other.chat")))
        for source in [WritingRuleSource.edits, .sent] {
            XCTAssertThrowsError(try store.add("No greeting in Slack", scope: slackScope, source: source)) {
                XCTAssertEqual($0 as? WritingStyleError, .deleted)
            }
        }
        XCTAssertTrue(store.rules().isEmpty)
    }

    func testTheUserCanAddADeletedRuleBackByHand() throws {
        let rule = try store.add("No greeting", scope: slackScope, source: .sent)
        try store.delete(rule.id)
        let back = try store.add("No greeting", scope: slackScope, source: .user)
        XCTAssertEqual(back.source, .user)
        XCTAssertFalse(store.isDeleted("No greeting", scope: slackScope))
    }

    // MARK: Scope

    func testABrowserPageIsItsHostAndAnyOtherWindowIsItsApp() {
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: safari.bundleId, url: "https://www.Mail.example.com/inbox?x=1"), .website("mail.example.com"))
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: safari.bundleId, url: nil), .app("com.apple.safari"))
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: safari.bundleId, url: ""), .app("com.apple.safari"))
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: "com.google.Chrome", url: "chrome://newtab"), .app("com.google.chrome"),
                       "only an http(s) page is a website")
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: slack.bundleId, url: "https://example.slack.com/archives/1"), .app("com.tinyspeck.slackmacgap"),
                       "an address in a non-browser app does not make a website scope")
        XCTAssertEqual(WritingRuleScope.website(host: "https://www.example.com/path"), .website("example.com"))
        XCTAssertEqual(WritingRuleScope.website(host: "Docs.Example.com"), .website("docs.example.com"))
        XCTAssertNil(WritingRuleScope.website(host: "  "))
        for scope: WritingRuleScope in [.all, .app("com.tinyspeck.slackmacgap"), .website("mail.example.com")] {
            XCTAssertEqual(WritingRuleScope(stored: scope.description), scope)
        }
        XCTAssertNil(WritingRuleScope(stored: "planet:mars"))
    }

    func testEnabledRulesAreTheScopesFirstThenAllAppsAndNeverAnotherScope() throws {
        let all = try store.add("Write in English with colleagues", scope: .all, source: .user, now: t0)
        let own = try store.add("No greeting", scope: slackScope, source: .sent, now: t0.addingTimeInterval(1))
        try store.add("Sign with Alex", scope: .website("mail.example.com"), source: .sent, now: t0.addingTimeInterval(2))
        XCTAssertEqual(store.enabledRules(for: slackScope).map(\.id), [own.id, all.id])
        XCTAssertEqual(store.enabledRules(for: .app(bundleId: "com.other.chat")).map(\.id), [all.id])
        XCTAssertEqual(store.enabledRules(for: .all).map(\.id), [all.id])
    }

    // MARK: Prompt part (scenarios 2, 5, 7)

    func testARuleTurnedOffIsNotInTheSlackPromptButTheOtherSlackAndAllAppsRulesAre() throws {
        let off = try store.add("Use emoji often", scope: slackScope, source: .sent, now: t0)
        try store.add("No greeting", scope: slackScope, source: .sent, now: t0.addingTimeInterval(1))
        try store.add("Write in English with colleagues", scope: .all, source: .user, now: t0.addingTimeInterval(2))
        try store.add("Sign with Alex", scope: .website("mail.example.com"), source: .sent, now: t0.addingTimeInterval(3))
        try store.setEnabled(off.id, false)
        let text = prompt(app: slack)
        XCTAssertFalse(text.contains("Use emoji often"))
        XCTAssertTrue(text.contains("- No greeting"))
        XCTAssertTrue(text.contains("- Write in English with colleagues"))
        XCTAssertFalse(text.contains("Sign with Alex"), "a website's rules stay out of an app's prompt")
        let rules = try XCTUnwrap(text.range(of: "- No greeting")), all = try XCTUnwrap(text.range(of: "- Write in English"))
        XCTAssertLessThan(rules.lowerBound, all.lowerBound, "the scope's own rules come first")
    }

    func testAnAllAppsRuleIsInEveryAppAndWebsitePrompt() throws {
        try store.add("Write in English with colleagues", scope: .all, source: .user)
        for (app, url) in [(slack, nil), (CaptureApp(bundleId: "com.apple.mail", name: "Mail"), nil), (safari, "https://mail.example.com/"),
                           (CaptureApp(bundleId: "com.example.unknown", name: "Unknown"), nil)] as [(CaptureApp, String?)] {
            XCTAssertTrue(prompt(app: app, url: url).contains("Write in English with colleagues"), app.name)
        }
    }

    func testAWebsiteRuleIsInItsPagesPromptAndNotInTheBrowsersOtherPages() throws {
        try store.add("Sign with Alex", scope: .website("mail.example.com"), source: .sent)
        XCTAssertTrue(prompt(app: safari, url: "https://www.mail.example.com/inbox").contains("Sign with Alex"))
        XCTAssertFalse(prompt(app: safari, url: "https://news.example.org/").contains("Sign with Alex"))
    }

    func testAScopeWithNoRulesHasTheToneTextAndNoRulesSection() throws {
        try store.add("No greeting", scope: slackScope, source: .sent)
        let off = try store.add("Write in English with colleagues", scope: .all, source: .user)
        try store.setEnabled(off.id, false)
        let mail = CaptureApp(bundleId: "com.apple.mail", name: "Mail")
        XCTAssertEqual(voice(app: mail), "")
        let text = prompt(app: mail, kind: .email, tone: "Clear and polite, with a greeting.")
        XCTAssertTrue(text.contains("How to write this reply:\nClear and polite, with a greeting."))
        XCTAssertFalse(text.contains("writing rules"))
        XCTAssertFalse(text.contains("No greeting"))
    }

    func testThePromptPartIsCapped() {
        let rules = (0..<100).map { WritingRule(text: "Rule \($0) " + String(repeating: "x", count: 200), scope: .all, source: .user, created: t0.addingTimeInterval(Double($0))) }
        let text = WritingStyle.block(WritingStyle.enabled(rules, for: .all), scope: .all)
        XCTAssertLessThanOrEqual(text.components(separatedBy: "\n- ").count - 1, WritingStyle.maxPromptRules)
        XCTAssertLessThan(text.count, WritingStyle.maxPromptCharacters + 400)
    }

    // MARK: Migration (scenario 8)

    private func writeLegacy(_ profiles: [VoiceProfile]) throws -> URL {
        struct Legacy: Encodable { var profiles: [VoiceProfile]; var lastRun: Date? }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let url = folder.appendingPathComponent("reply-voice.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(Legacy(profiles: profiles, lastRun: t0)).write(to: url)
        return url
    }

    func testAnEditedProfileBecomesOneUserRuleForAllAppsOnceAndUneditedOnesAreDropped() throws {
        let legacy = try writeLegacy([
            VoiceProfile(language: "en", kind: "chat", text: "Greeting: always hey\nEmoji: never", edited: true, updated: t0),
            VoiceProfile(language: "de", kind: "email", text: "Greeting: Hallo\nLength: short", edited: false, updated: t0),
        ])
        store.migrateVoiceProfiles(from: legacy, now: t0.addingTimeInterval(100))
        let rules = store.rules()
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules.first?.text, "Greeting: always hey\nEmoji: never")
        XCTAssertEqual(rules.first?.scope, .all)
        XCTAssertEqual(rules.first?.source, .user)
        XCTAssertEqual(rules.first?.enabled, true)
        XCTAssertTrue(prompt(app: slack).contains("Greeting: always hey"))

        // A second start, even with a new edited profile in the old file, adds nothing; a deleted migrated rule stays deleted.
        _ = try writeLegacy([VoiceProfile(language: "en", kind: "email", text: "Sign-off: Best", edited: true, updated: t0)])
        try store.delete(try XCTUnwrap(rules.first).id)
        WritingStyleStore(database: database).migrateVoiceProfiles(from: legacy)
        XCTAssertTrue(store.rules().isEmpty)
    }

    func testMigrationWithNoOldFileOnlyMarksItDone() throws {
        store.migrateVoiceProfiles(from: folder.appendingPathComponent("missing.json"))
        XCTAssertTrue(store.rules().isEmpty)
        let legacy = try writeLegacy([VoiceProfile(language: "en", kind: "chat", text: "Greeting: none", edited: true)])
        store.migrateVoiceProfiles(from: legacy)
        XCTAssertTrue(store.rules().isEmpty, "the migration ran at the first start, when there was nothing to move")
    }

    // MARK: API

    @MainActor
    func testTheAPIMapsStoreErrorsAndAnnouncesChanges() throws {
        let api = WritingStyleAPI(store: store)
        var changes = 0
        let token = api.changes.observe { changes += 1 }
        defer { token.cancel() }
        let rule = try api.add(AddWritingRuleRequest(text: "No greeting", scope: slackScope, scopeName: "Slack"))
        XCTAssertEqual(rule.source, .user)
        XCTAssertEqual(try api.edit(rule.id, text: "No greeting, ever").edited, true)
        XCTAssertEqual(try api.setEnabled(rule.id, false).enabled, false)
        XCTAssertEqual(api.enabledRules(for: slackScope), [])
        XCTAssertThrowsError(try api.add(AddWritingRuleRequest(text: " ", scope: .all))) { XCTAssertEqual(($0 as? APIError)?.code, .invalid) }
        XCTAssertThrowsError(try api.add(AddWritingRuleRequest(text: "No greeting, ever", scope: slackScope))) { XCTAssertEqual(($0 as? APIError)?.code, .conflict) }
        try api.delete(rule.id)
        XCTAssertTrue(api.isDeleted("No greeting, ever", scope: slackScope))
        XCTAssertThrowsError(try api.add(AddWritingRuleRequest(text: "No greeting, ever", scope: slackScope, source: .edits))) {
            XCTAssertEqual(($0 as? APIError)?.code, .conflict)
        }
        XCTAssertThrowsError(try api.get(rule.id)) { XCTAssertEqual(($0 as? APIError)?.code, .notFound) }
        XCTAssertEqual(api.scope(bundleId: safari.bundleId, url: "https://mail.example.com/"), .website("mail.example.com"))
        XCTAssertEqual(changes, 4, "add, edit, switch and delete each fire once; the refused calls fire nothing")
    }

    @MainActor
    func testAWriteStraightThroughTheStoreFiresTheAPIsChanges() async throws {
        let api = WritingStyleAPI(store: store)
        var changes = 0
        let token = api.changes.observe { changes += 1 }
        defer { token.cancel() }
        let rule = try store.add("No greeting", scope: slackScope, source: .sent)
        XCTAssertEqual(changes, 1, "a main-thread write announces at once")
        try store.setEnabled(rule.id, true)
        XCTAssertEqual(changes, 1, "a write that changes nothing announces nothing")
        let db = try XCTUnwrap(database)
        try await Task.detached { try WritingStyleStore(database: db).add("x", scope: .all, source: .sent) }.value
        XCTAssertEqual(changes, 1, "another store over the same database has its own observers")
        let shared = try XCTUnwrap(store)
        let hop = expectation(description: "a background write reaches the API on the main actor")
        let waiter = api.changes.observe { hop.fulfill() }
        defer { waiter.cancel() }
        try await Task.detached { try shared.add("Write in English", scope: .all, source: .sent) }.value
        await fulfillment(of: [hop], timeout: 5)
        XCTAssertEqual(changes, 2)
    }

    // MARK: Settings list

    private func rule(_ text: String, _ scope: WritingRuleScope, name: String? = nil, at offset: Double) -> WritingRule {
        WritingRule(text: text, scope: scope, scopeName: name, source: .sent, created: t0.addingTimeInterval(offset))
    }

    func testFilteringByAnAppListsItsRulesThenTheAllAppsRules() {
        let mail = WritingRuleScope.website("mail.example.com")
        let rules = [
            rule("Write in English", .all, at: 1),
            rule("No greeting", slackScope, name: "Slack", at: 2),
            rule("Sign with Alex", mail, at: 3),
            rule("Short lines", slackScope, name: "Slack", at: 4),
        ]
        XCTAssertEqual(WritingStyle.listed(rules, scope: slackScope, query: "").map(\.text), ["No greeting", "Short lines", "Write in English"])
        XCTAssertEqual(WritingStyle.listed(rules, scope: .all, query: "").map(\.text), ["Write in English"])
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "").map(\.text),
                       ["Write in English", "Sign with Alex", "No greeting", "Short lines"])
    }

    func testSearchMatchesTextOrScopeNameIgnoringCase() {
        let rules = [rule("No greeting", slackScope, name: "Slack", at: 1), rule("Sign with Alex", .website("mail.example.com"), at: 2)]
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "GREETING").map(\.text), ["No greeting"])
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "mail alex").map(\.text), ["Sign with Alex"])
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "slack").map(\.text), ["No greeting"])
        XCTAssertTrue(WritingStyle.listed(rules, scope: slackScope, query: "alex").isEmpty)
    }

    func testSearchFindsAnAppRuleByTheNameTheRowShows() {
        let linear = WritingRuleScope.app(bundleId: "com.linear")
        let rules = [rule("Use the issue key", linear, at: 1)]
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "linear issue").count, 1, "the bundle id is the name without one")
        XCTAssertTrue(WritingStyle.listed(rules, scope: nil, query: "Linear app").isEmpty)
        XCTAssertEqual(WritingStyle.listed(rules, scope: nil, query: "linear app", names: [linear: "Linear app"]).count, 1)
    }

    @MainActor
    func testScopeChoicesMergeRuleScopesAndSentScopesByName() async throws {
        try store.add("No greeting", scope: slackScope, scopeName: "Slack", source: .sent)
        try store.add("Write in English", scope: .all, source: .user)
        let api = WritingStyleAPI(store: store)
        api.sentScopes = {
            [WritingScopeOption(scope: .app(bundleId: "com.tinyspeck.slackmacgap"), name: "com.tinyspeck.slackmacgap"),
             WritingScopeOption(scope: .website("mail.example.com"), name: "mail.example.com")]
        }
        let choices = api.scopeChoices()
        XCTAssertEqual(choices.map(\.name), ["mail.example.com", "Slack"])
    }
}
