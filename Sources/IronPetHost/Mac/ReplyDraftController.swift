import AppKit
import IronPetCore
import IronPetKit
import IronPetMacServer

/// The reply hotkey: reads the frontmost window once, asks the active agent for what the user would type in the focused field, and
/// writes it there. A reply in a chat or mail box is one case, a search query or a form value another. An empty field gets that text, text without a selection is an instruction the reply replaces, and a selection is
/// rewritten in place. The field is not touched until the result is ready, and nothing is sent. While the agent works, the
/// controller reports `.working` and `ReplyDraftOverlay` shows an animation on the field. The read is not stored, so it is not in
/// screen memory.
@MainActor
package final class ReplyDraftController: ObservableObject {
    package enum State: Equatable {
        case idle
        /// Reading the window and waiting for the agent. The field is as the user left it.
        case working
        /// A short line shown near the field: why nothing was written, or what went wrong.
        case message(String)
    }

    /// What the controller needs from the Mac. Tests replace each one.
    @MainActor
    package struct Dependencies {
        package init() {}

        package var isTrusted: () -> Bool = { AXIsProcessTrusted() }
        package var frontmost: () -> CaptureApp? = { ReplyDraftController.frontmostApp() }
        package var focus: DictationFocusReader = AXFocusReader()
        /// Reads the focused window of `app`. Runs off the main thread.
        package var read: @Sendable (CaptureApp) -> WindowRead? = { ReplyDraftController.readWindow($0) }
        /// Lines of a screenshot of window `windowID` of `app`, read on this Mac. Nil when no screenshot could be taken, for instance
        /// without Screen Recording access. Runs off the main thread, and only after the privacy checks passed.
        package var ocr: @Sendable (CaptureApp, UInt32) -> [String]? = { ScreenOCR.recognizeWindow(id: $1, ownedBy: $0.pid) }
        /// What ironpet knows about the user and the people named in the conversation.
        package var context: (String) -> String = { _ in "" }
        package var petName: () -> String = { ConfigStore.shared.config.pet.name }
        /// The user's name, aliases and email addresses from their memory page, through `IronPetAPI`.
        package var identity: () -> UserIdentity = { UserIdentity() }
        /// The names the user goes by: the memory page's name, the Mac account's full name, the display names from `replyDraft.myNames`
        /// and the memory page's aliases.
        package var userNames: (UserIdentity) -> [String] = {
            ReplyDraft.userNames(fullName: NSFullUserName(), configured: ConfigStore.shared.config.replyDraft.myNames, identity: $0)
        }
        /// The text of a kind's tone prompt, from Settings → Prompts, through `IronPetAPI`.
        package var tone: (ReplyKind) -> String = { _ in "" }
        /// The user's writing rules and own sent messages for this app or website (`ReplyVoice.block`). Arguments: kind, app, window title, address, conversation.
        package var voice: (ReplyKind, CaptureApp, String?, String?, String) -> String = { _, _, _, _, _ in "" }
        /// The active agent's answer to the prompt.
        package var draft: (String) async -> Result<String, ReflectionError> = { _ in .failure(ReflectionError("no agent is set up to fill fields")) }
        /// Writes the result into the focused field of the app that was in front when the hotkey was pressed.
        package var deliver: (String, DictationDelivery.Target) async -> DictationOutcome = { _, _ in .copied(.noAccess) }
        /// Keeps a draft that landed in the field, so capture can pair it with what the user sends and learning can see the edits.
        /// AppDelegate records only with screen capture on.
        package var recordDraft: (WrittenReplyDraft) -> Void = { _ in }
        /// Keeps the run for Settings → Writing style → Recent drafts. AppDelegate keeps it only with screen capture on.
        package var recordRun: (ReplyRun) -> Void = { _ in }
        /// The frame of the focused field in screen coordinates, for the overlay.
        package var anchor: (DictationFocus) -> CGRect? = { focus in
            if case .field(let field) = focus { return field.frame }
            return nil
        }
    }

    @Published package private(set) var state: State = .idle
    /// The frame of the message field in screen coordinates, when known. The overlay sits on it.
    package private(set) var anchorFrame: CGRect?
    /// Where the conversation of the latest draft came from. Each draft also logs it.
    package private(set) var lastSource: ReplyDraft.ConversationSource?

    private let privacy: () -> CapturePrivacy
    private var deps: Dependencies
    private var task: Task<Void, Never>?

    package init(privacy: @escaping () -> CapturePrivacy, dependencies: Dependencies) {
        self.privacy = privacy
        self.deps = dependencies
    }

    package func setDependencies(_ change: (inout Dependencies) -> Void) { change(&deps) }

    /// `--render-previews` only: puts the controller in a fixed state without reading a window or calling an agent.
    package func loadPreview(_ state: State, anchor: CGRect? = nil) {
        anchorFrame = anchor
        self.state = state
    }

    package var isWorking: Bool { state == .working }

    // MARK: Hotkey

    /// The hotkey went down. While work is on its way a second press cancels it.
    package func press() {
        if isWorking { return cancel() }
        task?.cancel()
        task = Task { [weak self] in await self?.run() }
    }

    /// Esc or the hotkey while the animation shows: the work stops and the field stays as it was.
    package func cancel() {
        guard isWorking else { return }
        close()
    }

    /// One press, start to finish. Exposed so a test can await it.
    package func run() async {
        // A press that a second press cancelled before this task started must not show the animation.
        guard !Task.isCancelled else { return }
        anchorFrame = nil
        guard deps.isTrusted() else { return show(.message(ReplyDraftSkip.noAccess.message)) }
        guard let app = deps.frontmost() else { return show(.message(ReplyDraftSkip.noWindow.message)) }
        let focus = deps.focus.current()
        // A secure field is never read, and neither is anything in the window around it.
        let field: DictationField
        switch focus {
        case .secure: return show(.message(ReplyDraftSkip.secureField.message))
        case .noAccess: return show(.message(ReplyDraftSkip.noAccess.message))
        case .none: return show(.message(ReplyDraftSkip.noField.message))
        case .field(let found): field = found
        }
        if let skip = ReplyDraft.checkBeforeReading(app: app, focusIsSecure: false, privacy: privacy()) {
            return show(.message(skip.message))
        }
        let startText = field.text
        let startSelection = field.selectedText
        let mode = ReplyDraft.mode(fieldText: startText, selection: startSelection)
        anchorFrame = deps.anchor(focus)
        show(.working)
        let read = deps.read
        let found = await Task.detached { read(app) }.value
        guard !Task.isCancelled else { return }
        guard var window = found else { return show(.message(ReplyDraftSkip.noWindow.message)) }
        // The address is in the page's web area, not on the window. Without it a browser window fails closed, as the capture does.
        window.url = window.url ?? CaptureText.pageURL(in: window.root)
        if let skip = ReplyDraft.checkAfterReading(window, privacy: privacy()) { return show(.message(skip.message)) }
        var conversation = ReplyDraft.conversation(in: window)
        var source = ReplyDraft.ConversationSource.accessibility
        if ReplyDraft.isThin(conversation) {
            // Accessibility gave only chrome. The window passed every privacy check above, so a screenshot is allowed. Without a window
            // id or Screen Recording access the screenshot fails and Accessibility's text, if any, stays.
            let lines: [String]?
            if let windowID = window.windowID {
                let ocr = deps.ocr
                lines = await Task.detached { ocr(app, windowID) }.value
                guard !Task.isCancelled else { return }
            } else {
                lines = nil
            }
            if let lines {
                // The screenshot worked. Window chrome with no messages in it is not a conversation to answer.
                guard let text = ReplyDraft.conversation(fromOCR: lines, excluding: [startText, startSelection].compactMap { $0 }) else {
                    return show(.message(ReplyDraftSkip.noConversation.message))
                }
                if text.count > (conversation?.count ?? 0) {
                    conversation = text
                    source = .ocr
                }
            } else if conversation == nil {
                return show(.message(ReplyDraftSkip.cannotRead.message))
            }
        }
        guard let conversation else { return show(.message(ReplyDraftSkip.noConversation.message)) }
        lastSource = source
        NSLog("ironpet: reply draft read the conversation from \(source.rawValue) (\(conversation.count) characters)")
        // A long selection in an app that is not named as chat or email reads as a document being edited.
        let selected = startSelection?.isEmpty == false ? startSelection : nil
        let kind = ReplyKind.detect(bundleId: app.bundleId, title: window.title, url: window.url, selection: selected)
        var description = field.fieldDescription
        description?.nearby = ReplyDraft.nearbyText(in: window.root)
        let identity = deps.identity()
        let prompt = ReplyDraft.prompt(conversation: conversation, appName: app.name, windowTitle: window.title,
                                       context: deps.context(conversation), mode: mode, petName: deps.petName(), tone: deps.tone(kind),
                                       voice: deps.voice(kind, app, window.title, window.url, conversation), kind: kind, field: description,
                                       userNames: deps.userNames(identity), userAddresses: identity.identifiers)
        let answer = await deps.draft(prompt)
        guard !Task.isCancelled else { return }
        var run = ReplyRun(app: app, title: window.title, url: window.url, prompt: prompt, answer: nil, outcome: .error)
        defer { deps.recordRun(run) }
        switch answer {
        case .failure(let failure):
            run.detail = failure.message
            show(.message("No draft: \(failure.message)"))
        case .success(let reply):
            run.answer = reply
            let cleaned = ReplyDraft.cleaned(reply, short: description?.isShort == true)
            // The agent's own "nothing to fill in" never lands in the field.
            if mode == .reply, ReplyDraft.isNoReply(reply) {
                run.outcome = .noReply
                return show(.message(ReplyDraftSkip.noReplyNeeded.message))
            }
            guard !cleaned.isEmpty else {
                run.detail = "The agent returned an empty draft."
                return show(.message("The agent returned an empty draft."))
            }
            if let problem = await write(cleaned, mode: mode, app: app, text: startText, selection: startSelection, window: window) {
                run.detail = problem
            } else {
                run.outcome = .written
                run.draft = cleaned
            }
        }
    }

    /// Writes the result when the user is still in the same field with the same text. Anything else leaves the field alone.
    /// Returns why nothing was written, or nil when the draft is in the field or on the clipboard.
    private func write(_ text: String, mode: ReplyDraft.Mode, app: CaptureApp, text before: String?, selection: String?, window: WindowRead) async -> String? {
        func skip(_ message: String) -> String? {
            show(.message(message))
            return message
        }
        guard deps.frontmost()?.pid == app.pid else { return skip("The window changed while ironpet was writing, so nothing was written.") }
        guard case .field(let now) = deps.focus.current() else { return skip("The field is no longer in focus, so nothing was written.") }
        guard now.text == before, now.selectedText == selection else {
            return skip("The field changed while ironpet was writing, so nothing was written.")
        }
        guard !Task.isCancelled else { return "Cancelled." }
        switch await deps.deliver(text, mode.replacesSelection ? .selection : .wholeField) {
        case .inserted, .pasted:
            // A rewrite changes part of the field, so the field's sent text is not this draft.
            if !mode.replacesSelection { deps.recordDraft(WrittenReplyDraft(app: app, title: window.title, url: window.url, text: text)) }
            close()
        case .copied: show(.message("Copied. Paste it with Cmd+V; ironpet could not type it here."))
        }
        return nil
    }

    /// Stops any work and hides the overlay. The message field is not touched.
    package func close() {
        task?.cancel()
        task = nil
        anchorFrame = nil
        show(.idle)
    }

    private func show(_ new: State) { state = new }

    // MARK: Mac

    /// The desktop app that presses the shortcut is never the window to read, as the Swift app never reads itself.
    package nonisolated static let desktopAppPrefix = DesktopOverlayWindows.desktopAppPrefix

    package nonisolated static func frontmostApp() -> CaptureApp? {
        guard let running = NSWorkspace.shared.frontmostApplication, let bundleId = running.bundleIdentifier,
              bundleId != AXCaptureSource.ownBundleId, !bundleId.hasPrefix(Self.desktopAppPrefix) else { return nil }
        return CaptureApp(bundleId: bundleId, name: running.localizedName ?? bundleId, pid: running.processIdentifier)
    }

    /// A larger budget than the background capture, because the user waits for one read and asked for it.
    package nonisolated static func readWindow(_ app: CaptureApp) -> WindowRead? {
        var budget = CaptureReadBudget()
        budget.maxNodes = 20_000
        budget.maxTime = 1.0
        return AXCaptureSource().readFocusedWindowExpanding(of: app, budget: budget)
    }
}
