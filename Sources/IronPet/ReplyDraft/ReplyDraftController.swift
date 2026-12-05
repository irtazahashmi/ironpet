import AppKit
import IronPetCore

/// The reply hotkey: reads the conversation in the frontmost window once, asks the active agent for text, and writes it into the
/// focused field. An empty field gets a reply, text without a selection is an instruction the reply replaces, and a selection is
/// rewritten in place. The field is not touched until the result is ready, and nothing is sent. While the agent works, the
/// controller reports `.working` and `ReplyDraftOverlay` shows an animation on the field. The read is not stored, so it is not in
/// screen memory.
@MainActor
final class ReplyDraftController: ObservableObject {
    enum State: Equatable {
        case idle
        /// Reading the window and waiting for the agent. The field is as the user left it.
        case working
        /// A short line shown near the field: why nothing was written, or what went wrong.
        case message(String)
    }

    /// What the controller needs from the Mac. Tests replace each one.
    @MainActor
    struct Dependencies {
        var isTrusted: () -> Bool = { AXIsProcessTrusted() }
        var frontmost: () -> CaptureApp? = { ReplyDraftController.frontmostApp() }
        var focus: DictationFocusReader = AXFocusReader()
        /// Reads the focused window of `app`. Runs off the main thread.
        var read: @Sendable (CaptureApp) -> WindowRead? = { ReplyDraftController.readWindow($0) }
        /// What ironpet knows about the user and the people named in the conversation.
        var context: (String) -> String = { _ in "" }
        var petName: () -> String = { ConfigStore.shared.config.pet.name }
        /// The text of a kind's tone prompt, from Settings → Prompts, through `IronPetAPI`.
        var tone: (ReplyKind) -> String = { _ in "" }
        /// The user's own sent messages and style profile for this app and kind (`ReplyVoice.block`). Arguments: kind, app, window title, address, conversation.
        var voice: (ReplyKind, CaptureApp, String?, String?, String) -> String = { _, _, _, _, _ in "" }
        /// The active agent's answer to the prompt.
        var draft: (String) async -> Result<String, ReflectionError> = { _ in .failure(ReflectionError("no agent is set up to draft replies")) }
        /// Writes the result into the focused field of the app that was in front when the hotkey was pressed.
        var deliver: (String, DictationDelivery.Target) async -> DictationOutcome = { _, _ in .copied(.noAccess) }
        /// The frame of the focused field in screen coordinates, for the overlay.
        var anchor: (DictationFocus) -> CGRect? = { focus in
            if case .field(let field) = focus { return field.frame }
            return nil
        }
    }

    @Published private(set) var state: State = .idle
    /// The frame of the message field in screen coordinates, when known. The overlay sits on it.
    private(set) var anchorFrame: CGRect?

    private let privacy: () -> CapturePrivacy
    private var deps: Dependencies
    private var task: Task<Void, Never>?

    init(privacy: @escaping () -> CapturePrivacy, dependencies: Dependencies) {
        self.privacy = privacy
        self.deps = dependencies
    }

    func setDependencies(_ change: (inout Dependencies) -> Void) { change(&deps) }

    /// `--render-previews` only: puts the controller in a fixed state without reading a window or calling an agent.
    func loadPreview(_ state: State, anchor: CGRect? = nil) {
        anchorFrame = anchor
        self.state = state
    }

    var isWorking: Bool { state == .working }

    // MARK: Hotkey

    /// The hotkey went down. While work is on its way a second press cancels it.
    func press() {
        if isWorking { return cancel() }
        task?.cancel()
        task = Task { [weak self] in await self?.run() }
    }

    /// Esc or the hotkey while the animation shows: the work stops and the field stays as it was.
    func cancel() {
        guard isWorking else { return }
        close()
    }

    /// One press, start to finish. Exposed so a test can await it.
    func run() async {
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
        guard let conversation = ReplyDraft.conversation(in: window) else { return show(.message(ReplyDraftSkip.noConversation.message)) }
        // A long selection in an app that is not named as chat or email reads as a document being edited.
        let selected = startSelection?.isEmpty == false ? startSelection : nil
        let kind = ReplyKind.detect(bundleId: app.bundleId, title: window.title, url: window.url, selection: selected)
        let prompt = ReplyDraft.prompt(conversation: conversation, appName: app.name, windowTitle: window.title,
                                       context: deps.context(conversation), mode: mode, petName: deps.petName(), tone: deps.tone(kind),
                                       voice: deps.voice(kind, app, window.title, window.url, conversation), kind: kind)
        let answer = await deps.draft(prompt)
        guard !Task.isCancelled else { return }
        switch answer {
        case .failure(let failure):
            show(.message("No draft: \(failure.message)"))
        case .success(let reply):
            if ReplyDraft.isNoReplyAnswer(reply) { return show(.message(ReplyDraftSkip.noReplyNeeded.message)) }
            let cleaned = ReplyDraft.cleaned(reply)
            guard !cleaned.isEmpty else { return show(.message("The agent returned an empty draft.")) }
            await write(cleaned, mode: mode, app: app, text: startText, selection: startSelection)
        }
    }

    /// Writes the result when the user is still in the same field with the same text. Anything else leaves the field alone.
    private func write(_ text: String, mode: ReplyDraft.Mode, app: CaptureApp, text before: String?, selection: String?) async {
        guard deps.frontmost()?.pid == app.pid else { return show(.message("The window changed while ironpet was writing, so nothing was written.")) }
        guard case .field(let now) = deps.focus.current() else { return show(.message("The field is no longer in focus, so nothing was written.")) }
        guard now.text == before, now.selectedText == selection else {
            return show(.message("The field changed while ironpet was writing, so nothing was written."))
        }
        guard !Task.isCancelled else { return }
        switch await deps.deliver(text, mode.replacesSelection ? .selection : .wholeField) {
        case .inserted, .pasted: close()
        case .copied: show(.message("Copied. Paste it with Cmd+V; ironpet could not type it here."))
        }
    }

    /// Stops any work and hides the overlay. The message field is not touched.
    func close() {
        task?.cancel()
        task = nil
        anchorFrame = nil
        show(.idle)
    }

    private func show(_ new: State) { state = new }

    // MARK: Mac

    nonisolated static func frontmostApp() -> CaptureApp? {
        guard let running = NSWorkspace.shared.frontmostApplication, let bundleId = running.bundleIdentifier,
              bundleId != AXCaptureSource.ownBundleId else { return nil }
        return CaptureApp(bundleId: bundleId, name: running.localizedName ?? bundleId, pid: running.processIdentifier)
    }

    /// A larger budget than the background capture, because the user waits for one read and asked for it.
    nonisolated static func readWindow(_ app: CaptureApp) -> WindowRead? {
        var budget = CaptureReadBudget()
        budget.maxNodes = 20_000
        budget.maxTime = 1.0
        return AXCaptureSource().readFocusedWindowExpanding(of: app, budget: budget)
    }
}
