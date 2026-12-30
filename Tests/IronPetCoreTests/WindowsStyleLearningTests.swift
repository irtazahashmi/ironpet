import XCTest
@testable import IronPetCore

/// Writing rules learned from messages sent in Windows apps, which a Windows desktop app sends as window lines and input field lines
/// (`POST /v1/screen/captures`). The app id is the file name (`slack.exe`), the computer has a name, and reply drafts name the same
/// app by its process name (`slack`). All captures and messages here are made up.
final class WindowsStyleLearningTests: XCTestCase {
    private var capture: CaptureStore!
    private var rules: WritingStyleStore!
    private let laptop = "Test laptop"
    private let other = "Test desktop"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let windowsSlack = CaptureApp(bundleId: "slack.exe", name: "Slack")
    private let draftSlack = CaptureApp(bundleId: "slack", name: "Slack")

    override func setUp() {
        super.setUp()
        capture = CaptureFixtures.store()
        rules = WritingStyleStore()
    }

    private final class FakeAgent: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var prompts: [String] = []
        var runner: WritingStyleLearning.Runner {
            { [self] prompt in
                lock.withLock { prompts.append(prompt) }
                return .success("- Keeps replies to one short line.")
            }
        }
    }

    private func ingest(_ app: CaptureApp, device: String, lines: [String], inputs: [String], at offset: TimeInterval, title: String = "Ana Lopez") throws {
        try capture.ingest(app: app, title: title, url: nil, trigger: .typingPause, lines: lines, inputLines: inputs, device: device,
                           typedLinesAreFields: true, now: t0.addingTimeInterval(offset))
    }

    /// The user types `typed` into the field and sends it: the field empties and a new line holds the text.
    /// Each conversation is its own window, and a window keeps its latest sent message per field, so `title` names the conversation.
    private func send(_ typed: String, title: String = "Ana Lopez", app: CaptureApp? = nil, device: String? = nil, at offset: TimeInterval, draft: String? = nil) throws {
        let app = app ?? windowsSlack, device = device ?? laptop
        let history = [title, "Ana: are you free at ten? (\(Int(offset)))"]
        try ingest(app, device: device, lines: history, inputs: [], at: offset, title: title)
        if let draft { capture.recordReplyDraft(WrittenReplyDraft(app: draftSlack, title: title, url: nil, text: draft, device: device), now: t0.addingTimeInterval(offset + 1)) }
        try ingest(app, device: device, lines: history + [typed], inputs: [typed], at: offset + 2, title: title)
        try ingest(app, device: device, lines: history + [typed], inputs: [], at: offset + 4, title: title)
    }

    private func run(_ agent: FakeAgent) async -> WritingStyleLearning.Report {
        await WritingStyleLearning.run(.init(capture: capture, rules: rules, privacy: CapturePrivacy(), runner: agent.runner, now: t0.addingTimeInterval(10_000)))
    }

    private let messages = ["Sounds good, see you at ten.", "Yes, ten works for me.", "I will bring the notes along.", "Can we move it to eleven?", "Thanks, talk later."]

    func testMessagesSentFromAWindowsAppGiveRulesForThatApp() async throws {
        for (index, text) in messages.enumerated() { try send(text, title: "Chat \(index)", at: Double(index) * 20) }
        XCTAssertEqual(capture.sentMessages(app: nil).count, messages.count, "the server marks a message sent from lines and input lines alone")
        let agent = FakeAgent()
        let report = await run(agent)
        XCTAssertEqual(report.sentScopes, [.app(bundleId: "slack")])
        let learned = rules.rules().filter { $0.scope == .app(bundleId: "slack") }
        XCTAssertEqual(learned.map(\.source), [.sent])
        XCTAssertEqual(learned.first?.scopeName, "Slack")
        XCTAssertEqual(WritingRuleScope.app(bundleId: "Slack.EXE"), .app(bundleId: "slack"))
    }

    func testAWindowsBrowserResolvesToThePagesHost() {
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: "msedge.exe", url: "https://www.example.com/chat/1"), .website(host: "example.com")!)
        XCTAssertEqual(WritingRuleScope.resolve(bundleId: "msedge", url: "https://example.com/x"), .website(host: "example.com")!)
        XCTAssertTrue(CaptureFloor.isBrowser("Chrome.exe"))
        XCTAssertFalse(CaptureFloor.isBrowser("slack.exe"))
    }

    func testThreeDraftsWrittenOnWindowsAndEditedGiveRulesFromEdits() async throws {
        for step in 0..<3 {
            try send("will look later today (\(step))", title: "Chat \(step)", at: Double(step) * 30,
                     draft: "Hi Ana! Thanks so much for the update, I will have a look at it later today. (\(step))")
        }
        let edits = capture.replyDraftEdits()
        XCTAssertEqual(edits.count, 3)
        XCTAssertEqual(edits.first?.scope, .app(bundleId: "slack"))
        let report = await run(FakeAgent())
        XCTAssertEqual(report.editScopes, [.app(bundleId: "slack")])
        XCTAssertTrue(rules.rules().contains { $0.scope == .app(bundleId: "slack") && $0.source == .edits })
    }

    func testADraftWrittenOnWindowsDoesNotPairWithAMessageSentOnAnotherComputer() throws {
        try ingest(windowsSlack, device: other, lines: ["Ana Lopez", "Ana: hi"], inputs: [], at: 0)
        capture.recordReplyDraft(WrittenReplyDraft(app: draftSlack, title: "Ana Lopez", url: nil, text: "Hi Ana! Sounds good, see you at ten.", device: laptop),
                                 now: t0.addingTimeInterval(1))
        let history = ["Ana Lopez", "Ana: hi"]
        try ingest(windowsSlack, device: other, lines: history + ["sounds good see you"], inputs: ["sounds good see you"], at: 3)
        try ingest(windowsSlack, device: other, lines: history + ["sounds good see you"], inputs: [], at: 5)
        XCTAssertTrue(capture.replyDraftEdits().isEmpty, "another computer sent it")
        // The same send from the laptop pairs.
        try send("sounds good see you", at: 100, draft: "Hi Ana! Sounds good, see you at ten.")
        XCTAssertEqual(capture.replyDraftEdits().count, 1)
    }

    func testTheReplyPromptHasTheAppsRulesAndRecentWindowsMessages() async throws {
        for (index, text) in messages.enumerated() { try send(text, title: "Chat \(index)", at: Double(index) * 20) }
        await run(FakeAgent())
        let block = ReplyVoice.block(store: capture, captureEnabled: true, privacy: CapturePrivacy(), app: draftSlack, windowTitle: "Ana Lopez", url: nil,
                                     conversation: "Ana: are you free at ten?", kind: .chat, rules: rules.rules(), now: t0.addingTimeInterval(10_100))
        XCTAssertTrue(block.contains("Keeps replies to one short line."), block)
        XCTAssertTrue(block.contains("Yes, ten works for me."), block)
    }
}
