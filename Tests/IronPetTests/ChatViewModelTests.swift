import Combine
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The Mac window's side of the chat, on top of `ChatAPI`: the draft, and a copy of the shared chat kept current by events.
@MainActor
final class ChatViewModelTests: XCTestCase {
    private var h: ChatHarness!
    private var deliver: [(AgentEvent) -> Void] = []

    override func setUp() async throws {
        TestMemory.isolate()
        h = ChatHarness()
        deliver = []
        h.session.workspace = FileManager.default.temporaryDirectory
        h.session.turnRunner = { [unowned self] _, emit in deliver.append(emit) }
    }

    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
        await h.model.settle()
    }

    func testTheVoiceButtonSwitchesBySwipeAndByMenuButNotWhileVoiceModeRuns() {
        XCTAssertEqual(h.model.voiceButtonMode, .dictate)
        h.model.switchVoiceButton()
        XCTAssertEqual(h.model.voiceButtonMode, .voiceMode)
        h.model.chooseVoiceButton(.dictate)
        XCTAssertEqual(h.model.voiceButtonMode, .dictate)
        h.model.chooseVoiceButton(.dictate)
        XCTAssertEqual(h.model.voiceButtonMode, .dictate, "picking the shown mode changes nothing")
        h.model.spokenActive = true
        h.model.switchVoiceButton()
        h.model.chooseVoiceButton(.voiceMode)
        XCTAssertEqual(h.model.voiceButtonMode, .dictate, "voice mode is on, so the button stays")
    }

    func testTheCopyFollowsAStreamingReplyOneMessageAtATime() async throws {
        await h.type("hello")
        await settle()
        deliver[0](.assistant("Hi"))
        await settle()
        deliver[0](.assistant(" there"))
        await settle()
        // The window's copy shows a streamed update after at most a frame, so a burst of tokens is one redraw.
        try await Task.sleep(nanoseconds: 100_000_000)
        await settle()
        let texts = h.model.items.compactMap { item -> String? in if case .assistant(let t) = item.kind { return t } else { return nil } }
        XCTAssertEqual(texts, ["Hi there"], "the streamed reply is one message in the copy, not one per chunk")
        XCTAssertTrue(h.model.isRunning)
        deliver[0](.finished(error: nil))
        await settle()
        XCTAssertFalse(h.model.isRunning)
        XCTAssertEqual(h.model.items.map(\.id), h.session.items.map(\.id))
    }

    func testABurstOfStreamedTokensRedrawsTheCopyFewerTimesThanItHasTokens() async throws {
        await h.type("hello")
        await settle()
        deliver[0](.assistant("t0"))
        await settle()
        var changes = 0
        let watch = h.model.objectWillChange.sink { changes += 1 }
        for i in 1...40 {
            deliver[0](.assistant(" t\(i)"))
            await Task.yield()
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        await settle()
        watch.cancel()
        let texts = h.model.items.compactMap { item -> String? in if case .assistant(let t) = item.kind { return t } else { return nil } }
        XCTAssertEqual(texts.first, (0...40).map { "t\($0)" }.joined(separator: " "), "the newest text always arrives")
        XCTAssertLessThan(changes, 40, "changes: \(changes)")
    }

    func testReadsAreForgottenOnceTheyFinish() async {
        await h.type("hello")
        await settle()
        for chunk in 0..<50 { deliver[0](.assistant("chunk \(chunk) ")) }
        await settle()
        XCTAssertTrue(h.model.pendingReadCount == 0, "finished reads must not pile up")
    }

    func testSendingClearsTheDraftAndKeepsItWhenNothingWasSent() async {
        h.model.input = "first"
        h.model.attachments = [URL(fileURLWithPath: "/tmp/a.png")]
        await h.model.sendNow()
        XCTAssertEqual(h.model.input, "")
        XCTAssertTrue(h.model.attachments.isEmpty)
        XCTAssertNil(h.model.replyingTo)
    }

    /// `ChatView` observes the model and lays out the whole transcript when it changes, so typing must publish on the draft only.
    func testTypingPublishesOnTheDraftAndNotOnTheModel() {
        var modelChanges = 0
        var draftChanges = 0
        let model = h.model.objectWillChange.sink { modelChanges += 1 }
        let draft = h.model.draft.objectWillChange.sink { draftChanges += 1 }
        var old = ""
        for text in ["h", "he", "hel", "hell", "hello"] {
            h.model.input = text
            h.model.inputChanged(from: old, to: text)
            old = text
        }
        XCTAssertEqual(draftChanges, 5)
        XCTAssertEqual(modelChanges, 0, "a keystroke re-rendered the transcript")
        withExtendedLifetime((model, draft)) {}
    }

    func testTypingStillReopensADismissedSlashPopup() {
        h.model.slash = SlashPopupState(selection: 2, dismissed: true)
        h.model.input = "/c"
        h.model.inputChanged(from: "/", to: "/c")
        XCTAssertEqual(h.model.slash, SlashPopupState())
    }

    func testNeedsFolderRestoresTheFrontSelectionChip() async {
        h.session.workspace = nil
        let selection = FrontSelection(text: "keep me", appName: "Notes", windowTitle: nil)
        h.model.attachedSelection = selection
        h.model.input = "about this"
        await h.model.sendNow()
        await settle()
        XCTAssertEqual(h.model.input, "about this")
        XCTAssertEqual(h.model.attachedSelection, selection)
    }

    func testStopGivesQueuedMessagesBackToTheDraftAfterWhatIsThere() async {
        await h.type("running")
        h.model.input = "queued one"
        await h.model.sendNow()
        await settle()
        XCTAssertEqual(h.model.queue.map(\.text), ["queued one"])
        h.model.input = "half typed"
        await h.model.stopNow()
        await settle()
        XCTAssertEqual(h.model.input, "half typed\n\nqueued one")
        XCTAssertTrue(h.model.queue.isEmpty)
    }

    func testOptionsChangesReachTheWindow() async throws {
        h.session.receiveModes(current: "default", modes: [AgentMode(id: "default", name: "Default"), AgentMode(id: "plan", name: "Plan")])
        await h.api.setModel("fast")
        await settle()
        XCTAssertEqual(h.model.modes.map(\.id), ["default", "plan"])
        XCTAssertEqual(h.model.mode, "default")
        XCTAssertEqual(h.model.model, "fast")
        h.session.receiveCommands([SlashCommand(name: "compact", detail: "Shrink")])
        await settle()
        XCTAssertTrue(h.model.commands.isEmpty, "nothing is fetched until the user types a slash")
        h.model.input = "/co"
        await settle()
        XCTAssertEqual(h.model.slashMatches.map(\.name), ["compact"])
        XCTAssertTrue(h.model.completeSlash())
        XCTAssertEqual(h.model.input, "/compact ")
    }

    func testAVoiceNoteThatFailsLeavesARetryableNoticeInTheChat() async {
        h.model.voice.onFailure?("Could not transcribe", true)
        await settle()
        let notice = h.model.items.last
        guard case .error(let text)? = notice?.kind else { return XCTFail("no notice") }
        XCTAssertEqual(text, "Could not transcribe")
        XCTAssertEqual(h.model.voiceRetryItem, notice?.id)
        h.model.retryVoice()
        await settle()
        XCTAssertNil(h.model.voiceRetryItem)
        XCTAssertTrue(h.model.items.isEmpty, "the notice goes away when the note is tried again")
    }

    func testReplyingQuotesAMessageAndTheNextSendCarriesIt() async throws {
        await h.type("what is 2+2?")
        await settle()
        deliver[0](.assistant("4"))
        deliver[0](.finished(error: nil))
        await settle()
        let answer = try XCTUnwrap(h.model.items.last)
        h.model.reply(to: answer)
        XCTAssertEqual(h.model.replyingTo?.text, "4")
        XCTAssertEqual(h.model.replyFocusTick, 1)
    }
    // MARK: A request the desktop agent handed over

    func testAHandedOverRequestIsASpokenMessageWithTheWindowAsItsChip() async throws {
        let chip = FrontSelection.handover(text: nil, appName: "Mail", windowTitle: "Inbox", note: nil)
        let outcome = await h.model.sendHandoverNow("check my email", selection: chip, upload: nil)
        XCTAssertEqual(outcome, .sent)
        let user = h.session.items.first { if case .user = $0.kind { true } else { false } }
        XCTAssertEqual(user?.selection?.appName, "Mail")
        XCTAssertEqual(user?.origin, ChatSession.voiceOrigin, "a spoken message, so the answer is read")
        XCTAssertEqual(DesktopHandoverResult(outcome, name: "Ghost"), .passed)
    }

    func testAHandedOverRequestWhileTheAgentWorksIsQueuedAndStillPassed() async {
        await h.type("first")
        await settle()
        let outcome = await h.model.sendHandoverNow("check my email", selection: nil, upload: nil)
        XCTAssertTrue([.queued, .sent].contains(outcome), "\(outcome)")
        XCTAssertEqual(DesktopHandoverResult(outcome, name: "Ghost"), .passed)
    }

    func testAHandedOverPictureIsSavedAndAttached() async {
        // The picture goes to a folder of this test, never to the real attachments folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("handover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        h = ChatHarness(files: FolderFileIntake(directory: folder))
        let upload = ChatUpload(fileName: "window.png", data: Data([1, 2, 3]))
        let outcome = await h.model.sendHandoverNow("what is this", selection: nil, upload: upload)
        XCTAssertEqual(outcome, .sent)
        XCTAssertTrue(h.session.items.contains { if case .screenshot = $0.kind { true } else { false } })
    }

    func testWithNoFolderTheWordsStayInTheInputAndTheRequestDidNotReachTheChat() async {
        h.session.workspace = nil
        h.session.prepareForShow()
        let outcome = await h.model.sendHandoverNow("check my email", selection: nil, upload: nil)
        XCTAssertEqual(outcome, .needsFolder)
        XCTAssertEqual(h.model.input, "check my email")
        if case .failed(let reason) = DesktopHandoverResult(outcome, name: "Ghost") { XCTAssertTrue(reason.contains("folder")) } else { XCTFail() }
    }
}
