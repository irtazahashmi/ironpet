import AppKit
import IronPetCore

/// The reply hotkey: reads the conversation in the frontmost window once, asks the active agent for a reply, and holds the result
/// for the panel. It never sends anything. Insert puts the draft into the message field the way dictation puts text, and the user
/// presses send. The read is not stored, so it is not in screen memory.
@MainActor
final class ReplyDraftController: ObservableObject {
    enum State: Equatable {
        case idle
        case reading
        case drafting
        case ready(String)
        /// A short line the panel shows instead of a draft: why nothing was read, or what went wrong.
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
        /// Puts the draft into the app that was in front when the hotkey was pressed.
        var deliver: (String) async -> DictationOutcome = { _ in .copied(.noAccess) }
        /// Returns keyboard focus to `app` before delivering, when the user edited the draft inside the panel.
        var refocus: (CaptureApp) async -> Void = { _ in }
        /// Opens the active agent's chat with the context attached.
        var openChat: (FrontSelection) -> Void = { _ in }
        /// Where to show the panel: the focused field's frame when there is one.
        var anchor: (DictationFocus) -> CGRect? = { focus in
            if case .field(let field) = focus { return field.frame }
            return nil
        }
    }

    /// What the agent needs for a draft, read once per press. Switching tone writes the draft again from these, without reading the window.
    private struct DraftInputs {
        let app: CaptureApp
        let url: String?
        let conversation: String
        let appName: String
        let windowTitle: String?
        let context: String
        let typed: String?
    }

    @Published private(set) var state: State = .idle
    /// Live editable text of the current `.ready` draft. Bound directly to SwiftUI's `TextEditor` (`$controller.draftText`) so
    /// typing never passes through a stale value-captured `Binding(get:set:)` that resets the insertion point to the end.
    @Published var draftText: String = "" {
        didSet {
            guard draftText != oldValue, case .ready(let existing) = state, existing != draftText else { return }
            state = .ready(draftText)
        }
    }
    /// Bumped on every state transition (not on inline text edits), so the panel only re-measures when a phase or draft arrives.
    @Published private(set) var layoutTick = 0
    /// The tone the next draft is written in. Every press starts at the default.
    @Published private(set) var kind: ReplyKind = .standard
    /// The frame of the message field in screen coordinates, when known. The panel sits next to it.
    private(set) var anchorFrame: CGRect?
    /// Called when the panel should appear or close.
    var onVisibility: ((Bool) -> Void)?
    /// Called right before `Insert` delivers text, so a panel that became key during inline editing can return focus to `app`.
    var onPrepareInsert: ((CaptureApp) async -> Void)?

    private let privacy: () -> CapturePrivacy
    private var deps: Dependencies
    private var task: Task<Void, Never>?
    private var conversation = ""
    private var app: CaptureApp?
    private var windowTitle: String?
    private var draftInputs: DraftInputs?

    init(privacy: @escaping () -> CapturePrivacy, dependencies: Dependencies) {
        self.privacy = privacy
        self.deps = dependencies
    }

    func setDependencies(_ change: (inout Dependencies) -> Void) { change(&deps) }

    /// `--render-previews` only: puts the controller in a fixed state without reading a window or calling an agent.
    func loadPreview(_ state: State, kind: ReplyKind = .standard) {
        self.kind = kind
        syncDraftText(for: state)
        self.state = state
    }

    var isShowing: Bool { state != .idle }

    // MARK: Hotkey

    /// The hotkey went down. A second press while a draft is on its way starts again.
    func press() {
        task?.cancel()
        task = Task { [weak self] in await self?.run() }
    }

    /// One press, start to finish. Exposed so a test can await it.
    func run() async {
        kind = .standard
        draftInputs = nil
        guard deps.isTrusted() else { return show(.message(ReplyDraftSkip.noAccess.message)) }
        guard let app = deps.frontmost() else { return show(.message(ReplyDraftSkip.noWindow.message)) }
        let focus = deps.focus.current()
        // A secure field is never read, and neither is anything in the window around it.
        if case .secure = focus { return show(.message(ReplyDraftSkip.secureField.message)) }
        if case .noAccess = focus { return show(.message(ReplyDraftSkip.noAccess.message)) }
        if let skip = ReplyDraft.checkBeforeReading(app: app, focusIsSecure: false, privacy: privacy()) {
            return show(.message(skip.message))
        }
        self.app = app
        anchorFrame = deps.anchor(focus)
        show(.reading)
        let read = deps.read
        let found = await Task.detached { read(app) }.value
        guard !Task.isCancelled else { return }
        guard var window = found else { return show(.message(ReplyDraftSkip.noWindow.message)) }
        // The address is in the page's web area, not on the window. Without it a browser window fails closed, as the capture does.
        window.url = window.url ?? CaptureText.pageURL(in: window.root)
        if let skip = ReplyDraft.checkAfterReading(window, privacy: privacy()) { return show(.message(skip.message)) }
        guard let text = ReplyDraft.conversation(in: window) else { return show(.message(ReplyDraftSkip.noConversation.message)) }
        conversation = text
        windowTitle = window.title
        draftInputs = DraftInputs(app: app, url: window.url, conversation: text, appName: app.name, windowTitle: window.title, context: deps.context(text),
                                  typed: Self.typedText(in: window))
        await draft()
    }

    /// Asks the agent for a reply in the current tone, from the conversation the press read.
    private func draft() async {
        guard let inputs = draftInputs else { return }
        show(.drafting)
        let prompt = ReplyDraft.prompt(conversation: inputs.conversation, appName: inputs.appName, windowTitle: inputs.windowTitle,
                                       context: inputs.context, typed: inputs.typed, petName: deps.petName(), tone: deps.tone(kind),
                                       voice: deps.voice(kind, inputs.app, inputs.windowTitle, inputs.url, inputs.conversation))
        let answer = await deps.draft(prompt)
        guard !Task.isCancelled else { return }
        switch answer {
        case .failure(let failure):
            show(.message("No draft: \(failure.message)"))
        case .success(let reply):
            let cleaned = ReplyDraft.cleaned(reply)
            show(cleaned.isEmpty ? .message("The agent returned an empty draft.") : .ready(cleaned))
        }
    }

    /// The user picks a tone. A draft that is being written or is shown is written again in that tone.
    func choose(_ tone: ReplyKind) {
        guard tone != kind else { return }
        kind = tone
        guard draftInputs != nil else { return }
        switch state {
        case .drafting, .ready:
            task?.cancel()
            task = Task { [weak self] in await self?.draft() }
        default:
            return
        }
    }

    // MARK: Panel actions

    /// Updates the draft in place as the user edits it inside the panel, without triggering a panel resize.
    func updateDraft(_ text: String) {
        guard case .ready = state else { return }
        draftText = text
    }

    /// Puts the draft into the message field. Nothing is sent. The panel closes unless the text could only be left on the clipboard.
    func insert() {
        guard case .ready(let draft) = state else { return }
        let target = app
        Task { [weak self] in
            guard let self else { return }
            if let target {
                if let prepare = onPrepareInsert { await prepare(target) }
                await deps.refocus(target)
            }
            let outcome = await deps.deliver(draft)
            switch outcome {
            case .inserted, .pasted: close()
            case .copied: show(.message("Copied. Paste it with Cmd+V; ironpet could not type it here."))
            }
        }
    }

    /// Opens the active agent's chat with the draft and the conversation attached, so the user can ask for changes.
    func edit() {
        guard case .ready(let draft) = state, let app else { return }
        let text = ReplyDraft.editContext(conversation: conversation, draft: draft)
        if let selection = FrontSelection.make(text: text, appName: app.name, windowTitle: windowTitle) { deps.openChat(selection) }
        close()
    }

    /// Closes the panel. The message field is not touched.
    func discard() { close() }

    func close() {
        task?.cancel()
        task = nil
        conversation = ""
        draftInputs = nil
        app = nil
        windowTitle = nil
        anchorFrame = nil
        show(.idle)
    }

    private func show(_ new: State) {
        syncDraftText(for: new)
        state = new
        layoutTick += 1
        onVisibility?(new != .idle)
    }

    private func syncDraftText(for new: State) {
        let next: String
        if case .ready(let draft) = new { next = draft } else { next = "" }
        if draftText != next { draftText = next }
    }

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
        return AXCaptureSource().readFocusedWindow(of: app, budget: budget)
    }

    /// What is already typed in the window's input fields, so a half-written reply is built on and not replaced.
    static func typedText(in window: WindowRead) -> String? {
        let typed = CaptureText.read(in: window.root).inputs.joined(separator: "\n")
        return typed.isEmpty ? nil : typed
    }
}
