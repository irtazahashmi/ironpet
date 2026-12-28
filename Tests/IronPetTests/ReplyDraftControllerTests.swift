import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetMacServer

@MainActor
final class ReplyDraftControllerTests: XCTestCase {
    /// A field with text and a selection. `accepts` says whether Accessibility takes a write.
    private final class Field: DictationField {
        var text: String?
        var selectedText: String?
        var accepts = true
        var canSelectAll = true
        var prefersPaste = false
        private(set) var inserted: [String] = []
        private(set) var replaced: [String] = []
        private(set) var selectedAll = 0
        var frame: CGRect? { CGRect(x: 100, y: 100, width: 300, height: 40) }

        init(text: String? = "", selection: String? = "") {
            self.text = text
            selectedText = selection
        }

        /// When set, a write changes the text but reports failure, like an app whose read-back does not match.
        var writesButReportsFailure = false

        func insert(_ text: String) -> Bool {
            if writesButReportsFailure { self.text = (self.text ?? "") + text; return false }
            guard accepts else { return false }
            inserted.append(text)
            if let selected = selectedText, !selected.isEmpty, let range = self.text?.range(of: selected) { self.text?.replaceSubrange(range, with: text) }
            return true
        }

        func replaceAll(_ text: String) -> Bool {
            if writesButReportsFailure { self.text = text + " "; return false }
            guard accepts else { return false }
            replaced.append(text)
            self.text = text
            return true
        }

        func selectAll() -> Bool {
            selectedAll += 1
            return canSelectAll
        }
    }

    private struct FakeFocus: DictationFocusReader {
        var focus: DictationFocus
        func current() -> DictationFocus { focus }
    }

    private final class Spy: @unchecked Sendable {
        var reads = 0
        var ocrCalls = 0
        var prompts: [String] = []
        var delivered: [(text: String, target: DictationDelivery.Target)] = []
        var runs: [ReplyRun] = []
    }

    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", pid: 10)
    private let mail = CaptureApp(bundleId: "com.apple.mail", name: "Mail", pid: 11)

    private nonisolated static func window(_ app: CaptureApp, _ lines: [String]) -> WindowRead {
        WindowRead(app: app, title: "Thread", url: nil, root: AXNode(role: "Window", children: [
            AXNode(role: "Group", children: lines.map { AXNode(role: "StaticText", value: $0) }),
            AXNode(role: "TextArea", description: "Message", children: []),
        ]))
    }

    private func controller(app: CaptureApp? = nil, focus: DictationFocus? = nil, field: Field = Field(), privacy: CapturePrivacy = CapturePrivacy(),
                            spy: Spy, lines: [String] = ["Ana", "Kannst du morgen die Folien schicken?"], answer: String = "Ja, mache ich.",
                            outcome: DictationOutcome = .inserted, trusted: Bool = true) -> ReplyDraftController {
        let app = app ?? slack
        var dependencies = ReplyDraftController.Dependencies()
        dependencies.isTrusted = { trusted }
        dependencies.frontmost = { app }
        dependencies.focus = FakeFocus(focus: focus ?? .field(field))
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
        dependencies.deliver = { text, target in
            spy.delivered.append((text, target))
            return outcome
        }
        dependencies.recordRun = { spy.runs.append($0) }
        return ReplyDraftController(privacy: { privacy }, dependencies: dependencies)
    }

    // MARK: Nothing to reply to (#643)

    func testTheAgentSayingThereIsNothingToReplyToLeavesTheFieldUnchanged() async {
        let spy = Spy()
        let drafts = controller(spy: spy, answer: ReplyDraft.noReplyMarker)
        await drafts.run()
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noReplyNeeded.message), "S5")
        XCTAssertTrue(spy.delivered.isEmpty, "S5")
    }

    // MARK: Kept runs (#718)

    func testAWrittenDraftEndsInOneRunWithPromptAnswerAndDraft() async {
        let spy = Spy()
        await controller(spy: spy, answer: "Ja, mache ich.").run()
        XCTAssertEqual(spy.runs.count, 1, "S1")
        XCTAssertEqual(spy.runs.first?.outcome, .written, "S1")
        XCTAssertEqual(spy.runs.first?.prompt, spy.prompts.first, "S1")
        XCTAssertEqual(spy.runs.first?.answer, "Ja, mache ich.", "S1")
        XCTAssertEqual(spy.runs.first?.draft, "Ja, mache ich.", "S1")
        XCTAssertEqual(spy.runs.first?.app, slack, "S1")
    }

    func testNoReplyEndsInARunWithNoDraft() async {
        let spy = Spy()
        await controller(spy: spy, answer: ReplyDraft.noReplyMarker).run()
        XCTAssertEqual(spy.runs.map(\.outcome), [.noReply], "S1")
        XCTAssertEqual(spy.runs.first?.answer, ReplyDraft.noReplyMarker, "S1")
        XCTAssertNil(spy.runs.first?.draft)
    }

    func testAnAgentFailureEndsInAnErrorRun() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.setDependencies { $0.draft = { _ in .failure(ReflectionError("timed out")) } }
        await drafts.run()
        XCTAssertEqual(spy.runs.map(\.outcome), [.error], "S1")
        XCTAssertEqual(spy.runs.first?.detail, "timed out")
        XCTAssertNil(spy.runs.first?.answer)
    }

    func testARunThatStopsBeforeTheAgentKeepsNothing() async {
        let spy = Spy()
        await controller(spy: spy, trusted: false).run()
        XCTAssertTrue(spy.runs.isEmpty)
    }

    // MARK: OCR fallback

    private let viber = CaptureApp(bundleId: "com.viber.osx", name: "Rakuten Viber", pid: 12)
    private let viberChat = (1...12).map { "Ana: message number \($0) about the slides for tomorrow" } + ["Kannst du morgen die Folien schicken?"]

    /// A window that gives only chrome through Accessibility, with a window id, and an OCR that returns `lines`.
    private func viberController(spy: Spy, app: CaptureApp? = nil, field: Field = Field(), privacy: CapturePrivacy = CapturePrivacy(),
                                 focus: DictationFocus? = nil, answer: String = "Ja, mache ich.", ocr: [String]?) -> ReplyDraftController {
        let app = app ?? viber
        let drafts = controller(app: app, focus: focus, field: field, privacy: privacy, spy: spy, lines: ["Rakuten Viber", "Search"], answer: answer)
        drafts.setDependencies {
            $0.read = { _ in
                spy.reads += 1
                var read = Self.window(app, ["Rakuten Viber", "Search"])
                read.windowID = 42
                return read
            }
            $0.ocr = { _, _ in
                spy.ocrCalls += 1
                return ocr
            }
        }
        return drafts
    }

    func testThinAccessibilityTextFallsBackToTheOCRTextOfTheWindow() async {
        let spy = Spy()
        let drafts = viberController(spy: spy, ocr: viberChat)
        await drafts.run()
        XCTAssertEqual(spy.ocrCalls, 1)
        XCTAssertEqual(spy.delivered.map(\.text), ["Ja, mache ich."])
        XCTAssertTrue(spy.prompts.first?.contains("Kannst du morgen die Folien schicken?") == true)
        XCTAssertEqual(drafts.lastSource, .ocr, "S5: the source is recorded")
    }

    func testAnAccessibilityConversationAboveTheThresholdNeverCallsOCR() async {
        let spy = Spy()
        let drafts = controller(spy: spy, lines: viberChat)
        drafts.setDependencies {
            $0.read = { _ in
                var read = Self.window(self.slack, self.viberChat)
                read.windowID = 42
                return read
            }
            $0.ocr = { _, _ in spy.ocrCalls += 1; return ["x"] }
        }
        await drafts.run()
        XCTAssertEqual(spy.ocrCalls, 0)
        XCTAssertEqual(drafts.lastSource, .accessibility)
        XCTAssertEqual(spy.delivered.count, 1)
    }

    func testNoScreenshotIsTakenForADeniedAppAPrivateWindowOrAPasswordField() async {
        let denied = CapturePrivacy()
        denied.setExcluded([viber.bundleId])
        let cases: [(CapturePrivacy, DictationFocus?, String)] = [
            (denied, nil, ReplyDraftSkip.denied(.deniedApp(viber.bundleId)).message),
            (CapturePrivacy(), .secure, ReplyDraftSkip.secureField.message),
        ]
        for (privacy, focus, expected) in cases {
            let spy = Spy()
            let drafts = viberController(spy: spy, privacy: privacy, focus: focus, ocr: viberChat)
            await drafts.run()
            XCTAssertEqual(spy.ocrCalls, 0)
            XCTAssertTrue(spy.delivered.isEmpty)
            XCTAssertEqual(drafts.state, .message(expected))
        }
    }

    func testNoScreenshotIsTakenForAPrivateWindowWithThinAccessibilityText() async {
        let spy = Spy()
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 13)
        let drafts = viberController(spy: spy, app: safari, ocr: viberChat)
        drafts.setDependencies {
            $0.read = { app in
                var read = WindowRead(app: app, title: "Private Browsing", url: "https://example.com/", root: AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "tab")]))
                read.windowID = 42
                return read
            }
        }
        await drafts.run()
        XCTAssertEqual(spy.ocrCalls, 0)
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.denied(.privateWindow).message))
    }

    func testAWindowWithNoMessagesAnywhereLeavesTheFieldAlone() async {
        let spy = Spy()
        let field = Field()
        let drafts = viberController(spy: spy, field: field, ocr: [])
        await drafts.run()
        XCTAssertEqual(spy.ocrCalls, 1)
        XCTAssertTrue(spy.prompts.isEmpty, "chrome only: the agent is not asked")
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noConversation.message))
    }

    func testWithoutAScreenshotAndWithoutTextTheOverlaySaysItCannotReadTheWindow() async {
        let spy = Spy()
        let drafts = viberController(spy: spy, ocr: nil)
        drafts.setDependencies { $0.read = { _ in
            var read = WindowRead(app: self.viber, title: nil, url: nil, root: AXNode(role: "Window", children: []))
            read.windowID = 42
            return read
        } }
        await drafts.run()
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.cannotRead.message))
        XCTAssertTrue(spy.delivered.isEmpty)
    }

    func testTheAgentsNoReplyMarkerIsNeverWrittenIntoTheField() async {
        let spy = Spy()
        let drafts = viberController(spy: spy, answer: "\(ReplyDraft.noReplyMarker)\n", ocr: viberChat)
        await drafts.run()
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noReplyNeeded.message))
    }

    // MARK: S1

    func testAnEmptyFieldGetsAReplyToTheLastMessageWithNoPanel() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        await drafts.run()
        XCTAssertEqual(spy.delivered.map(\.text), ["Ja, mache ich."])
        XCTAssertEqual(spy.delivered.first?.target, .wholeField)
        XCTAssertEqual(drafts.state, .idle, "nothing stays on screen after the write")
        XCTAssertEqual(spy.reads, 1)
        let prompt = spy.prompts.first ?? ""
        XCTAssertTrue(prompt.contains("Kannst du morgen die Folien schicken?"))
        XCTAssertTrue(prompt.contains("Writes short messages."))
        XCTAssertTrue(prompt.contains("same language as the conversation"))
        XCTAssertFalse(prompt.contains("<instruction>"), "an empty field has no instruction")
    }

    func testTheAnimationShowsWhileTheAgentWorksAndTheFieldIsUntouchedUntilTheResultIsReady() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var states: [ReplyDraftController.State] = []
        let watch = drafts.$state.sink { states.append($0) }
        defer { watch.cancel() }
        var duringWork: ReplyDraftController.State?
        var deliveredBeforeResult = -1
        drafts.setDependencies {
            $0.draft = { _ in
                duringWork = drafts.state
                deliveredBeforeResult = spy.delivered.count
                return .success("Done.")
            }
        }
        await drafts.run()
        XCTAssertEqual(duringWork, .working)
        XCTAssertEqual(deliveredBeforeResult, 0, "nothing is written before the agent answers")
        XCTAssertTrue(states.contains(.working))
        XCTAssertEqual(drafts.anchorFrame, nil, "the anchor is dropped when the work ends")
    }

    func testTheOverlaySitsOnTheFieldFrame() async {
        let spy = Spy()
        let field = Field()
        let drafts = controller(field: field, spy: spy)
        var anchor: CGRect?
        drafts.setDependencies { $0.draft = { _ in anchor = drafts.anchorFrame; return .success("x") } }
        await drafts.run()
        XCTAssertEqual(anchor, field.frame)
        let frame = ReplyDraftOverlay.progressFrame(for: field.frame)
        XCTAssertEqual(frame, field.frame?.insetBy(dx: -ReplyDraftOverlay.outset, dy: -ReplyDraftOverlay.outset))
        let mark = ReplyDraftOverlay.progressFrame(for: nil, pointer: CGPoint(x: 50, y: 500))
        XCTAssertEqual(mark.size, CGSize(width: ReplyDraftOverlay.markSize, height: ReplyDraftOverlay.markSize), "no frame means a small mark")
    }

    func testAnyAppWorksWithoutSetup() async {
        let spy = Spy()
        let drafts = controller(app: mail, spy: spy, lines: ["Subject: Invoice 42", "Please confirm the amount."])
        await drafts.run()
        XCTAssertEqual(spy.delivered.map(\.text), ["Ja, mache ich."])
        XCTAssertTrue(spy.prompts.first?.contains("Please confirm the amount.") == true)
        XCTAssertTrue(spy.prompts.first?.contains("Mail") == true)
    }

    // MARK: S2

    func testTypedTextWithoutASelectionIsAnInstructionAndTheWholeFieldIsReplaced() async {
        let spy = Spy()
        let field = Field(text: "tell him yes but Friday is better", selection: "")
        let drafts = controller(field: field, spy: spy, answer: "Yes, but Friday works better for me.")
        await drafts.run()
        XCTAssertTrue(spy.prompts.first?.contains("<instruction>\ntell him yes but Friday is better\n</instruction>") == true)
        XCTAssertEqual(spy.delivered.first?.text, "Yes, but Friday works better for me.")
        XCTAssertEqual(spy.delivered.first?.target, .wholeField)
    }

    func testWholeFieldDeliveryReplacesTheTextAndLeavesTheClipboardAlone() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        let field = Field(text: "tell him yes", selection: "")
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: { true }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.", replacing: .wholeField)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(field.text, "Yes, Friday.", "the instruction text is gone")
        XCTAssertEqual(board.string(forType: .string), "before")
    }

    func testWholeFieldDeliveryFallsBackToSelectAllAndPaste() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        let field = Field(text: "tell him yes", selection: "")
        field.accepts = false
        var pasted = 0
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: {
            pasted += 1
            _ = board.string(forType: .string) // the app reads the clipboard
            return true
        }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.", replacing: .wholeField)
        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(field.selectedAll, 1, "everything is selected first so the paste replaces all of it")
        XCTAssertEqual(pasted, 1)
        XCTAssertEqual(board.string(forType: .string), "before", "the clipboard comes back")
    }

    func testWholeFieldDeliveryThatCannotSelectPastesNothing() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let field = Field(text: "tell him yes", selection: "")
        field.accepts = false
        field.canSelectAll = false
        var pasted = 0
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: { pasted += 1; return true }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.", replacing: .wholeField)
        XCTAssertEqual(outcome, .copied(.pasteBlocked))
        XCTAssertEqual(pasted, 0, "a paste without a selection would add to the text, so none is sent")
        XCTAssertEqual(field.text, "tell him yes")
    }

    func testWebEditorSelectionDeliveryPastesAndNeverWritesThroughAccessibility() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        let field = Field(text: "", selection: "")
        field.prefersPaste = true
        var pasted = 0
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: {
            pasted += 1
            _ = board.string(forType: .string)
            return true
        }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.")
        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(pasted, 1)
        XCTAssertTrue(field.inserted.isEmpty)
        XCTAssertTrue(field.replaced.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "before", "the clipboard comes back")
    }

    func testWebEditorWholeFieldDeliverySelectsAllThenPastes() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let field = Field(text: "tell him yes", selection: "")
        field.prefersPaste = true
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: {
            _ = board.string(forType: .string)
            return true
        }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.", replacing: .wholeField)
        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(field.selectedAll, 1)
        XCTAssertTrue(field.inserted.isEmpty)
        XCTAssertTrue(field.replaced.isEmpty)
    }

    func testNativeFieldInsertsThroughAccessibilityAndLeavesTheClipboardAlone() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        let count = board.changeCount
        let field = Field(text: "", selection: "")
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: { XCTFail("no paste"); return true }, settle: {})
        let outcome = await delivery.deliver("Yes, Friday.")
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(board.changeCount, count)
    }

    func testAWriteThatChangedTheFieldButFailedItsReadBackIsNotPastedAgain() async {
        for target in [DictationDelivery.Target.selection, .wholeField] {
            let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            let field = Field(text: "tell him yes", selection: "")
            field.writesButReportsFailure = true
            let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: { XCTFail("no paste"); return true }, settle: {})
            let outcome = await delivery.deliver("Yes, Friday.", replacing: target)
            XCTAssertEqual(outcome, .inserted)
            XCTAssertEqual(field.selectedAll, 0)
        }
    }

    func testOnlyChromiumWebAreasCountAsWebEditors() {
        XCTAssertTrue(WebEditor.isChromiumWebEditor(ancestorRoles: ["AXGroup", "AXWebArea"], frameworks: ["Electron Framework.framework"]))
        XCTAssertFalse(WebEditor.isChromiumWebEditor(ancestorRoles: ["AXGroup", "AXWebArea"], frameworks: ["Mail.framework"]), "a WebKit view in a native app")
        XCTAssertFalse(WebEditor.isChromiumWebEditor(ancestorRoles: ["AXGroup", "AXScrollArea"], frameworks: ["Electron Framework.framework"]))
    }

    // MARK: Recording drafts for edit learning (#679)

    func testAWholeFieldDraftThatLandedIsRecordedAndARewriteOrAClipboardCopyIsNot() async {
        var recorded: [WrittenReplyDraft] = []
        func run(_ field: Field, outcome: DictationOutcome = .inserted) async {
            let drafts = controller(field: field, spy: Spy(), answer: "Ja, mache ich.", outcome: outcome)
            drafts.setDependencies { $0.recordDraft = { recorded.append($0) } }
            await drafts.run()
        }
        await run(Field())
        XCTAssertEqual(recorded, [WrittenReplyDraft(app: slack, title: "Thread", url: nil, text: "Ja, mache ich.")])
        await run(Field(text: "Hi Ana. Send me the deck.", selection: "Send me the deck."))
        await run(Field(), outcome: .copied(.pasteBlocked))
        XCTAssertEqual(recorded.count, 1, "a rewrite changes part of the field, and a copy may never reach it")
    }

    // MARK: S3

    func testASelectionIsRewrittenInPlaceWithTheRestOfTheFieldAsContext() async {
        let spy = Spy()
        let field = Field(text: "Hi Ana. Send me the deck. Thanks.", selection: "Send me the deck.")
        let drafts = controller(field: field, spy: spy, answer: "Could you send me the deck?")
        await drafts.run()
        XCTAssertEqual(spy.delivered.first?.text, "Could you send me the deck?")
        XCTAssertEqual(spy.delivered.first?.target, .selection)
        let prompt = spy.prompts.first ?? ""
        XCTAssertTrue(prompt.contains("<selection>\nSend me the deck.\n</selection>"))
        XCTAssertTrue(prompt.contains("<field>\nHi Ana. Send me the deck. Thanks.\n</field>"))
    }

    func testSelectionDeliveryChangesOnlyTheSelectedSentence() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let field = Field(text: "Hi Ana. Send me the deck. Thanks.", selection: "Send me the deck.")
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: { true }, settle: {})
        let outcome = await delivery.deliver("Could you send me the deck?", replacing: .selection)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(field.text, "Hi Ana. Could you send me the deck? Thanks.")
        XCTAssertTrue(field.replaced.isEmpty, "the rest of the field is not rewritten")
    }

    func testSelectionDeliveryPastesOverTheSelectionAndRestoresTheClipboard() async {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("before", forType: .string)
        let field = Field(text: "Hi Ana. Send me the deck.", selection: "Send me the deck.")
        field.accepts = false
        let delivery = DictationDelivery(focus: FakeFocus(focus: .field(field)), board: board, sendPaste: {
            _ = board.string(forType: .string)
            return true
        }, settle: {})
        let outcome = await delivery.deliver("Could you send it?", replacing: .selection)
        XCTAssertEqual(outcome, .pasted)
        XCTAssertEqual(field.selectedAll, 0, "the selection is kept, not widened")
        XCTAssertEqual(board.string(forType: .string), "before")
    }

    // MARK: S6

    func testTheHotkeyAgainCancelsAndWritesNothing() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var release: CheckedContinuation<Void, Never>?
        drafts.setDependencies {
            $0.draft = { _ in
                await withCheckedContinuation { release = $0 }
                return .success("Too late.")
            }
        }
        drafts.press()
        await Self.waitUntil { release != nil }
        XCTAssertEqual(drafts.state, .working)
        drafts.press()
        XCTAssertEqual(drafts.state, .idle, "the second press stops the work and the animation")
        release?.resume()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(spy.delivered.isEmpty, "the field is exactly as before")
        XCTAssertEqual(drafts.state, .idle)
    }

    func testEscapeCancelsWhileWorkingAndDoesNothingOtherwise() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.cancel()
        XCTAssertEqual(drafts.state, .idle)
        var release: CheckedContinuation<Void, Never>?
        drafts.setDependencies {
            $0.draft = { _ in
                await withCheckedContinuation { release = $0 }
                return .success("Too late.")
            }
        }
        drafts.press()
        await Self.waitUntil { release != nil }
        drafts.cancel()
        XCTAssertEqual(drafts.state, .idle)
        release?.resume()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .idle)
    }

    func testAFieldThatChangedWhileWorkingIsNotOverwritten() async {
        let spy = Spy()
        let field = Field(text: "tell him yes", selection: "")
        let drafts = controller(field: field, spy: spy)
        drafts.setDependencies {
            $0.draft = { _ in
                field.text = "tell him yes, and more"
                return .success("Yes.")
            }
        }
        await drafts.run()
        XCTAssertTrue(spy.delivered.isEmpty)
        guard case .message(let text) = drafts.state else { return XCTFail("expected a message") }
        XCTAssertTrue(text.contains("nothing was written"))
    }

    func testAnotherAppInFrontWhenTheResultIsReadyIsNotWrittenTo() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var front = slack
        drafts.setDependencies {
            $0.frontmost = { front }
            $0.draft = { _ in
                front = self.mail
                return .success("Yes.")
            }
        }
        await drafts.run()
        XCTAssertTrue(spy.delivered.isEmpty)
        guard case .message = drafts.state else { return XCTFail("expected a message") }
    }

    // MARK: Errors

    func testAFailedAgentShowsTheReasonAndNothingIsWritten() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        drafts.setDependencies { $0.draft = { _ in .failure(ReflectionError("the agent did not answer within 60 seconds")) } }
        await drafts.run()
        XCTAssertEqual(drafts.state, .message("No draft: the agent did not answer within 60 seconds"))
        XCTAssertTrue(spy.delivered.isEmpty)
    }

    func testAnEmptyAnswerWritesNothing() async {
        let spy = Spy()
        let drafts = controller(spy: spy, answer: "  \n ")
        await drafts.run()
        XCTAssertEqual(drafts.state, .message("The agent returned an empty draft."))
        XCTAssertTrue(spy.delivered.isEmpty)
    }

    func testAResultThatOnlyReachedTheClipboardSaysSo() async {
        let spy = Spy()
        let drafts = controller(spy: spy, outcome: .copied(.pasteBlocked))
        await drafts.run()
        guard case .message(let text) = drafts.state else { return XCTFail("expected a message, got \(drafts.state)") }
        XCTAssertTrue(text.contains("Cmd+V"))
    }

    func testNoFieldInFocusShowsAMessageAndReadsNothing() async {
        let spy = Spy()
        let drafts = controller(focus: DictationFocus.none, spy: spy)
        await drafts.run()
        XCTAssertEqual(spy.reads, 0)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noField.message))
    }

    func testWithoutAccessibilityThePressExplainsWhy() async {
        let spy = Spy()
        let drafts = controller(spy: spy, trusted: false)
        await drafts.run()
        XCTAssertEqual(spy.reads, 0)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.noAccess.message))
    }

    func testTheMessageSitsBelowTheFieldAndAboveItWhenThereIsNoRoom() {
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 200, height: 30)
        let high = CGRect(x: screen.minX + 100, y: screen.midY, width: 300, height: 40)
        XCTAssertLessThan(ReplyDraftOverlay.messageOrigin(for: size, anchor: high).y, high.minY, "below the field")
        let low = CGRect(x: screen.minX + 100, y: screen.minY, width: 300, height: 40)
        XCTAssertGreaterThan(ReplyDraftOverlay.messageOrigin(for: size, anchor: low).y, low.maxY - 1, "above the field")
    }

    // MARK: S9

    func testASecureFieldMeansNothingIsReadOrWritten() async {
        let spy = Spy()
        let drafts = controller(focus: .secure, spy: spy)
        await drafts.run()
        XCTAssertEqual(spy.reads, 0)
        XCTAssertTrue(spy.prompts.isEmpty)
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.secureField.message))
    }

    func testADeniedAppMeansNothingIsReadOrWritten() async {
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
        XCTAssertTrue(spy.delivered.isEmpty)
    }

    func testAPrivateBrowserWindowIsReadForNothingAndWrittenNothing() async {
        let spy = Spy()
        let safari = CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 13)
        let drafts = controller(app: safari, spy: spy)
        drafts.setDependencies {
            $0.read = { app in WindowRead(app: app, title: "Private Browsing", url: "https://example.com/", root: AXNode(role: "Window", children: [AXNode(role: "StaticText", value: "secret")])) }
        }
        await drafts.run()
        XCTAssertTrue(spy.prompts.isEmpty, "a private window never reaches the agent")
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.denied(.privateWindow).message))
    }

    func testADeniedHostIsNotWrittenTo() async {
        let spy = Spy()
        let chrome = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 14)
        let drafts = controller(app: chrome, spy: spy)
        drafts.setDependencies {
            $0.read = { app in
                WindowRead(app: app, title: "Vault", url: nil, root: AXNode(role: "Window", children: [
                    AXNode(role: "WebArea", url: "https://vault.bitwarden.com/x", children: [AXNode(role: "StaticText", value: "hi")]),
                ]))
            }
        }
        await drafts.run()
        XCTAssertTrue(spy.prompts.isEmpty)
        XCTAssertTrue(spy.delivered.isEmpty)
        XCTAssertEqual(drafts.state, .message(ReplyDraftSkip.denied(.deniedHost("vault.bitwarden.com")).message))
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
        XCTAssertEqual(spy.delivered.map(\.text), ["Ja, mache ich."])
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

    // MARK: Tone seam

    private func tonePrompt(app: CaptureApp, field: Field = Field(), lines: [String] = ["Ana", "Kannst du morgen die Folien schicken?"]) async -> String {
        let spy = Spy()
        let drafts = controller(app: app, field: field, spy: spy, lines: lines)
        drafts.setDependencies { $0.tone = { "TONE-\($0.rawValue)" } }
        await drafts.run()
        return spy.prompts.first ?? ""
    }

    func testTheDetectedKindPicksTheTonePrompt() async {
        let chat = await tonePrompt(app: slack)
        XCTAssertTrue(chat.contains("TONE-chat"), "a press in Slack is chat")
        let email = await tonePrompt(app: mail)
        XCTAssertTrue(email.contains("TONE-email"), "a press in Mail is an email")
        let other = await tonePrompt(app: CaptureApp(bundleId: "com.example.unknown", name: "Unknown", pid: 20))
        XCTAssertTrue(other.contains("TONE-other"), "an unknown app is other text")
    }

    // MARK: S5

    func testALongSelectionInAnUnknownAppIsADocumentAndAChatStaysChat() async {
        let editor = CaptureApp(bundleId: "com.example.editor", name: "Editor", pid: 21)
        let text = String(repeating: "A sentence of the document. ", count: 12)
        let field = Field(text: text, selection: text)
        let document = await tonePrompt(app: editor, field: field)
        XCTAssertTrue(document.contains("TONE-document"), "the selection reaches the kind detection")
        XCTAssertTrue(document.contains("writing text for the user in a document"))
        XCTAssertTrue(document.contains("<selection>"), "the selection is still rewritten")
        let chat = await tonePrompt(app: slack, field: field)
        XCTAssertTrue(chat.contains("TONE-chat"), "a long selected message in Slack is still chat")
        let short = await tonePrompt(app: editor, field: Field(text: "Hi there", selection: "Hi"))
        XCTAssertTrue(short.contains("TONE-other"), "a short selection is not a document")
    }

    func testTheVoiceBlockReachesThePromptWithTheKindAndTheWindow() async {
        let spy = Spy()
        let drafts = controller(spy: spy)
        var seen: (ReplyKind, String, String?)?
        drafts.setDependencies {
            $0.voice = { kind, app, title, _, _ in
                seen = (kind, app.name, title)
                return "Messages you sent here:\n- Klar, mache ich."
            }
        }
        await drafts.run()
        XCTAssertTrue(spy.prompts.first?.contains("Messages you sent here:\n- Klar, mache ich.") == true)
        XCTAssertEqual(seen?.0, .chat)
        XCTAssertEqual(seen?.1, "Slack")
        XCTAssertEqual(seen?.2, "Thread")
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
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
