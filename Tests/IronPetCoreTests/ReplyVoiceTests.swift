import XCTest
@testable import IronPetCore

/// S7 to S9 of the reply voice: examples in the prompt, the weekly profile job, and what never goes in.
final class ReplyVoiceTests: XCTestCase {
    private var store: CaptureStore!
    private var savedFile: URL!
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        store = CaptureFixtures.store()
        savedFile = ReplyVoice.file
        ReplyVoice.file = FileManager.default.temporaryDirectory.appendingPathComponent("reply-voice-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: ReplyVoice.file)
        ReplyVoice.file = savedFile
        super.tearDown()
    }

    @discardableResult
    private func addSent(_ text: String, app: String = "com.tinyspeck.slackmacgap", title: String = "#general", url: String? = nil, at offset: Double,
                         status: String = "sent") throws -> Int64 {
        try store.database.write { db in
            let key = CaptureStore.windowKey(app: app, title: title, url: url)
            try db.execute("INSERT OR IGNORE INTO capture_window(key, app, app_name, title, url, first_seen, last_seen) VALUES(?, ?, ?, ?, ?, ?, ?)",
                           [key, app, app, title, url, 0.0, 0.0])
            let id = try db.rows("SELECT id FROM capture_window WHERE key = ?", [key])[0][0] as? Int64 ?? 0
            try db.execute("INSERT INTO capture_draft(window_id, key, field, text, status, first_seen, updated) VALUES(?, ?, 'f', ?, ?, ?, ?)",
                           [id, "k\(offset)", text, status, t0.timeIntervalSince1970 + offset, t0.timeIntervalSince1970 + offset])
            return id
        }
    }

    private func block(_ privacy: CapturePrivacy = CapturePrivacy(), enabled: Bool = true, conversation: String = "Ana: are you free?",
                       title: String? = "#general", kind: ReplyKind = .chat) -> String {
        ReplyVoice.block(store: store, captureEnabled: enabled, privacy: privacy, app: slack, windowTitle: title, url: nil, conversation: conversation,
                         kind: kind, now: t0.addingTimeInterval(1_000))
    }

    // MARK: S7

    func testThePromptHoldsTheNewestTenSentMessagesFromTheSameAppOnly() throws {
        for step in 0..<14 { try addSent("message number \(step)", at: Double(step)) }
        try addSent("from another app", app: "com.other.chat", at: 20)
        try addSent("still being typed", at: 21, status: "draft")
        let text = block()
        XCTAssertEqual(text.components(separatedBy: "\n- ").count - 1, 10)
        XCTAssertTrue(text.contains("message number 13"))
        XCTAssertTrue(text.contains("message number 4"))
        XCTAssertFalse(text.contains("message number 3\n"), "only the newest ten")
        XCTAssertFalse(text.contains("from another app"))
        XCTAssertFalse(text.contains("still being typed"))
    }

    func testMessagesFromTheSameThreadOrPersonComeBeforeNewerOnes() throws {
        try addSent("thread old", title: "#design", at: 1)
        try addSent("about Ana old", title: "#random", at: 2)
        for step in 0..<10 { try addSent("newer \(step)", title: "#random", at: Double(10 + step)) }
        let sent = store.sentMessages(app: slack.bundleId)
        let picked = ReplyVoice.examples(sent, privacy: CapturePrivacy(), app: slack, windowTitle: "#design", url: nil, conversation: "Ana: hi\nAna: ok",
                                         now: t0.addingTimeInterval(1_000))
        XCTAssertEqual(picked.first, "thread old")
        XCTAssertEqual(picked.count, 10)
    }

    func testWithCaptureOffThePromptHasNoExamplesButStillBuilds() throws {
        try addSent("a sent message", at: 1)
        XCTAssertEqual(block(enabled: false), "")
        let prompt = ReplyDraft.prompt(conversation: "Ana: hi", appName: "Slack", windowTitle: nil, context: "", petName: "Ghost",
                                       voice: block(enabled: false))
        XCTAssertTrue(prompt.contains("<conversation>"))
        XCTAssertFalse(prompt.contains("a sent message"))
    }

    func testExamplesAreCappedInSize() throws {
        for step in 0..<10 { try addSent(String(repeating: "x", count: 2_000), at: Double(step)) }
        let text = block()
        XCTAssertLessThan(text.count, ReplyVoice.maxExamplesCharacters + 400)
    }

    // MARK: S8

    func testTheJobGroupsByLanguageAndKindAndWritesAProfileForEach() async throws {
        #if !canImport(NaturalLanguage)
        throw XCTSkip("Language detection needs NaturalLanguage, which Linux does not have: every text reads as English there.")
        #endif
        for step in 0..<6 {
            try addSent("Thanks a lot for sending this over, I will have a look tomorrow morning \(step)", at: Double(step))
            try addSent("Vielen Dank, ich schaue mir das morgen früh in Ruhe an und melde mich dann bei euch \(step)", at: Double(20 + step))
        }
        let groups = ReplyVoice.groups(store.sentMessages(app: nil), privacy: CapturePrivacy(), now: t0.addingTimeInterval(1_000))
        XCTAssertEqual(Set(groups.keys.map(\.language)), ["en", "de"])
        XCTAssertTrue(groups.keys.allSatisfy { $0.kind == .chat })
        let written = await ReplyVoice.runJob(store: store, privacy: CapturePrivacy(), runner: { _ in .success("Greeting: none\nLength: short") },
                                              now: t0.addingTimeInterval(1_000))
        XCTAssertEqual(Set(written.map(\.language)), ["en", "de"])
        XCTAssertEqual(ReplyVoice.profiles().map(\.language), ["de", "en"])
        XCTAssertFalse(ReplyVoice.isDue(now: t0.addingTimeInterval(2_000)))
        XCTAssertTrue(ReplyVoice.isDue(now: t0.addingTimeInterval(1_000 + ReplyVoice.jobInterval)))
    }

    func testAnEditedProfileStaysOutOfThePromptAndTheJobKeepsIt() async throws {
        for step in 0..<6 { try addSent("Thanks a lot for sending this over, I will have a look tomorrow morning \(step)", at: Double(step)) }
        ReplyVoice.edit(language: "en", kind: "chat", text: "Greeting: always hey\nEmoji: never")
        let prompt = ReplyDraft.prompt(conversation: "Ana: are you free?", appName: "Slack", windowTitle: nil, context: "", petName: "Ghost",
                                       voice: block(conversation: "Ana: are you free tomorrow? I would like to talk about the new design for the app"))
        XCTAssertFalse(prompt.contains("Greeting: always hey"), "writing rules replaced the profile in the prompt")
        let written = await ReplyVoice.runJob(store: store, privacy: CapturePrivacy(), runner: { _ in .success("generated") })
        XCTAssertTrue(written.isEmpty)
        XCTAssertEqual(ReplyVoice.profiles().first?.text, "Greeting: always hey\nEmoji: never")
        XCTAssertEqual(ReplyVoice.profiles().first?.edited, true)
    }

    func testAGroupWithTooFewMessagesGetsNoProfile() async throws {
        try addSent("Thanks a lot for sending this over, I will have a look tomorrow morning", at: 1)
        let written = await ReplyVoice.runJob(store: store, privacy: CapturePrivacy(), runner: { _ in .success("generated") })
        XCTAssertTrue(written.isEmpty)
    }

    // MARK: S9

    func testNothingFromDeniedAppsPrivateWindowsOrDeniedHostsReachesExamplesOrProfiles() async throws {
        let privacy = CapturePrivacy()
        privacy.setExcluded(["com.denied.app"])
        let browser = "com.apple.Safari"
        for step in 0..<6 {
            try addSent("secret from denied app \(step)", app: "com.denied.app", at: Double(step))
            try addSent("secret from private window \(step)", app: browser, title: "Private Browsing - Mail", url: "https://example.com/a", at: Double(10 + step))
            try addSent("secret from denied host \(step)", app: browser, title: "Bank", url: "https://vault.bitwarden.com/x", at: Double(20 + step))
        }
        let all = store.sentMessages(app: nil)
        XCTAssertEqual(all.count, 18)
        XCTAssertTrue(ReplyVoice.groups(all, privacy: privacy).isEmpty, "no profile input from denied sources")
        for app in ["com.denied.app", browser] {
            let text = ReplyVoice.examples(all, privacy: privacy, app: CaptureApp(bundleId: app, name: app), windowTitle: nil, url: nil, conversation: "")
            XCTAssertTrue(text.isEmpty, "\(app) gives no examples")
        }
        var prompts: [String] = []
        let written = await ReplyVoice.runJob(store: store, privacy: privacy, runner: { prompts.append($0); return .success("x") })
        XCTAssertTrue(written.isEmpty)
        XCTAssertTrue(prompts.isEmpty)
    }
}
