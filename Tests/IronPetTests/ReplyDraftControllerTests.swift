import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class ReplyDraftControllerTests: XCTestCase {
    private struct FakeFocus: DictationFocusReader {
        var focus: DictationFocus
        func current() -> DictationFocus { focus }
    }

    private final class Spy: @unchecked Sendable {
        var reads = 0
        var prompts: [String] = []
        var delivered: [String] = []
        var chats: [FrontSelection] = []
    }

    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 10)
    private let mail = CaptureApp(bundleId: "com.apple.mail", name: "Mail", pid: 11)

    private nonisolated static func window(_ app: CaptureApp, _ lines: [String]) -> WindowRead {
        WindowRead(app: app, title: "Thread", url: nil, root: AXNode(role: "Window", children: [
            AXNode(role: "Group", children: lines.map { AXNode(role: "StaticText", value: $0) }),
            AXNode(role: "TextArea", description: "Message", children: []),
        ]))
    }

    private func controller(app: CaptureApp? = nil, focus: DictationFocus = .none, privacy: CapturePrivacy = CapturePrivacy(), spy: Spy,
                            lines: [String] = ["Ana", "Kannst du morgen die Folien schicken?"], answer: String = "Ja, mache ich.",
                            outcome: DictationOutcome = .inserted, trusted: Bool = true) -> ReplyDraftController {
        let app = app ?? slack
        var dependencies = ReplyDraftController.Dependencies()
        dependencies.isTrusted = { trusted }
        dependencies.frontmost = { app }
        dependencies.focus = FakeFocus(focus: focus)
        dependencies.read = { _ in
            spy.reads += 1
            return Self.window(app, lines)
        }
        dependencies.context = { _ in "About the user:\nWrites short messages." }
        dependencies.petName = { "Ghost" }
        dependencies.tone = { _ in "" }
        dependencies.draft = { prompt in
            spy.prompts.append(prompt)
            return .success(answer)
        }
        dependencies.deliver = { text in
            spy.delivered.append(text)
            return outcome
        }
        dependencies.openChat = { spy.chats.append($0) }
        dependencies.anchor = { _ in nil }
        return ReplyDraftController(privacy: { privacy }, dependencies: dependencies)
    }

    // MARK: S1, S5, S6

    func testThePressReadsTheWindowAndShowsADraftThatAnswersTheLastMessage() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        XCTAssertEqual(drafts.state, .ready("Ja, mache ich."))
        XCTAssertEqual(spy.reads, 1)
        let prompt = spy.prompts.first ?? ""
        XCTAssertTrue(prompt.contains("Kannst du morgen die Folien schicken?"), "the conversation is in the prompt")
        XCTAssertTrue(prompt.contains("Writes short messages."), "the user's context is in the prompt")
        XCTAssertTrue(prompt.contains("same language as the conversation"), "the draft follows the conversation's language")
    }

    func testAnyAppWorksWithoutSetup() async {
        let spy = Spy()
        let drafts = controller(app: mail, spy: spy, lines: ["Subject: Invoice 42", "Please confirm the amount."])
        await drafts.run()
        XCTAssertEqual(drafts.state, .ready("Ja, mache ich."))
        XCTAssertTrue(spy.prompts.first?.contains("Please confirm the amount.") == true)
        XCTAssertTrue(spy.prompts.first?.contains("Mail") == true)
    }

    func testAFailedAgentShowsTheReasonAndNothingIsInserted() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.setDependencies { $0.draft = { _ in .failure(ReflectionError("the agent did not answer within 60 seconds")) } }
        await drafts.run()
        XCTAssertEqual(drafts.state, .message("No draft: the agent did not answer within 60 seconds"))
        XCTAssertTrue(spy.delivered.isEmpty)
    }

    // MARK: S2

    func testInsertPutsTheDraftInTheFieldAndClosesThePanel() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        drafts.insert()
        await Task.yield()
        for _ in 0..<20 where drafts.state != .idle { await Task.yield() }
        XCTAssertEqual(spy.delivered, ["Ja, mache ich."])
        XCTAssertEqual(drafts.state, .idle)
    }

    func testInsertThatOnlyReachedTheClipboardSaysSo() async {
        let spy = Spy()
        let drafts = controller(spy: spy, outcome: .copied(.noField))
        await drafts.run()
        drafts.insert()
        for _ in 0..<20 where drafts.state == .ready("Ja, mache ich.") { await Task.yield() }
        guard case .message(let text) = drafts.state else { return XCTFail("expected a message, got \(drafts.state)") }
        XCTAssertTrue(text.contains("Cmd+V"))
    }

    // MARK: S3

    func testEditOpensTheChatWithTheDraftAndTheConversation() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        drafts.edit()
        let selection = spy.chats.first
        XCTAssertEqual(spy.chats.count, 1)
        XCTAssertTrue(selection?.text.contains("Ja, mache ich.") == true)
        XCTAssertTrue(selection?.text.contains("Kannst du morgen die Folien schicken?") == true)
        XCTAssertEqual(selection?.appName, "Slack")
        XCTAssertEqual(drafts.state, .idle)
        XCTAssertTrue(spy.delivered.isEmpty, "Edit inserts nothing")
    }

    func testTheChatKeepsTheContextForTheNextMessage() {
        let model = ChatHarness().model
        let context = FrontSelection(text: "Your draft reply:\nJa.", appName: "Slack")
        model.beginReplyEdit(context)
        XCTAssertEqual(model.attachedSelection, context)
        XCTAssertEqual(model.input, "", "the user says what to change")
    }

    // MARK: S4

    func testDiscardClosesThePanelAndTouchesNoField() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        drafts.discard()
        XCTAssertEqual(drafts.state, .idle)
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertTrue(spy.chats.isEmpty)
    }

    func testThePanelReportsWhenItShouldShowAndHide() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var shown: [Bool] = []
        drafts.onVisibility = { shown.append($0) }
        await drafts.run()
        drafts.discard()
        XCTAssertEqual(shown.first, true)
        XCTAssertEqual(shown.last, false)
    }

    // MARK: S7

    func testASecureFieldMeansNothingIsRead() async {
        let spy = Spy()
        let drafts = controller(focus: .secure, spy: spy)
        await drafts.run()
        XCTAssertEqual(spy.reads, 0)
        XCTAssertTrue(spy.prompts.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.secureField.message))
    }

    func testADeniedAppMeansNothingIsRead() async {
        let spy = Spy()
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 12)
        let floor = controller(app: vault, spy: spy)
        await floor.run()
        XCTAssertEqual(spy.reads, 0, "the hard floor holds")
        guard case .message(let text) = floor.state else { return XCTFail("expected a message") }
        XCTAssertTrue(text.contains("deny list"))

        let privacy = CapturePrivacy()
        privacy.setExcluded(["Slack"])
        let user = controller(privacy: privacy, spy: spy)
        await user.run()
        XCTAssertEqual(spy.reads, 0, "the user's deny list holds")
        XCTAssertTrue(spy.prompts.isEmpty)
    }

    func testAPrivateBrowserWindowIsReadForNothing() async {
        let spy = Spy()
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 13)
        let drafts = controller(app: safari, spy: spy)
        drafts.setDependencies {
            $0.read = { app in WindowRead(app: app, title: "Private Browsing", url: "https://example.com/", root: AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "secret")])) }
        }
        await drafts.run()
        XCTAssertTrue(spy.prompts.isEmpty, "a private window never reaches the agent")
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.denied(.privateWindow).message))
    }

    func testABrowserPageWhoseAddressIsInItsWebAreaIsDrafted() async {
        // A browser does not put the address on the window; it is on the page's web area, as in Gmail.
        let spy = Spy()
        let chrome = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 14)
        let drafts = controller(app: chrome, spy: spy)
        drafts.setDependencies {
            $0.read = { app in
                WindowRead(app: app, title: "Inbox - Gmail", url: nil, root: AXNode(role: "Window", children: [
                    AXNode(role: "WebArea", url: "https://mail.google.com/mail/u/0/#inbox", children: [
                        AXNode(role: "StaticText", value: "Kannst du morgen die Folien schicken?"),
                    ]),
                ]))
            }
        }
        await drafts.run()
        XCTAssertEqual(drafts.state, .ready("Ja, mache ich."))
        XCTAssertTrue(spy.prompts.first?.contains("Kannst du morgen die Folien schicken?") == true)
    }

    func testABrowserWindowWithNoAddressStillFailsClosed() async {
        let spy = Spy()
        let chrome = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 14)
        let drafts = controller(app: chrome, spy: spy)
        drafts.setDependencies {
            $0.read = { app in WindowRead(app: app, title: "Inbox", url: nil, root: AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "hi")])) }
        }
        await drafts.run()
        XCTAssertTrue(spy.prompts.isEmpty, "an address that cannot be read is treated as unsafe")
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.denied(.unsafeURL).message))
    }

    func testChoosingATonewritesTheDraftAgainFromTheSameReadInThatTone() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.setDependencies { $0.tone = { "TONE-\($0.rawValue)" } }
        await drafts.run()
        XCTAssertTrue(spy.prompts.first?.contains("TONE-chat") == true, "a press in Slack is detected as chat")
        drafts.choose(.email)
        await Self.waitUntil { spy.prompts.count == 2 && drafts.state == .ready("Ja, mache ich.") }
        XCTAssertEqual(drafts.kind, .email)
        XCTAssertTrue(spy.prompts.last?.contains("TONE-email") == true)
        XCTAssertTrue(spy.prompts.last?.contains("Kannst du morgen die Folien schicken?") == true, "the same conversation is used")
        XCTAssertEqual(spy.reads, 1, "the window is not read again")
    }

    func testChoosingTheSameToneOrNothingToDraftDoesNotAskTheAgain() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.choose(.chat)
        XCTAssertEqual(drafts.kind, .chat, "the tone is kept for the next draft")
        XCTAssertTrue(spy.prompts.isEmpty, "with no conversation read there is nothing to draft")
        await drafts.run()
        XCTAssertEqual(spy.prompts.count, 1, "a new press reads and drafts once")
        XCTAssertEqual(drafts.kind, .chat, "a new press detects the kind again, here from Slack")
        drafts.choose(.chat)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(spy.prompts.count, 1, "the tone already in use is not drafted again")
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testWithoutAccessibilityThePressExplainsWhy() async {
        let spy = Spy()
        let drafts = controller(spy: spy, trusted: false)
        await drafts.run()
        XCTAssertEqual(spy.reads, 0)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noAccess.message))
    }

    func testTheReadIsNotStored() async {
        // The controller has no store: the only places a read goes are the prompt and the Edit context, both in memory.
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        drafts.discard()
        XCTAssertEqual(drafts.state, .idle)
        XCTAssertNil(drafts.anchorFrame)
    }

    // MARK: S8

    func testInlineEditDeliversTheEditedTextWithoutRelayoutAndRefocusesFirst() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var order: [String] = []
        drafts.setDependencies {
            $0.refocus = { app in order.append("refocus:\(app.bundleId)") }
            $0.deliver = { text in
                order.append("deliver:\(text)")
                spy.delivered.append(text)
                return .inserted
            }
        }
        await drafts.run()
        let tickBefore = drafts.layoutTick
        drafts.updateDraft("Ja, schicke ich um 10 Uhr.")
        XCTAssertEqual(drafts.state, .ready("Ja, schicke ich um 10 Uhr."))
        XCTAssertEqual(drafts.layoutTick, tickBefore, "typing inside the draft box does not trigger a panel resize")
        drafts.insert()
        await Self.waitUntil { drafts.state == .idle }
        XCTAssertEqual(order, ["refocus:com.tinyspeck.slackmacgap", "deliver:Ja, schicke ich um 10 Uhr."])
    }

    func testTypingInMiddleOfDraftKeepsCursorInPlace() throws {
        let drafts = controller(spy: Spy())
        drafts.loadPreview(.ready("Awesome, thanks for cleaning that up!"))
        let host = NSHostingView(rootView: ReplyDraftView(controller: drafts))
        host.frame = CGRect(x: 0, y: 0, width: ReplyDraftView.defaultWidth, height: 180)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let textView = try XCTUnwrap(Self.findTextView(in: host), "ReplyDraftView should host an NSTextView")
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 8, length: 0))
        for (offset, char) in " really".enumerated() {
            textView.insertText(String(char), replacementRange: textView.selectedRange())
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertEqual(textView.selectedRange(), NSRange(location: 8 + offset + 1, length: 0),
                           "caret must advance one character at a time instead of jumping to the end")
        }
        XCTAssertEqual(drafts.draftText, "Awesome, really thanks for cleaning that up!")
        XCTAssertEqual(drafts.state, .ready("Awesome, really thanks for cleaning that up!"))
    }

    private static func findTextView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for sub in view.subviews {
            if let tv = findTextView(in: sub) { return tv }
        }
        return nil
    }

    func testIdealHeightGrowsWithDraftLengthAndCapsForScrolling() {
        let reading = ReplyDraftPanel.idealHeight(for: .reading, width: ReplyDraftView.defaultWidth)
        let drafting = ReplyDraftPanel.idealHeight(for: .drafting, width: ReplyDraftView.defaultWidth)
        let short = ReplyDraftPanel.idealHeight(for: .ready("Sounds good!"), width: ReplyDraftView.defaultWidth)
        let long = ReplyDraftPanel.idealHeight(for: .ready(Array(repeating: "A paragraph of a detailed reply to review.", count: 25).joined(separator: "\n\n")),
                                               width: ReplyDraftView.defaultWidth)
        XCTAssertLessThan(reading, drafting)
        XCTAssertLessThan(drafting, short)
        XCTAssertLessThan(short, long)
        XCTAssertEqual(long, ReplyDraftPanel.maxAutoHeight, "very long drafts cap and scroll instead of overflowing the screen")
    }

    func testTheShortcutRegistersOnlyWhenSet() {
        let hotkeys = Config.Hotkeys()
        XCTAssertNotNil(Shortcut(hotkeys.replyDraft))
        var cleared = hotkeys
        cleared.replyDraft = ""
        XCTAssertNil(Shortcut(cleared.replyDraft), "a cleared shortcut registers nothing")
        var changed = hotkeys
        changed.replyDraft = "cmd+opt+shift+r"
        XCTAssertNotEqual(Shortcut(changed.replyDraft), Shortcut(hotkeys.replyDraft))
    }
}
