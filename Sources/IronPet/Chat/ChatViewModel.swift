import AppKit
import Combine
import Foundation
import IronPetCore
import IronPetKit

/// The Mac chat window's side of the chat: the state that belongs to this window and no other client (the draft being typed, the
/// attachments waiting to go, the message being replied to, the slash popup, the find bar, a file drag, the microphone), plus a copy of
/// the shared chat that it keeps current from `ChatAPI` and the event bus. It talks to the chat only through `ChatAPI` and
/// `VoiceAPI`, as the iOS app will.
@MainActor
final class ChatViewModel: ObservableObject {
    let api: ChatAPI
    let voiceAPI: VoiceAPI
    /// The microphone and its recording state machine. A voice note's text lands in `input`.
    let voice: VoiceController

    // MARK: This window's own state

    /// Where text over `DraftPolicy.limit` is saved. Tests point it at a temporary folder.
    var draftDirectory = MacFileIntake.directory
    /// The draft holds a voice note or dictation, so its message runs on the voice model when it is sent.
    private var draftHasVoice = false
    /// The text being typed, kept in `draft` so that typing re-renders only the composer.
    let draft = ChatDraft()
    var input: String {
        get { draft.text }
        set { draft.text = newValue }
    }
    @Published var attachments: [URL] = [] {
        didSet { if persists { ChatAPI.saveDraftAttachments(attachments.map(\.path)) } }
    }
    /// The message the next send answers. One at a time; choosing another replaces it.
    @Published var replyingTo: ChatReply?
    /// Text selected in another app when the chat opened. Cleared on send or when the user removes the chip.
    @Published var attachedSelection: FrontSelection?
    /// Bumps each time Reply is chosen, so the input takes focus even when the same message is chosen again.
    @Published private(set) var replyFocusTick = 0
    /// The Cmd-F find bar. `findFocusTick` counts presses so a second Cmd-F refocuses the field.
    @Published var findOpen = false
    @Published var findFocusTick = 0
    /// Test mode only (`/test/find`): a query the find bar takes as if typed, and how many times it steps to the next match.
    struct TestFind: Equatable {
        let id = UUID()
        var query: String?
        var steps: Int
    }
    @Published var testFind: TestFind?
    /// A file drag is over the chat. The window does not auto-hide meanwhile.
    var fileDragActive = false
    @Published var slash = SlashPopupState()
    @Published var sendAfterDictation = UserDefaults.standard.object(forKey: "sendAfterDictation") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sendAfterDictation, forKey: "sendAfterDictation") }
    }
    /// True while a spoken conversation (voice mode) listens or waits for the reply. `AppDelegate` keeps it current.
    @Published var spokenActive = false
    /// True while voice mode is on and the chat is open: the composer shows the voice bar and the pill by the pet stays hidden.
    @Published var spokenInChat = false
    /// The recorder behind voice mode, which the voice bar shows. `AppDelegate` sets it.
    var spokenRecorder: SpokenMessageRecorder?
    /// Starts or ends voice mode, the same as its shortcut. `AppDelegate` sets it.
    var toggleSpoken: () -> Void = {}
    /// The voice shortcut while voice mode runs: sends what was said so far, or ends voice mode when nothing was said. `AppDelegate` sets it.
    var pressSpoken: () -> Void = {}
    /// The transcription error that offers Retry, so only that card shows the button.
    @Published private(set) var voiceRetryItem: UUID?

    // MARK: The shared chat, as last read

    @Published private(set) var items: [ChatItem] = []
    /// Whether the saved thread has messages older than `items`. The window holds the newest page and what `loadEarlier` added.
    @Published private(set) var hasEarlier = false
    /// True while a page of older messages is being fetched, so a scroll that stays near the top asks once.
    private(set) var loadingEarlier = false
    /// How many pages of older messages were requested. Tests check that a scroll that stays near the top asks once.
    private(set) var earlierRequests = 0
    /// The thread `items` belong to, to tell a refresh of the same chat from a switch to another one.
    private var itemsThread: String?
    /// Every match of `storedQuery` in the saved thread `storedThread`, as the store counted them.
    private var storedMatches: [ChatFind.Match] = []
    private var storedQuery = ""
    private var storedThread: String?
    private var pendingMessage: ChatItem?
    /// Messages this window showed when they were sent, before the chat confirmed them, in the order sent. A reload of the thread that
    /// does not hold them yet keeps them at the end, so they do not flicker away. The chat confirms one by sending an item with its id.
    private var localItems: [ChatItem] = []
    /// The same for a message shown as a queue row, until the chat's queue holds it or its item arrives.
    private var localQueue: [ChatQueuedInfo] = []
    private var messageFlush: Task<Void, Never>?
    private var lastMessageApply: Date?
    @Published private(set) var status = ChatStatus(state: "idle", running: false, title: "New chat", threadID: nil, queued: 0,
                                                    pendingApprovals: 0, pendingForms: 0)
    @Published private(set) var approvals: [ChatApprovalInfo] = []
    @Published private(set) var forms: [ChatFormInfo] = []
    @Published private(set) var queue: [ChatQueuedInfo] = []
    /// The background work list in display order, and what the capsule above the input shows.
    @Published private(set) var background: [BackgroundItem] = []
    @Published private(set) var backgroundIndicator: BackgroundIndicator = .idle
    @Published private(set) var backgroundIdleSummary = "Nothing ran in the background."
    @Published private(set) var history: [ChatThreadInfo] = []
    /// The device that runs the open thread when it is not this Mac, and whether this Mac can chat in it (sync step 4c).
    @Published private(set) var sessionDevice: ChatSessionDevice?
    /// Reads `sessionDevice` again while such a thread is open, so the notice follows the device's reachability.
    private var deviceTicker: Task<Void, Never>?
    /// How often the ticker reads the device. A test shortens it.
    static var deviceRefresh: Duration = .seconds(10)
    @Published private(set) var options: ChatOptions

    private let persists: Bool
    private let events: APIEventBus
    private var subscription: APIEventBus.Subscription?
    private var cancellables: Set<AnyCancellable> = []
    /// Reads started by events and actions that have not finished, so a test can wait for them. Each removes itself when done.
    private var reads: [UUID: Task<Void, Never>] = [:]
    /// Messages with a read queued but not started. A streamed reply fires an event per chunk, and one read gets them all.
    private var queuedMessageReads: Set<UUID> = []

    /// The name this window shows for its agent. Nil in agent 1's window, which shows the pet's name from Settings.
    @Published var agentName: String?
    /// The sprite the window's avatars use. Nil in agent 1's window.
    @Published var avatar: AvatarSprite?
    /// The message at the top of the transcript when the chat left the screen, or nil when it followed the end. The chat comes
    /// back to it, so switching to another pet and back keeps the reader's place.
    var savedTopRow: UUID?
    /// Whether more than one pet is on, so a heading names the agent that asks. Set by the app from the registry.
    var severalPets: () -> Bool = { false }

    /// An approval's title, with the name of the agent that asks when there is more than one agent to tell apart.
    func approvalHeading(_ approval: ChatApprovalInfo) -> String {
        Self.heading(approval.title, agent: approval.agentName, showsAgent: severalPets() || api.agentID != AgentOwner.defaultID)
    }

    func formHeading(_ form: ChatFormInfo) -> String {
        Self.heading(form.form.message.isEmpty ? "The agent has a question" : form.form.message, agent: form.agentName,
                     showsAgent: severalPets() || api.agentID != AgentOwner.defaultID)
    }

    nonisolated static func heading(_ title: String, agent: String?, showsAgent: Bool) -> String {
        guard showsAgent, let agent, !agent.isEmpty else { return title }
        return "\(agent): \(title)"
    }

    init(api: ChatAPI, voiceAPI: VoiceAPI, events: APIEventBus, voice: VoiceController? = nil, persists: Bool = true) {
        self.api = api
        self.voiceAPI = voiceAPI
        self.voice = voice ?? VoiceController()
        self.persists = persists
        self.events = events
        options = api.snapshot().options
        draft.onChange = { [weak self] oldValue in self?.draftChanged(from: oldValue) }
        if persists { restoreDraft() }
        self.voice.onTranscript = { [weak self] in self?.receiveTranscript($0) }
        self.voice.onFailure = { [weak self] message, canRetry in self?.voiceFailed(message, canRetry: canRetry) }
        // Phase changes are rare (start, stop, result), so forwarding them re-renders the composer only then.
        self.voice.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        voiceAPI.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        // Ghost stops talking as soon as the user starts a voice note.
        self.voice.$phase.sink { [weak self] phase in if phase == .recording || phase == .opening { self?.voiceAPI.stop() } }.store(in: &cancellables)
        apply(api.snapshot())
        subscription = events.subscribe { [weak self] event in self?.heard(event) }
    }

    /// How many reads are still running. Tests use it to check that finished ones are dropped.
    var pendingReadCount: Int { reads.count }

    /// Waits for the reads that events and actions started. Tests call it before looking at the copy.
    func settle() async {
        while !reads.isEmpty {
            for task in Array(reads.values) { await task.value }
        }
    }

    // MARK: Keeping the copy current

    private func read(_ work: @escaping @MainActor (ChatViewModel) async -> Void) {
        let id = UUID()
        reads[id] = Task { [weak self] in
            guard let self else { return }
            await work(self)
            reads[id] = nil
        }
    }

    private func heard(_ event: APIEvent) {
        // The bus carries every agent's chat. A window follows its own agent's.
        if event.kind == .chatItem || event.kind == .chatState, AgentOwner.id(event.agentId) != api.agentID { return }
        switch (event.kind, event.id) {
        case (.chatItem, let id?):
            guard let uuid = UUID(uuidString: id) else { return }
            guard queuedMessageReads.insert(uuid).inserted else { return }
            read {
                $0.queuedMessageReads.remove(uuid)
                await $0.refresh(message: uuid)
            }
        case (.chatItem, nil):
            read { await $0.refreshMessages() }
        case (.chatState, "approvals"?): read { $0.approvals = await $0.api.approvals(); await $0.refreshStatus() }
        case (.chatState, "forms"?): read { $0.forms = await $0.api.forms(); await $0.refreshStatus() }
        case (.chatState, "background"?): read { await $0.refreshBackground() }
        case (.chatState, "queue"?): read { $0.queue = $0.withLocalQueue(await $0.api.queue()); await $0.refreshStatus() }
        case (.chatState, "options"?): read { await $0.refreshOptions(); await $0.refreshCommands() }
        case (.chatState, "commands"?): read { await $0.refreshCommands() }
        case (.chatState, "threads"?): read { $0.history = await $0.api.threads() }
        case (.chatState, "status"?): read { await $0.refreshStatus() }
        case (.chatState, "draft"?): read { await $0.takeRestoredDraft() }
        case (.chatState, _): read { await $0.refreshStatus() }
        default: break
        }
    }

    /// Replaces the copy with what the chat holds now.
    func apply(_ snapshot: ChatSnapshot) {
        pendingMessage = nil
        items = withLocalItems(snapshot.messages, sameThread: snapshot.status.threadID == itemsThread)
        hasEarlier = snapshot.hasEarlier
        itemsThread = snapshot.status.threadID
        status = snapshot.status
        approvals = snapshot.approvals
        forms = snapshot.forms
        queue = withLocalQueue(snapshot.queue)
        background = snapshot.background
        backgroundIndicator = snapshot.backgroundIndicator
        backgroundIdleSummary = api.backgroundIdleSummary()
        history = snapshot.threads
        options = snapshot.options
        refreshDevice()
    }

    /// Reads the open thread's device again. Starting or stopping the chat with another Mac follows from it (`ChatAPI.sessionDevice`).
    func refreshDevice() {
        let device = api.sessionDevice()
        if device != sessionDevice { sessionDevice = device }
        guard device != nil else {
            deviceTicker?.cancel()
            deviceTicker = nil
            return
        }
        guard deviceTicker == nil else { return }
        deviceTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.deviceRefresh)
                guard let self, !Task.isCancelled else { return }
                self.refreshDevice()
            }
        }
    }

    func refreshAll() async { apply(api.snapshot()) }

    /// Reads the newest messages again, as many as the window holds so an older page the reader loaded stays. Another thread starts at
    /// one page.
    func refreshMessages() async {
        pendingMessage = nil
        let thread = await api.status().threadID
        let size = thread == itemsThread ? max(items.count, api.heldCount, ChatAPI.pageSize) : max(api.heldCount, ChatAPI.pageSize)
        guard let page = try? await api.page(before: nil, limit: size) else { return }
        items = withLocalItems(page.items, sameThread: thread == itemsThread)
        hasEarlier = page.hasMore
        itemsThread = thread
    }

    /// Fetches the page of messages before the first one the window holds and puts it in front. It does nothing while a fetch runs or
    /// when the saved thread has nothing older, so a scroll that stays near the top asks once. Returns whether messages were added.
    @discardableResult
    func loadEarlier() async -> Bool {
        guard hasEarlier, !loadingEarlier, let first = items.first else { return false }
        loadingEarlier = true
        defer { loadingEarlier = false }
        let thread = status.threadID
        earlierRequests += 1
        guard let page = try? await api.page(before: first.id, limit: ChatAPI.pageSize) else { return false }
        // The chat moved on while the page was read: another thread, or the first message is gone.
        guard status.threadID == thread, items.first?.id == first.id else { return false }
        items = page.items + items
        hasEarlier = page.hasMore
        return !page.items.isEmpty
    }

    /// Loads older messages until the window holds `item`, with a few before it for context. True when it holds it.
    func load(through item: UUID) async -> Bool {
        if items.contains(where: { $0.id == item }) { return true }
        guard !loadingEarlier, let first = items.first else { return false }
        loadingEarlier = true
        defer { loadingEarlier = false }
        let thread = status.threadID
        guard let page = await api.messages(through: item, before: first.id), status.threadID == thread, items.first?.id == first.id else { return false }
        items = page.items + items
        hasEarlier = page.hasMore
        return true
    }

    // MARK: Find over the whole thread

    /// Counts `query` in the saved thread, which holds messages the window does not. Call `matches(for:)` afterwards.
    func searchStore(_ query: String) async {
        let thread = status.threadID
        guard hasEarlier, !query.isEmpty else {
            storedMatches = []
            storedQuery = query
            storedThread = thread
            return
        }
        let found = await api.findMatches(query: query)
        guard status.threadID == thread else { return }
        storedMatches = found
        storedQuery = query
        storedThread = thread
    }

    /// Every match in the thread, oldest first: the saved ones for the messages the window does not hold, then those in the window.
    func matches(for query: String) -> [ChatFind.Match] {
        let loaded = ChatFind.matches(query: query, in: items)
        guard hasEarlier, storedQuery == query, storedThread == status.threadID else { return loaded }
        let held = Set(items.map(\.id))
        return Array(storedMatches.prefix { !held.contains($0.item) }) + loaded
    }

    private func refresh(message id: UUID) async {
        guard let item = try? await api.message(id) else { return }
        // A streamed reply changes its message on every token, and each change lays the transcript out again. The first
        // change shows at once; the ones that follow within a frame wait and show only the newest text.
        if let index = items.lastIndex(where: { $0.id == id }), case .assistant = items[index].kind, case .assistant = item.kind,
           lastMessageApply.map({ Date().timeIntervalSince($0) < Self.messageFrame }) == true {
            pendingMessage = item
            guard messageFlush == nil else { return }
            messageFlush = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.messageFrame * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.flushPendingMessage()
            }
            return
        }
        applyMessage(item)
    }

    /// The time between two streamed updates the transcript shows. Each one costs a fixed amount of SwiftUI and AppKit layout, so
    /// 30 Hz halves what a stream costs, and 33 ms is too short to read as lag.
    private static let messageFrame: TimeInterval = 1.0 / 30

    private func applyMessage(_ item: ChatItem) {
        if pendingMessage?.id == item.id { pendingMessage = nil }
        flushPendingMessage()
        lastMessageApply = Date()
        if let index = items.lastIndex(where: { $0.id == item.id }) { items[index] = item } else { items.append(item) }
        confirmLocal(item.id)
    }

    /// The chat has the message with this id, so its local copy is no longer needed: a queue row gives way to the message itself.
    private func confirmLocal(_ id: UUID) {
        localItems.removeAll { $0.id == id }
        if localQueue.contains(where: { $0.id == id }) {
            localQueue.removeAll { $0.id == id }
            queue.removeAll { $0.id == id }
        }
    }

    /// `loaded` with the local copies it does not hold at the end. A copy it holds is confirmed. Another thread drops every copy.
    private func withLocalItems(_ loaded: [ChatItem], sameThread: Bool) -> [ChatItem] {
        guard sameThread else {
            localItems = []
            localQueue = []
            return loaded
        }
        let held = Set(loaded.map(\.id))
        localItems.removeAll { held.contains($0.id) }
        localQueue.removeAll { held.contains($0.id) }
        return loaded + localItems
    }

    /// The chat's queue with the local rows it does not hold yet. A row it holds is confirmed.
    private func withLocalQueue(_ queued: [ChatQueuedInfo]) -> [ChatQueuedInfo] {
        let held = Set(queued.map(\.id))
        localQueue.removeAll { held.contains($0.id) }
        return queued + localQueue
    }

    private func flushPendingMessage() {
        messageFlush?.cancel()
        messageFlush = nil
        guard let item = pendingMessage else { return }
        pendingMessage = nil
        lastMessageApply = Date()
        if let index = items.lastIndex(where: { $0.id == item.id }) { items[index] = item } else { items.append(item) }
        confirmLocal(item.id)
    }

    func refreshStatus() async {
        let before = status.threadID
        status = await api.status()
        if status.threadID != before { refreshDevice() }
        // Another thread opened and its messages came one by one, so the window does not know whether older ones exist.
        if status.threadID != itemsThread { await refreshMessages() }
    }

    func refreshBackground() async {
        let work = await api.backgroundWork()
        background = work.items
        backgroundIndicator = work.indicator
        backgroundIdleSummary = api.backgroundIdleSummary()
    }

    /// The list opened: failures count as seen.
    func openBackground() { read { await $0.api.openBackground(); await $0.refreshBackground() } }
    func closeBackground() { read { await $0.api.closeBackground(); await $0.refreshBackground() } }
    func clearFinishedBackground() { read { await $0.api.clearFinishedBackground(); await $0.refreshBackground() } }
    func stopBackground(_ id: String) { read { await $0.api.stopBackground(id); await $0.refreshBackground() } }

    /// Fetches the commands for the popup, only while the input is a slash. The popup's filter, highlight and selection are this
    /// window's own.
    func refreshCommands() async {
        guard input.hasPrefix("/") else { return }
        let list = ((try? await api.commands()) ?? []).map { SlashCommand(name: $0.name, detail: $0.detail, hint: $0.hint) }
        if list != commands {
            commands = list
            slash.selection = 0
        }
    }

    func refreshOptions() async {
        let next = await api.options()
        options = next
    }

    // MARK: What ChatView reads

    var isRunning: Bool { status.running }
    /// True while a run is going, nothing waits for the user, and the reply is not streaming text right now.
    var showsTyping: Bool {
        Self.showsTyping(running: isRunning, lastItem: items.last, hasApprovals: !approvals.isEmpty, hasForms: !forms.isEmpty)
    }

    /// The dots mean "working, no text coming in". They hide while the newest item is reply text, and come back when a tool or
    /// command item follows it, until the next text chunk arrives.
    static func showsTyping(running: Bool, lastItem: ChatItem?, hasApprovals: Bool, hasForms: Bool) -> Bool {
        guard running, !hasApprovals, !hasForms else { return false }
        if case .assistant(let text)? = lastItem?.kind, !text.isEmpty { return false }
        return true
    }
    var agent: ChatNamedInfo { options.agent }
    var agents: [ChatNamedInfo] { options.agents }
    var models: [ChatModel] { options.models.map { ChatModel(id: $0.id, name: $0.name) } }
    var model: String? {
        get { options.model }
        set { options.model = newValue; Task { await api.setModel(newValue) } }
    }
    var modelName: String {
        guard let model else { return "Default" }
        return options.models.first { $0.id == model }?.name ?? model
    }
    /// The model spoken messages run on. Nil is "Same as chat".
    var voiceModel: String? {
        get { options.voiceModel }
        set { options.voiceModel = newValue; Task { await api.setVoiceModel(newValue) } }
    }
    var voiceModelName: String {
        guard let voiceModel else { return "Same as chat" }
        return options.models.first { $0.id == voiceModel }?.name ?? voiceModel
    }
    /// An agent changes model between turns only when it advertised a model list in its session. Without one, the voice model cannot apply.
    var canPickVoiceModel: Bool { !options.models.isEmpty }
    static let voiceModelUnavailableReason = "This agent does not let ironpet change its model."
    var modes: [ChatNamedInfo] { options.modes }
    var mode: String? {
        get { options.mode }
        set { guard let newValue else { return }; options.mode = newValue; Task { await api.setMode(newValue) } }
    }
    var modeName: String { options.modes.first { $0.id == options.mode }?.name ?? options.mode ?? "" }
    var workspace: URL? { options.folder.map(URL.init(fileURLWithPath:)) }
    var workspaceLabel: String { options.folderLabel }
    var needsWorkspace: Bool { options.needsFolder }
    var recents: [URL] { options.recentFolders.map(URL.init(fileURLWithPath:)) }
    var runtimeOffer: String? { options.runtimeOffer }
    var installingRuntime: Bool { options.installingRuntime }
    var signInOptions: [ChatNamedInfo] { options.signInMethods }
    /// The agent's slash commands as last fetched. They are fetched when the input starts with a slash, not before.
    @Published private(set) var commands: [SlashCommand] = []
    /// The chat message being read aloud, so its speaker button shows Stop.
    var speakingID: UUID? { voiceAPI.speakingItem }
    var isSpeaking: Bool { voiceAPI.status.speaking }
    var voiceBusy: Bool { voice.isBusy }

    // MARK: Slash commands

    /// Commands the popup shows for the current input; empty when it should be closed.
    var slashMatches: [SlashCommand] { slash.dismissed ? [] : SlashCommand.matches(for: input, in: commands) }

    /// Puts the selected command into the input. Returns false when the popup is closed.
    @discardableResult
    func completeSlash() -> Bool {
        let list = slashMatches
        guard !list.isEmpty else { return false }
        completeSlash(list[min(slash.selection, list.count - 1)])
        return true
    }

    func completeSlash(_ command: SlashCommand) {
        // Not a dictation: the user still has to add arguments, so it must not schedule an auto-send.
        prefill("/\(command.name) ")
    }

    func moveSlashSelection(_ delta: Int) { slash.move(delta, count: slashMatches.count) }

    /// Esc closes the popup. Returns false when it was not open.
    @discardableResult
    func dismissSlash() -> Bool {
        guard !slashMatches.isEmpty else { return false }
        slash.dismissed = true
        return true
    }

    /// Assigning `slash` publishes even when nothing changes, which would re-render the whole chat on every keystroke.
    func inputChanged(from old: String, to new: String) {
        if slash != SlashPopupState() { slash.reset() }
    }

    // MARK: The draft

    /// Runs after every change of `input`, typed or set in code.
    private func draftChanged(from oldValue: String) {
        if input.isEmpty { draftHasVoice = false }
        // The popup needs the commands only once the user types a slash.
        if input.hasPrefix("/"), !oldValue.hasPrefix("/") { read { await $0.refreshCommands() } }
        if DraftPolicy.exceedsLimit(input) {
            let result = DraftPolicy.apply(input, into: draftDirectory)
            if let file = result.attachment { attachments.append(file) }
            // Comes back here with the shortened text, which is what gets saved. Saving the huge text would split it off
            // again on every launch.
            input = result.input
            return
        }
        if persists { ChatAPI.saveDraftText(input) }
    }

    /// Puts text in the input for the user to review. It is never sent automatically.
    func prefill(_ text: String) { input = text }

    /// Text delivered by the Wispr Flow bridge. It is inserted but not sent. Skipped if Wispr managed to type it into the field itself.
    func receiveDictation(_ text: String) {
        guard !input.trimmingCharacters(in: .whitespaces).hasSuffix(text) else { return }
        defer { draftHasVoice = true }
        input = input.isEmpty ? text : input + " " + text
    }

    /// A voice note's text goes into the input to edit, or is sent straight away when "Send voice notes automatically" is on.
    /// This is the only path that sends automatically. Pasted, typed and Wispr Flow text never does.
    func receiveTranscript(_ text: String) {
        let existing = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = existing.isEmpty ? text : existing + " " + text
        draftHasVoice = true
        if sendAfterDictation { send() }
    }

    /// Fixes one misheard word in the draft, when the draft has it, and optionally teaches the word list the right spelling.
    func correctWord(heard: String, spelled: String, addToWordList: Bool) {
        if let range = input.range(of: heard, options: [.caseInsensitive]) { input.replaceSubrange(range, with: spelled) }
        if addToWordList { VoiceVocabulary.shared.learn(heard: heard, spelled: spelled) }
    }

    /// A message the user said aloud with the voice shortcut: sent as its own message, so the draft stays as it was, and marked
    /// as spoken so the reply starts with a summary that is read aloud. With no folder chosen the text goes into the draft instead.
    func sendSpoken(_ text: String) { read { await $0.sendSpokenNow(text) } }

    func sendSpokenNow(_ text: String) async {
        let result = try? await api.send(SendChatRequest(text: text, origin: nil, spoken: true))
        // Another device's session takes only text, and nothing while read-only: the draft stays.
        if result?.outcome == .needsFolder || result == nil || (result?.outcome == .ignored && sessionDevice != nil) {
            restore(ChatRestoredDraft(text: text, files: [], reply: nil, selection: nil))
            await refreshOptions()
        }
    }

    /// A request the desktop agent handed over: its words as a spoken message, with the window it looked at as the selection chip and
    /// a picture of it when one was asked for. The chat of another Mac takes only the words, because it takes no files and no
    /// selection. With no folder chosen the words go into the draft, as for any spoken message. Returns how the chat took it.
    /// The message a handed-over request becomes: the words as said, a spoken message, and the context only for a chat on this Mac.
    nonisolated static func handoverRequest(_ text: String, selection: FrontSelection?, upload: ChatUpload?, handover: ChatHandover?, otherMac: Bool) -> SendChatRequest {
        // The handover is text, so a chat on another Mac gets it too. The selection and the picture stay here.
        SendChatRequest(text: text, origin: nil, uploads: otherMac ? [] : (upload.map { [$0] } ?? []), selection: otherMac ? nil : selection, spoken: true,
                        handover: handover)
    }

    func sendHandoverNow(_ text: String, selection: FrontSelection?, upload: ChatUpload?, handover: ChatHandover? = nil) async -> ChatSendOutcome {
        let otherMac = sessionDevice != nil
        let request = Self.handoverRequest(text, selection: selection, upload: upload, handover: handover, otherMac: otherMac)
        let result = try? await api.send(request)
        if result?.outcome == .needsFolder || result == nil || (result?.outcome == .ignored && otherMac) {
            restore(ChatRestoredDraft(text: text, files: [], reply: nil, selection: nil))
            await refreshOptions()
        }
        return result?.outcome ?? .ignored
    }

    func attach(_ screenshot: URL) { attachments.append(screenshot) }

    /// Appends files to the current attachments, skipping ones already there.
    func attach(_ files: [URL]) { attachments += files.filter { !attachments.contains($0) } }

    /// Starts a reply to a user or assistant message. Tool steps, screenshots and errors cannot be replied to.
    func reply(to item: ChatItem, selection: String? = nil) {
        let sender: String
        let text: String
        let fromUser: Bool
        switch item.kind {
        case .user(let t): sender = "You"; text = t; fromUser = true
        case .assistant(let t): sender = agentName ?? SettingsAPI.live.config.pet.name; text = t; fromUser = false
        default: return
        }
        let trimmed = selection?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = trimmed?.isEmpty == false ? trimmed : nil
        replyingTo = ChatReply(itemID: item.id, sender: sender, text: selected ?? text, date: item.date,
                               selection: selected == nil ? nil : true, fromUser: fromUser)
        replyFocusTick += 1
    }

    private func restoreDraft() {
        let saved = ChatAPI.draft()
        attachments = saved.attachments
            .map(URL.init(fileURLWithPath:))
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        // A draft saved by an older version may be huge; the input's didSet turns it into an attachment.
        input = saved.text
    }

    // MARK: Sending and stopping

    /// True when sending would do something: the draft has non-whitespace text or an attachment. Matches the guard in `sendNow`.
    var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// A send that cleared the draft and is waiting for the chat to take it.
    private struct PendingSend {
        let id: UUID
        let fileIDs: [UUID]
        let text: String
        let files: [URL]
        let reply: ChatReply?
        let selection: FrontSelection?
        let viaVoice: Bool
        /// Whether the window showed a copy. A thread of another Mac gets none, so none is added when the chat answers.
        let copied: Bool
    }

    /// Sends the draft. The input clears and the message shows in the chat before this returns. The chat takes it afterwards. If the chat has
    /// no folder yet the draft comes back so nothing is lost.
    func send() {
        guard let pending = beginSend() else { return }
        read { await $0.finishSend(pending) }
    }

    func sendNow() async {
        guard let pending = beginSend() else { return }
        await finishSend(pending)
    }

    /// Takes the draft and shows it as a sent message, or as a queue row while a turn runs. The chat answers later which of the two it was.
    private func beginSend() -> PendingSend? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        let (files, reply, selection) = (attachments, replyingTo, attachedSelection)
        let pending = PendingSend(id: UUID(), fileIDs: files.map { _ in UUID() }, text: text, files: files, reply: reply, selection: selection,
                                  viaVoice: draftHasVoice, copied: sessionDevice == nil)
        input = ""
        attachments = []
        replyingTo = nil
        attachedSelection = nil
        // The thread of another Mac takes only text, and that Mac shows it when it answers.
        if pending.copied { status.running ? showAsQueued(pending) : showAsSent(pending) }
        return pending
    }

    private func finishSend(_ pending: PendingSend) async {
        let result = try? await api.send(SendChatRequest(text: pending.text, origin: nil, files: pending.files, reply: pending.reply,
                                                         selection: pending.selection, voiceInput: pending.viaVoice ? true : nil,
                                                         itemID: pending.id, fileItemIDs: pending.fileIDs))
        switch result?.outcome {
        case .queued where pending.copied: showAsQueued(pending)
        case .sent where pending.copied: showAsSent(pending)
        case .queued, .sent: break
        case .toJob:
            showAsSent(pending)
            dropLocal(pending, keepingMessage: true)
        default: dropLocal(pending)
        }
        // Another device's session takes only text, and nothing while read-only: the draft stays.
        if result?.outcome == .needsFolder || result == nil || (result?.outcome == .ignored && sessionDevice != nil) {
            draftHasVoice = pending.viaVoice
            restore(ChatRestoredDraft(text: pending.text, files: pending.files, reply: pending.reply, selection: pending.selection),
                    queuedRowsComeBack: false)
            await refreshOptions()
        }
    }

    /// The copy of a sent message the chat will send again with the same ids: a screenshot for each file, then the message.
    private func showAsSent(_ pending: PendingSend) {
        localQueue.removeAll { $0.id == pending.id }
        queue.removeAll { $0.id == pending.id }
        guard !items.contains(where: { $0.id == pending.id }) else { return }
        var copies = zip(pending.files, pending.fileIDs).map { ChatItem(id: $1, kind: .screenshot($0.path)) }
        // An empty text reads as the chat shows it.
        copies.append(ChatItem(id: pending.id, kind: .user(pending.text.isEmpty ? "Help me with what's on my screen." : pending.text),
                               reply: pending.reply, selection: pending.selection))
        items += copies
        localItems += copies
    }

    private func showAsQueued(_ pending: PendingSend) {
        let ids = Set(pending.fileIDs + [pending.id])
        items.removeAll { ids.contains($0.id) }
        localItems.removeAll { ids.contains($0.id) }
        guard !queue.contains(where: { $0.id == pending.id }) else { return }
        let row = ChatQueuedInfo(id: pending.id, text: pending.text, files: pending.files, reply: pending.reply, fromMac: true)
        queue.append(row)
        localQueue.append(row)
    }

    /// Takes a message back out of the chat: the chat did not take it, or it went to a job, which shows no screenshots of its own.
    private func dropLocal(_ pending: PendingSend, keepingMessage: Bool = false) {
        let ids = Set(pending.fileIDs + (keepingMessage ? [] : [pending.id]))
        items.removeAll { ids.contains($0.id) }
        localItems.removeAll { ids.contains($0.id) }
        localQueue.removeAll { $0.id == pending.id }
        queue.removeAll { $0.id == pending.id }
    }

    /// Sends text as its own message and leaves the draft as it was, for the app's own prompts (ask Ghost, a task, an automation).
    /// Returns false when the chat could not take it, such as when no folder is chosen.
    @discardableResult
    func sendSeparately(_ text: String) async -> Bool {
        let result = try? await api.send(SendChatRequest(text: text, origin: nil))
        return result?.outcome == .sent || result?.outcome == .queued || result?.outcome == .toJob
    }

    func stop() { read { await $0.stopNow() } }

    func stopNow() async {
        let result = await api.stop()
        if let restored = result.restored { restore(restored) }
    }

    private func takeRestoredDraft() async {
        if let restored = await api.takeRestoredDraft() { restore(restored) }
    }

    /// Puts messages the chat gave back in the draft, after any text already there.
    private func restore(_ draft: ChatRestoredDraft, queuedRowsComeBack: Bool = true) {
        // Queued messages that come back to the draft are no longer rows. A refused send already removed its own row.
        if queuedRowsComeBack {
            let rows = Set(localQueue.map(\.id))
            localQueue = []
            queue.removeAll { rows.contains($0.id) }
        }
        let existing = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = existing.isEmpty ? draft.text : (draft.text.isEmpty ? existing : existing + "\n\n" + draft.text)
        attachments += draft.files.filter { !attachments.contains($0) }
        if replyingTo == nil { replyingTo = draft.reply }
        if attachedSelection == nil { attachedSelection = draft.selection }
    }

    // MARK: Approvals, questions and the queue

    func decide(_ approval: ChatApprovalInfo, option: PermissionOption) {
        read { _ in _ = try? await self.api.decide(DecideApprovalRequest(id: approval.id, allow: option.allows, option: option.id)) }
    }

    func decide(_ approval: ChatApprovalInfo, allow: Bool) {
        read { _ in _ = try? await self.api.decide(DecideApprovalRequest(id: approval.id, allow: allow)) }
    }

    func setAnswer(form id: UUID, field: String, _ value: ElicitationValue?) {
        // The card edits as the user types, so the copy updates now and the chat follows.
        if let index = forms.firstIndex(where: { $0.id == id }) { forms[index].answers[field] = value }
        read { _ in try? await self.api.answerForm(AnswerFormRequest(id: id, field: field, value: value)) }
    }

    func submitForm(_ id: UUID) { read { _ in try? await self.api.submitForm(id) } }
    func skipForm(_ id: UUID) { read { _ in try? await self.api.skipForm(id) } }
    func removeQueued(_ id: UUID) {
        localQueue.removeAll { $0.id == id }
        read { _ in await self.api.removeQueued(id) }
    }

    // MARK: Threads, agent and folder

    func open(_ thread: ChatThreadInfo) { read { _ in try? await self.api.openThread(thread.id); self.refreshDevice() } }
    func newChat() { read { _ in await self.api.newChat(); self.refreshDevice() } }
    /// Deletes a chat of this Mac on every device. Previous chats offers it only for this Mac's own (decision 8 of sync step 4).
    func delete(_ thread: ChatThreadInfo) { read { _ in try? await self.api.deleteThread(thread.id); self.refreshDevice() } }
    /// An image of another device's session, from that device. Throws a line naming the device when it cannot be fetched.
    func syncedImage(_ reference: String) async throws -> Data { try await api.syncedImage(reference) }
    /// "Ran on <device name>" for a tool step that ran on another device than the one that runs the thread.
    func toolRanOn(_ item: ChatItem) -> String? { api.toolRanOn(item) }
    func setAgent(_ agent: ChatNamedInfo) { read { _ in try? await self.api.setAgent(agent.id) } }
    func use(_ url: URL) { read { _ in try? await self.api.useFolder(url.path) } }
    func useNoProject() { read { _ in await self.api.useNoProject() } }
    func installRuntime() { read { _ in await self.api.installRuntime() } }
    func declineRuntime() { read { _ in await self.api.declineRuntime() } }
    func signIn(_ method: ChatNamedInfo) { read { _ in try? await self.api.signIn(method.id) } }
    func signInInTerminal(_ method: ChatNamedInfo) { read { _ in try? await self.api.signIn(method.id, inTerminal: true) } }
    func retryAfterFix() { read { _ in await self.api.retryAfterFix() } }

    // MARK: Voice

    // MARK: Widgets

    /// Why a click on a widget did nothing, by message, until `widgetProblemSeconds` pass. The card shows it under itself.
    @Published private(set) var widgetProblems: [UUID: String] = [:]
    static let widgetProblemSeconds: Double = 5
    private var widgetProblemTokens: [UUID: Int] = [:]

    /// Runs the handler of the widget on message `id`. The card shows the new view as soon as the click returns, without a new turn
    /// and without a message in the chat. A prompt the handler sends is the person's message, which the chat shows like a typed one.
    /// A link the handler opens goes to the browser, for `http` and `https` only.
    func widgetClick(item id: UUID, handler: String, value: String?) async {
        // The revision is read now, not when the card was drawn: the click before this one may have raised it.
        guard let widget = items.last(where: { $0.id == id })?.widget else { return }
        let result: ChatWidgetClickResult
        do {
            result = try await api.widgetClick(thread: nil, item: id, handler: handler, value: value, revision: widget.revision, origin: nil)
        } catch {
            showWidgetProblem((error as? APIError)?.message ?? error.localizedDescription, for: id)
            return
        }
        if let index = items.lastIndex(where: { $0.id == id }), items[index].widget != result.widget {
            items[index].widget = result.widget
        }
        for effect in result.effects where effect.kind == "open" {
            if let url = Self.openableLink(effect.value) { NSWorkspace.shared.open(url) }
        }
        if let problem = result.problem { showWidgetProblem(problem, for: id) }
    }

    /// The link of an `open` effect, when it is a web address. Nothing else leaves the chat: a widget cannot start an app or open a file.
    static func openableLink(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private func showWidgetProblem(_ text: String, for id: UUID) {
        widgetProblems[id] = text
        widgetProblemTokens[id, default: 0] += 1
        let token = widgetProblemTokens[id]
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.widgetProblemSeconds * 1_000_000_000))
            // A newer problem on the same message owns the line now, even when its text is the same.
            guard self?.widgetProblemTokens[id] == token else { return }
            self?.widgetProblems[id] = nil
        }
    }

    /// Reads a reply aloud, or stops it when it is the one being read.
    func toggleSpeech(_ item: ChatItem) {
        guard case .assistant(let text) = item.kind else { return }
        if speakingID == item.id { voiceAPI.stop() } else { try? voiceAPI.speak(SpeakRequest(text: text, item: item.id)) }
    }

    func stopSpeech() { voiceAPI.stop() }

    /// Whether the dictation microphone is off. Dictation and voice mode both need the microphone.
    var dictationDisabled: Bool { spokenActive }

    /// Voice mode failed while the chat is open (the microphone was refused, a call is on). The message is a card in the chat, with no Retry.
    func spokenFailed(_ message: String) {
        voiceFailed(message, canRetry: false)
    }

    private func voiceFailed(_ message: String, canRetry: Bool) {
        read { model in
            let id = await model.api.addNotice(message)
            model.voiceRetryItem = canRetry ? id : nil
        }
    }

    func retryVoice() {
        guard let id = voiceRetryItem else { return }
        voiceRetryItem = nil
        read { model in
            await model.api.removeMessage(id)
            model.voice.retry()
        }
    }
}
