import XCTest
@testable import IronPetCore

/// The daily job that learns writing rules from sent messages: grouping by app or website, the replace rule, tombstones, and the
/// rules the user edited or switched off. The agent is a fake that returns canned answers and records the prompts.
final class WritingStyleLearningTests: XCTestCase {
    private var capture: CaptureStore!
    private var folder: URL!
    private var rules: WritingStyleStore!
    private let slack = "com.tinyspeck.slackmacgap"
    private let safari = "com.apple.Safari"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var now: Date { t0.addingTimeInterval(1_000) }
    private var slackScope: WritingRuleScope { .app(bundleId: slack) }

    override func setUp() {
        super.setUp()
        capture = CaptureFixtures.store()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("writing-style-learning-\(UUID().uuidString)")
        rules = WritingStyleStore(file: folder.appendingPathComponent("writing-style.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// A fake agent: answers with `answers` in turn (the last one repeats) and records each prompt.
    private final class FakeAgent: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<String, ReflectionError>]
        private(set) var prompts: [String] = []

        init(_ answers: [Result<String, ReflectionError>]) { self.answers = answers }

        convenience init(_ answer: String) { self.init([.success(answer)]) }

        var runner: WritingStyleLearning.Runner {
            { [self] prompt in
                lock.withLock {
                    prompts.append(prompt)
                    return answers.count > 1 ? answers.removeFirst() : answers[0]
                }
            }
        }
    }

    private func addSent(_ text: String, app: String, title: String = "#general", url: String? = nil, at offset: Double) throws {
        try capture.database.write { db in
            let key = CaptureStore.windowKey(app: app, title: title, url: url)
            try db.execute("INSERT OR IGNORE INTO capture_window(key, app, app_name, title, url, first_seen, last_seen) VALUES(?, ?, ?, ?, ?, ?, ?)",
                           [key, app, app == slack ? "Slack" : "Safari", title, url, 0.0, 0.0])
            let id = try db.rows("SELECT id FROM capture_window WHERE key = ?", [key])[0][0] as? Int64 ?? 0
            try db.execute("INSERT INTO capture_draft(window_id, key, field, text, status, first_seen, updated) VALUES(?, ?, 'f', ?, 'sent', ?, ?)",
                           [id, "k\(app)\(offset)", text, t0.timeIntervalSince1970 + offset, t0.timeIntervalSince1970 + offset])
        }
    }

    private func addSlackMessages(_ count: Int = 6, from start: Double = 0) throws {
        for step in 0..<count { try addSent("sure, on it \(step)", app: slack, at: start + Double(step)) }
    }

    @discardableResult
    private func run(_ agent: FakeAgent, at date: Date? = nil) async -> WritingStyleLearning.Report {
        await WritingStyleLearning.run(.init(capture: capture, rules: rules, privacy: CapturePrivacy(), runner: agent.runner, now: date ?? now))
    }

    private func slackRules() -> [WritingRule] { rules.rules().filter { $0.scope == slackScope } }

    // MARK: Grouping

    func testMessagesGroupByAppOrWebsiteWithAtLeastFiveAndAtMostFortyEach() throws {
        for step in 0..<45 { try addSent("slack \(step)", app: slack, at: Double(step)) }
        for step in 0..<3 { try addSent("mail \(step)", app: safari, title: "Inbox", url: "https://mail.example.com/inbox", at: Double(100 + step)) }
        for step in 0..<3 { try addSent("mail www \(step)", app: safari, title: "Inbox", url: "https://www.mail.example.com/x", at: Double(110 + step)) }
        for step in 0..<4 { try addSent("forum \(step)", app: safari, title: "Forum", url: "https://forum.example.org/t/1", at: Double(120 + step)) }
        try addSent("", app: slack, at: 200)

        let groups = WritingStyleLearning.groups(capture.sentMessages(app: nil), privacy: CapturePrivacy(), now: now)
        XCTAssertEqual(groups.map(\.scope), [slackScope, .website("mail.example.com")], "the forum has only 4 messages")
        XCTAssertEqual(groups[0].messages.count, 40)
        XCTAssertEqual(groups[0].messages.first, "slack 44", "newest first")
        XCTAssertEqual(groups[0].name, "Slack")
        XCTAssertEqual(groups[1].messages.count, 6, "www. and the bare host are one website")
        XCTAssertNil(groups[1].name)
    }

    func testABrowserWindowWithoutAWebAddressCountsAsTheBrowser() throws {
        for step in 0..<5 { try addSent("note \(step)", app: safari, title: "Start", url: nil, at: Double(step)) }
        let groups = WritingStyleLearning.groups(capture.sentMessages(app: nil), privacy: CapturePrivacy(), now: now)
        XCTAssertEqual(groups.map(\.scope), [.app(bundleId: safari)])
    }

    // MARK: Running

    func testARunAddsObservedRulesForEachScopeAndRecordsTheRun() async throws {
        try addSlackMessages()
        let agent = FakeAgent("- No greeting\n2. Lowercase, no full stop at the end\n\n")
        let report = await run(agent)
        XCTAssertEqual(report.sentScopes, [slackScope])
        XCTAssertEqual(slackRules().map(\.text), ["No greeting", "Lowercase, no full stop at the end"])
        XCTAssertTrue(slackRules().allSatisfy { $0.source == .sent && $0.enabled && !$0.edited && $0.scopeName == "Slack" })
        XCTAssertEqual(agent.prompts.count, 1)
        XCTAssertTrue(agent.prompts[0].contains("Slack (com.tinyspeck.slackmacgap)"))
        XCTAssertTrue(agent.prompts[0].contains("sure, on it 5"))
        XCTAssertEqual(rules.lastLearningRun(), now)
        XCTAssertFalse(WritingStyleLearning.isDue(lastRun: rules.lastLearningRun(), now: now.addingTimeInterval(3_600)))
        XCTAssertTrue(WritingStyleLearning.isDue(lastRun: rules.lastLearningRun(), now: now.addingTimeInterval(WritingStyleLearning.interval)))
    }

    func testANewRunReplacesOnlyTheUneditedEnabledObservedRules() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting\nShort messages"))
        let kept = try XCTUnwrap(slackRules().first { $0.text == "Short messages" })
        let mine = try rules.add("Sign off with my first name", scope: slackScope, source: .user, now: t0)
        let fromEdits = try rules.add("No exclamation marks", scope: slackScope, source: .edits, now: t0)
        let other = try rules.add("Formal tone", scope: .website("mail.example.com"), source: .sent, now: t0)

        try addSlackMessages(2, from: 2_000)
        await run(FakeAgent("Short messages\nUse emoji sparingly"), at: now.addingTimeInterval(WritingStyleLearning.interval))

        let after = slackRules()
        XCTAssertEqual(Set(after.map(\.text)), ["Short messages", "Use emoji sparingly", "Sign off with my first name", "No exclamation marks"])
        XCTAssertEqual(after.first { $0.text == "Short messages" }?.id, kept.id, "a rule that comes back keeps its id")
        XCTAssertTrue(after.contains(mine) && after.contains(fromEdits))
        XCTAssertEqual(rules.rule(other.id), other, "another scope is not touched")
    }

    func testAFailedOrEmptyAnswerKeepsTheRules() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting"))
        try addSlackMessages(1, from: 2_000)
        await run(FakeAgent([.failure(ReflectionError("timeout"))]), at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertEqual(slackRules().map(\.text), ["No greeting"])
        try addSlackMessages(1, from: 3_000)
        await run(FakeAgent("   \n"), at: now.addingTimeInterval(2 * WritingStyleLearning.interval))
        XCTAssertEqual(slackRules().map(\.text), ["No greeting"])
    }

    func testAScopeWithNoMessageSinceTheLastRunIsNotAskedAgain() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting"))
        let agent = FakeAgent("Something new")
        let report = await run(agent, at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertTrue(agent.prompts.isEmpty)
        XCTAssertTrue(report.sentScopes.isEmpty)
    }

    func testAScopeLeftOutByTheCapIsAskedOnTheNextRun() async throws {
        let count = WritingStyleLearning.maxScopesPerRun + 1
        for site in 0..<count {
            for step in 0..<5 {
                try addSent("hi \(step)", app: safari, title: "Chat", url: "https://s\(String(format: "%02d", site)).example.com/c", at: Double(site * 10 + step))
            }
        }
        let first = FakeAgent("Short messages")
        let report = await run(first)
        XCTAssertEqual(report.sentScopes.count, WritingStyleLearning.maxScopesPerRun)
        let left = try XCTUnwrap(WritingStyleScopeFilter.missing(from: report.sentScopes, count: count))

        let second = FakeAgent("Short messages")
        let next = await run(second, at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertEqual(next.sentScopes, [left], "only the scope the cap left out, with no new message")
    }

    func testAFailedAnswerIsAskedAgainTheNextDayWithoutANewMessage() async throws {
        try addSlackMessages()
        await run(FakeAgent([.failure(ReflectionError("timeout"))]))
        XCTAssertTrue(slackRules().isEmpty)
        let report = await run(FakeAgent("No greeting"), at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertEqual(report.sentScopes, [slackScope])
        XCTAssertEqual(slackRules().map(\.text), ["No greeting"])
    }

    // MARK: Acceptance

    /// Scenario 4: a deleted learned rule does not come back, even with other case and a full stop.
    func testADeletedRuleIsNotAddedAgainWhenTheAgentReturnsIt() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting\nShort messages"))
        let greeting = try XCTUnwrap(slackRules().first { $0.text == "No greeting" })
        try rules.delete(greeting.id)

        try addSlackMessages(1, from: 2_000)
        let agent = FakeAgent("no greeting.\nShort messages")
        await run(agent, at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertEqual(slackRules().map(\.text), ["Short messages"])
        let prompt = try XCTUnwrap(agent.prompts.first)
        let deleted = try XCTUnwrap(prompt.components(separatedBy: "<deleted_rules>").last?.components(separatedBy: "</deleted_rules>").first)
        XCTAssertTrue(deleted.contains("- no greeting"), "the prompt tells the agent which rules were deleted")
    }

    /// Scenario 6: an observed rule the user edited keeps the user's text.
    func testAnEditedObservedRuleKeepsTheUsersText() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting\nShort messages"))
        let greeting = try XCTUnwrap(slackRules().first { $0.text == "No greeting" })
        try rules.edit(greeting.id, text: "No greeting, start with the answer")

        try addSlackMessages(1, from: 2_000)
        let agent = FakeAgent("No greeting\nUse emoji sparingly")
        await run(agent, at: now.addingTimeInterval(WritingStyleLearning.interval))
        let edited = try XCTUnwrap(rules.rule(greeting.id))
        XCTAssertEqual(edited.text, "No greeting, start with the answer")
        XCTAssertTrue(edited.edited && edited.enabled)
        XCTAssertEqual(Set(slackRules().map(\.text)), ["No greeting, start with the answer", "Use emoji sparingly"],
                       "the old wording does not come back next to the user's")
        let kept = try XCTUnwrap(agent.prompts.first?.components(separatedBy: "<kept_rules>").last?.components(separatedBy: "</kept_rules>").first)
        XCTAssertTrue(kept.contains("No greeting, start with the answer"))
    }

    /// A Slack rule the user switched off stays, stays off, and is not added a second time.
    func testASwitchedOffRuleStaysOff() async throws {
        try addSlackMessages()
        await run(FakeAgent("No greeting\nShort messages"))
        let greeting = try XCTUnwrap(slackRules().first { $0.text == "No greeting" })
        try rules.setEnabled(greeting.id, false)

        try addSlackMessages(1, from: 2_000)
        await run(FakeAgent("No greeting\nUse emoji sparingly"), at: now.addingTimeInterval(WritingStyleLearning.interval))
        XCTAssertEqual(rules.rule(greeting.id)?.enabled, false)
        XCTAssertEqual(slackRules().filter { WritingStyle.normalised($0.text) == "no greeting" }.count, 1)
        XCTAssertEqual(Set(slackRules().map(\.text)), ["No greeting", "Use emoji sparingly"])
    }

    // MARK: Answer parsing

    func testTheAnswerBecomesAtMostEightShortRules() {
        let answer = "Rules:\n" + (1...10).map { "\($0). Rule \($0)" }.joined(separator: "\n") + "\n* " + String(repeating: "x", count: 500)
        let parsed = WritingStyleLearning.rules(from: answer)
        XCTAssertEqual(parsed, (1...8).map { "Rule \($0)" })
        XCTAssertEqual(WritingStyleLearning.rules(from: "• \"Lowercase\"").first, "Lowercase")
        XCTAssertTrue(WritingStyleLearning.rules(from: "").isEmpty)
    }

    func testReplaceDropsTombstonesAndDuplicatesInOneWrite() throws {
        let old = try rules.add("Old rule", scope: slackScope, source: .sent, now: t0)
        try rules.delete(old.id)
        let saved = try rules.replaceLearned(["Old rule", "New rule", "new rule.", ""], scope: slackScope, source: .sent, now: now)
        XCTAssertEqual(saved.map(\.text), ["New rule"])
    }

    func testEditingALearnedRuleRemembersItsOldTextAsDeleted() throws {
        let learned = try rules.add("No greeting", scope: slackScope, source: .sent, now: t0)
        try rules.edit(learned.id, text: "No greeting, start with the answer")
        XCTAssertTrue(rules.isDeleted("No greeting", scope: slackScope))
        let mine = try rules.add("Sign with my name", scope: slackScope, source: .user, now: t0)
        try rules.edit(mine.id, text: "Sign with my first name")
        XCTAssertFalse(rules.isDeleted("Sign with my name", scope: slackScope), "a rule the user added is theirs to reword")
    }
}

/// The site among `s00.example.com` ... that `scopes` does not hold.
private enum WritingStyleScopeFilter {
    static func missing(from scopes: [WritingRuleScope], count: Int) -> WritingRuleScope? {
        (0..<count).map { WritingRuleScope.website("s\(String(format: "%02d", $0)).example.com") }.first { !scopes.contains($0) }
    }
}
