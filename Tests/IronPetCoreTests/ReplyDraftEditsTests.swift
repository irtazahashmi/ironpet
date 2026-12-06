import XCTest
@testable import IronPetCore

/// Learning writing rules from the user's edits to reply drafts: recording the drafts IronPet wrote, pairing each with the message
/// capture saw sent, the 3-pair threshold per scope and the tombstone and user-rule checks. The agent is a fake with canned answers.
final class ReplyDraftEditsTests: XCTestCase {
    private var capture: CaptureStore!
    private var folder: URL!
    private var rules: WritingStyleStore!
    private let chat = CaptureApp(bundleId: "test.chat", name: "Chat")
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var slackScope: WritingRuleScope { .app(bundleId: slack.bundleId) }

    override func setUp() {
        super.setUp()
        capture = CaptureFixtures.store()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("reply-draft-edits-\(UUID().uuidString)")
        rules = WritingStyleStore(file: folder.appendingPathComponent("writing-style.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private final class FakeAgent: @unchecked Sendable {
        private let lock = NSLock()
        private let answer: String
        private(set) var prompts: [String] = []

        init(_ answer: String) { self.answer = answer }

        var runner: WritingStyleLearning.Runner {
            { [self] prompt in
                lock.withLock {
                    prompts.append(prompt)
                    return .success(answer)
                }
            }
        }
    }

    @discardableResult
    private func ingest(_ tree: AXNode, at offset: TimeInterval) throws -> CaptureStore.IngestResult {
        let (lines, inputs) = CaptureText.read(in: tree)
        return try capture.ingest(app: chat, title: "#general", url: nil, trigger: .typingPause, lines: lines, inputLines: inputs, tree: tree,
                                  now: t0.addingTimeInterval(offset))
    }

    private func rows() throws -> [[Any?]] {
        try capture.database.read { try $0.rows("SELECT text, sent_text, sent FROM capture_reply_draft ORDER BY id") }
    }

    /// The user gets a draft in the field, edits it to `typed` and sends it, as capture sees it.
    private func draftEditAndSend(draft: String, typed: String, at offset: TimeInterval = 0, window: String = "#general") throws {
        let base = TreeFixtures.messages(4)
        try ingest(TreeFixtures.discord(messages: base), at: offset)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: window, url: nil, text: draft), now: t0.addingTimeInterval(offset + 2))
        try ingest(TreeFixtures.discord(messages: base, draft: typed), at: offset + 5)
        var after = base
        var message = TreeFixtures.messages(1, from: 4)[0]
        message.text = typed
        after.append(message)
        guard case .stored = try ingest(TreeFixtures.discord(messages: after), at: offset + 10) else { return XCTFail("the sent message is stored") }
    }

    /// Stores a finished pair directly, as capture leaves it.
    private func addPair(_ draft: String, _ sent: String, app: CaptureApp? = nil, url: String? = nil, at offset: Double) throws {
        let app = app ?? slack
        let scope = WritingRuleScope.resolve(bundleId: app.bundleId, url: url)
        try capture.database.write { db in
            try db.execute("""
                INSERT INTO capture_reply_draft(app, app_name, title, url, window_key, scope, text, written, sent_text, sent)
                VALUES(?, ?, '#general', ?, 'k', ?, ?, ?, ?, ?)
                """, [app.bundleId, app.name, url, scope.description, draft, t0.timeIntervalSince1970 + offset - 5, sent,
                      t0.timeIntervalSince1970 + offset])
        }
    }

    private func addSlackEdits(_ count: Int = 3, from start: Double = 0) throws {
        for step in 0..<count {
            try addPair("Hi Sam! Thanks so much for the update, that sounds great and I will have a look at it later today. (\(step))",
                        "will look later today (\(step))", at: start + Double(step))
        }
    }

    @discardableResult
    private func run(_ agent: FakeAgent, day: Double = 0) async -> WritingStyleLearning.Report {
        let now = t0.addingTimeInterval(1_000 + day * WritingStyleLearning.interval)
        return await WritingStyleLearning.run(.init(capture: capture, rules: rules, privacy: CapturePrivacy(), runner: agent.runner, now: now))
    }

    private func slackRules() -> [WritingRule] { rules.rules().filter { $0.scope == slackScope } }

    // MARK: Recording and pairing

    func testAnEditedDraftIsPairedWithTheSentMessage() throws {
        try draftEditAndSend(draft: "Hi Sam! Sounds good, see you at ten.", typed: "sounds good, see you at ten")
        let pairs = capture.replyDraftEdits()
        XCTAssertEqual(pairs.count, 1)
        XCTAssertEqual(pairs[0].draft, "Hi Sam! Sounds good, see you at ten.")
        XCTAssertEqual(pairs[0].sent, "sounds good, see you at ten")
        XCTAssertEqual(pairs[0].scope, .app(bundleId: "test.chat"))
        XCTAssertEqual(pairs[0].at, t0.addingTimeInterval(10))
    }

    func testADraftSentUnchangedIsNotKept() throws {
        try draftEditAndSend(draft: "sounds good,  see you at ten", typed: "sounds good, see you at ten")
        XCTAssertTrue(capture.replyDraftEdits().isEmpty)
        XCTAssertTrue(try rows().isEmpty, "the row goes once the same text was sent")
    }

    func testAMessageSentInAnotherWindowOrMuchLaterIsNotPaired() throws {
        try draftEditAndSend(draft: "Hi Sam! Sounds good.", typed: "sounds good, see you at ten", window: "#random")
        XCTAssertTrue(capture.replyDraftEdits().isEmpty, "the draft was written in another window")

        capture = CaptureFixtures.store()
        let base = TreeFixtures.messages(4)
        try ingest(TreeFixtures.discord(messages: base), at: 0)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "Hi Sam! Sounds good."), now: t0)
        let late = CaptureStore.replyDraftPairWindow + 60
        try ingest(TreeFixtures.discord(messages: base, draft: "sounds good, see you at ten"), at: late)
        var after = base
        var message = TreeFixtures.messages(1, from: 4)[0]
        message.text = "sounds good, see you at ten"
        after.append(message)
        try ingest(TreeFixtures.discord(messages: after), at: late + 10)
        XCTAssertTrue(capture.replyDraftEdits().isEmpty, "sent more than \(Int(CaptureStore.replyDraftPairWindow)) s after the draft")
    }

    func testASendCaptureSawBeforeTheDraftWasWrittenEndsTheWaitWithoutAPair() throws {
        let base = TreeFixtures.messages(4)
        try ingest(TreeFixtures.discord(messages: base), at: 0)
        try ingest(TreeFixtures.discord(messages: base, draft: "sounds good"), at: 1)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "Sounds good, see you at ten."), now: t0.addingTimeInterval(2))
        var after = base
        var message = TreeFixtures.messages(1, from: 4)[0]
        message.text = "sounds good"
        after.append(message)
        try ingest(TreeFixtures.discord(messages: after), at: 10)
        XCTAssertTrue(capture.replyDraftEdits().isEmpty, "capture last saw the field before the draft was in it")
        XCTAssertTrue(try rows().isEmpty, "the send ends the wait, so a later message cannot pair with this draft")
    }

    func testADraftSentUnchangedIsNotKeptWhenTheMessageShowsUpBeforeTheFieldEmpties() throws {
        let base = TreeFixtures.messages(4)
        let draft = "Sounds good, see you at ten."
        try ingest(TreeFixtures.discord(messages: base), at: 0)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: draft), now: t0.addingTimeInterval(2))
        try ingest(TreeFixtures.discord(messages: base, draft: draft), at: 5)
        var after = base
        var message = TreeFixtures.messages(1, from: 4)[0]
        message.text = draft
        after.append(message)
        // The app shows the message a moment before it empties the field.
        try ingest(TreeFixtures.discord(messages: after, draft: draft), at: 8)
        try ingest(TreeFixtures.discord(messages: after), at: 10)
        XCTAssertTrue(capture.replyDraftEdits().isEmpty, "the block's label holds the author and time, which the user did not add")
        XCTAssertTrue(try rows().isEmpty)
    }

    func testAWaitingDraftNoSendPairedGoesAtTheNextPrune() throws {
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "first try"), now: t0)
        capture.prune(olderThanDays: 30, now: t0.addingTimeInterval(CaptureStore.replyDraftPairWindow + 1))
        XCTAssertTrue(try rows().isEmpty)
    }

    func testASentMessageWithNoWordFromTheDraftIsNotPaired() throws {
        try draftEditAndSend(draft: "Hi Sam! Thanks for the update.", typed: "lunch?")
        XCTAssertTrue(capture.replyDraftEdits().isEmpty)
        XCTAssertTrue(try rows().isEmpty)
    }

    func testTheSentTextIsTheMessageLineThatHoldsTheFieldsLastCopy() {
        XCTAssertEqual(CaptureStore.sentText(field: "see you at", message: "Ana\n09:01\nsee you at ten!"), "see you at ten!")
        XCTAssertEqual(CaptureStore.sentText(field: "two\nlines", message: "Ana\ntwo\nlines"), "two\nlines", "no single line holds it")
        XCTAssertEqual(CaptureStore.sentText(field: "see you", message: nil), "see you")
    }

    func testANewerDraftInTheSameWindowReplacesTheWaitingOne() throws {
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "first try"), now: t0)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "second try"), now: t0.addingTimeInterval(1))
        XCTAssertEqual(try rows().map { $0[0] as? String }, ["second try"])
    }

    func testTheDraftIsRedactedBeforeItIsStored() throws {
        let token = "ghp_" + String(repeating: "a1B2", count: 10)
        capture.recordReplyDraft(WrittenReplyDraft(app: chat, title: "#general", url: nil, text: "here is the token \(token)"), now: t0)
        let text = try XCTUnwrap(try rows().first?[0] as? String)
        XCTAssertFalse(text.contains(token))
        XCTAssertTrue(text.contains("[redacted:github-token]"))
    }

    func testRetentionAndDeleteAllRemoveThePairs() throws {
        try addPair("Hi! old", "old", at: -40 * 86_400)
        try addPair("Hi! new", "new", at: 0)
        capture.prune(olderThanDays: 30, now: t0)
        XCTAssertEqual(capture.replyDraftEdits().map(\.sent), ["new"])
        capture.clear()
        XCTAssertTrue(try rows().isEmpty)
    }

    // MARK: Learning

    func testFewerThanThreeEditsAskNothing() async throws {
        try addSlackEdits(2)
        let agent = FakeAgent("No greeting")
        let report = await run(agent)
        XCTAssertTrue(report.editScopes.isEmpty)
        XCTAssertTrue(agent.prompts.isEmpty)
    }

    /// Scenario 3: the user shortens three Slack drafts and removes their greeting.
    func testThreeEditedSlackDraftsBecomeARuleLearnedFromEdits() async throws {
        try addSlackEdits(3)
        let agent = FakeAgent("No greeting\nShort, one sentence")
        let report = await run(agent)
        XCTAssertEqual(report.editScopes, [slackScope])
        XCTAssertEqual(slackRules().map(\.text), ["No greeting", "Short, one sentence"])
        XCTAssertTrue(slackRules().allSatisfy { $0.source == .edits && $0.enabled && !$0.edited && $0.scopeName == "Slack" })
        let prompt = try XCTUnwrap(agent.prompts.first)
        XCTAssertTrue(prompt.contains("Slack (com.tinyspeck.slackmacgap)"))
        XCTAssertTrue(prompt.contains("<draft>\nHi Sam! Thanks so much"))
        XCTAssertTrue(prompt.contains("<sent>\nwill look later today (2)"))
    }

    func testAScopeIsAskedAgainOnlyAfterThreeNewEdits() async throws {
        try addSlackEdits(3)
        await run(FakeAgent("No greeting"))
        XCTAssertEqual(rules.editCursors()[slackScope], t0.addingTimeInterval(1_000))

        try addSlackEdits(2, from: 2_000)
        let second = FakeAgent("No greeting")
        await run(second, day: 1)
        XCTAssertTrue(second.prompts.isEmpty, "only 2 edits since the last answer")

        try addSlackEdits(1, from: 3 * 86_400)
        let third = FakeAgent("No greeting\nNo exclamation marks")
        await run(third, day: 4)
        XCTAssertEqual(third.prompts.count, 1)
        XCTAssertTrue(third.prompts[0].contains("<current_rules>\n- No greeting\n</current_rules>"), "the scope's rules from edits are listed to repeat")
        XCTAssertEqual(slackRules().map(\.text), ["No greeting", "No exclamation marks"])
    }

    /// Scenario 4: a deleted rule learned from edits does not come back.
    func testADeletedRuleLearnedFromEditsIsNotAddedAgain() async throws {
        try addSlackEdits(3)
        await run(FakeAgent("No greeting\nShort, one sentence"))
        let greeting = try XCTUnwrap(slackRules().first { $0.text == "No greeting" })
        try rules.delete(greeting.id)

        try addSlackEdits(3, from: 2_000)
        let agent = FakeAgent("no greeting.\nShort, one sentence")
        await run(agent, day: 1)
        XCTAssertTrue(agent.prompts[0].contains("<deleted_rules>\n- no greeting\n</deleted_rules>"))
        XCTAssertEqual(slackRules().map(\.text), ["Short, one sentence"])
    }

    func testRulesTheUserAddedEditedOrSwitchedOffAreKept() async throws {
        try addSlackEdits(3)
        await run(FakeAgent("No greeting\nShort, one sentence\nNo emoji"))
        let short = try XCTUnwrap(slackRules().first { $0.text == "Short, one sentence" })
        let emoji = try XCTUnwrap(slackRules().first { $0.text == "No emoji" })
        try rules.edit(short.id, text: "Short, at most two sentences")
        try rules.setEnabled(emoji.id, false)
        try rules.add("Sign off with my first name", scope: slackScope, source: .user)

        try addSlackEdits(3, from: 2_000)
        let agent = FakeAgent("Lowercase")
        await run(agent, day: 1)
        XCTAssertTrue(agent.prompts[0].contains("<kept_rules>\n- Short, at most two sentences\n- No emoji\n- Sign off with my first name\n</kept_rules>"))
        XCTAssertEqual(Set(slackRules().map(\.text)), ["Short, at most two sentences", "No emoji", "Sign off with my first name", "Lowercase"],
                       "the unedited rule that did not come back goes; the user's rules stay")
        XCTAssertEqual(slackRules().first { $0.text == "No emoji" }?.enabled, false)
    }

    func testAnEditRuleTakesOverTheSameObservedRule() async throws {
        let observed = try rules.add("No greeting", scope: slackScope, source: .sent)
        try rules.add("Lowercase", scope: slackScope, source: .sent)
        try addSlackEdits(3)
        let agent = FakeAgent("No greeting")
        await run(agent)
        XCTAssertTrue(agent.prompts[0].contains("<current_rules>\n- No greeting\n- Lowercase\n</current_rules>"),
                      "observed rules are offered to repeat, not listed as kept")
        XCTAssertEqual(slackRules().first { $0.text == "Lowercase" }?.source, .sent, "an observed rule the answer left out stays")
        XCTAssertEqual(slackRules().count, 2)
        XCTAssertEqual(slackRules().first?.id, observed.id)
        XCTAssertEqual(slackRules().first?.source, .edits)
    }

    func testASwitchedOffOrEditedObservedRuleIsNotTakenOver() async throws {
        let off = try rules.add("No greeting", scope: slackScope, source: .sent)
        try rules.setEnabled(off.id, false)
        let mine = try rules.add("Lowercase", scope: slackScope, source: .sent)
        try rules.edit(mine.id, text: "Lowercase only")
        try addSlackEdits(3)
        await run(FakeAgent("No greeting\nLowercase only"))
        XCTAssertEqual(slackRules().count, 2, "no duplicate is added")
        XCTAssertTrue(slackRules().allSatisfy { $0.source == .sent })
        XCTAssertEqual(slackRules().first { $0.id == off.id }?.enabled, false)
    }

    func testEditsFromAnAppOnTheDenyListAreNotSent() async throws {
        try addSlackEdits(3)
        let privacy = CapturePrivacy()
        privacy.setExcluded([slack.bundleId])
        let agent = FakeAgent("No greeting")
        await WritingStyleLearning.run(.init(capture: capture, rules: rules, privacy: privacy, runner: agent.runner, now: t0.addingTimeInterval(1_000)))
        XCTAssertTrue(agent.prompts.isEmpty)
    }

    func testEditsGroupByWebsiteInABrowser() throws {
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari")
        for step in 0..<3 { try addPair("Dear team, ... (\(step))", "hi all (\(step))", app: safari, url: "https://www.mail.example.com/inbox", at: Double(step)) }
        let groups = WritingStyleLearning.editGroups(capture.replyDraftEdits(), cursors: [:], privacy: CapturePrivacy(), now: t0)
        XCTAssertEqual(groups.map(\.scope), [.website("mail.example.com")])
        XCTAssertNil(groups[0].name)
        XCTAssertEqual(groups[0].edits.first?.sent, "hi all (2)", "newest first")
    }
}
