import Foundation
import IronPetKit

/// One quick-chat thread with the pet, driven over ACP by whichever coding agent the user picked.
@MainActor
package final class ChatSession {
    /// The node id of the other device that runs the tool with this name, nil for a tool of this Mac. The app sets it from `DeviceTools`.
    package static var deviceRanNode: ((String) -> String?)?
    /// The running device's name for the same tool name, for the tool row's `ranName`.
    package static var deviceRanName: ((String) -> String?)?

    /// Fires before any observed property changes, as `@Published` did. The Mac `ObservableObject` conformance forwards it to SwiftUI.
    package let changes = ChangeSignal()

    package enum State { case idle, running, done, failed }

    package struct Item: Identifiable, Codable, Equatable {
        package init(
            id: UUID = UUID(),
            kind: Kind,
            date: Date? = Date(),
            origin: String? = nil,
            reply: Reply? = nil,
            selection: FrontSelection? = nil,
            meta: [ItemMeta]? = nil,
            metaSent: Bool? = nil,
            sender: ChatSender? = nil,
            run: ToolRun? = nil,
            handover: ChatHandover? = nil,
            widget: ChatWidget? = nil
        ) {
            self.widget = widget
            self.handover = handover
            self.sender = sender
            self.run = run
            self.id = id
            self.kind = kind
            self.date = date
            self.origin = origin
            self.reply = reply
            self.selection = selection
            self.meta = meta
            self.metaSent = metaSent
            self.order = ItemOrder.next()
        }

        package enum Kind: Codable, Equatable {
            case user(String)
            case screenshot(String)
            case assistant(String)
            case tool(String, ok: Bool?)
            case error(String)
            /// A form the agent asked and the user answered or skipped.
            case form(ElicitationRecord)
            /// A system notice from IronPet. The first line is the visible label, the rest is shown when it is expanded.
            /// Empty text means the item only carries `meta` and draws nothing.
            case notice(String)
        }
        package var id = UUID()
        package var kind: Kind
        package var date: Date? = Date()
        /// The `client` of the `ChatOrigin` a user message came from when it was not typed here. Nil for the Mac.
        package var origin: String?
        /// The paired device that sent a user message, with its kind and name. Nil for a message typed here and for other clients.
        package var sender: ChatSender?
        /// For a tool step: the tool, the device and agent that asked for it and the device that ran it. Nil for other items and for
        /// tool steps saved before it existed.
        package var run: ToolRun?
        /// The earlier message this one answers, when the user used Reply.
        package var reply: Reply?
        /// Text selected in another app that went with this user message. Older saved threads lack it.
        package var selection: FrontSelection?
        /// Set when the desktop helper heard this user message and handed it over. The text is still the user's words.
        package var handover: ChatHandover?
        /// The widget an `assistant` message carries, drawn under its text. The text is the version a client without widget support shows.
        /// A saved value this build cannot read is no widget.
        @LenientChatWidget package var widget: ChatWidget? = nil
        /// The bubble says "From the desktop helper".
        package var isFromHelper: Bool { handover != nil }
        /// The name of the model that answered the turn this message started, set only when it was not the chat model, which is the
        /// case for a spoken message on the voice model.
        package var answeredBy: String?
        /// Context for the agent that the chat never draws. Set only by IronPet code.
        package var meta: [ItemMeta]?
        /// True once `meta` has gone to the agent in a turn.
        package var metaSent: Bool?
        /// The order the Mac created the message in, finer than `date`. Nil for messages saved before it existed, which keep their
        /// place in the thread and fall back to `date`.
        package var order: Int64?
    }

    /// Hands out `Item.order` values that only grow, also across restarts: each is the larger of the clock in microseconds and the
    /// last value plus one, so nothing needs saving.
    package enum ItemOrder {
        private static let last = NSLock()
        nonisolated(unsafe) private static var value: Int64 = 0
        package static func next() -> Int64 {
            last.lock()
            defer { last.unlock() }
            value = max(value + 1, Int64(Date().timeIntervalSince1970 * 1_000_000))
            return value
        }
    }

    /// A reference to an earlier message, kept with the message that answers it. It stores the full text, so the agent
    /// still gets the original after the transcript scrolls or the thread is reopened.
    package struct Reply: Codable, Equatable {
        package init(itemID: UUID, sender: String, text: String, date: Date? = nil, selection: Bool? = nil, fromUser: Bool? = nil) {
            self.itemID = itemID
            self.sender = sender
            self.text = text
            self.date = date
            self.selection = selection
            self.fromUser = fromUser
        }

        /// The id of the original item. The quote scrolls to it while it is in the transcript.
        package var itemID: UUID
        /// "You" or the pet's name.
        package var sender: String
        /// The original message, or only the selected part of it when `selection` is true.
        package var text: String
        package var date: Date?
        /// True when the user selected part of the message and asked about that.
        package var selection: Bool? = nil
        /// True when the user wrote the original. Older saved threads lack it and fall back to the sender name.
        package var fromUser: Bool? = nil
    }

    package struct QueuedMessage: Identifiable {
        /// The id the sending client made for this message, lower case. A repeat of it is dropped (see `submit`).
        package var clientID: String?
        package init(
            text: String,
            attachments: [URL],
            origin: ChatOrigin? = nil,
            reply: Reply? = nil,
            selection: FrontSelection? = nil,
            automation: String? = nil,
            notice: Bool = false,
            spoken: Bool = false,
            readAloudBySender: Bool = false,
            voiceInput: Bool = false,
            clientID: String? = nil,
            handover: ChatHandover? = nil,
            id: UUID = UUID(),
            fileItemIDs: [UUID]? = nil
        ) {
            self.id = id
            self.fileItemIDs = fileItemIDs
            self.clientID = clientID?.lowercased()
            self.handover = handover
            self.voiceInput = voiceInput
            self.text = text
            self.attachments = attachments
            self.origin = origin
            self.reply = reply
            self.selection = selection
            self.automation = automation
            self.notice = notice
            self.spoken = spoken
            self.readAloudBySender = readAloudBySender
        }

        /// The id of the user message this becomes, so a client that showed it already (the Mac chat) finds the same row.
        package let id: UUID
        /// The ids of the screenshot items its files become, one per file in order, when the sender made them.
        package let fileItemIDs: [UUID]?
        package let text: String
        package let attachments: [URL]
        /// Who sent it when it was not typed on the Mac. Those are never put back in the Mac input.
        package var origin: ChatOrigin? = nil
        package var reply: Reply? = nil
        /// Text selected in another app when the chat opened. Mac local sends only.
        package var selection: FrontSelection? = nil
        /// The desktop helper handed it over. It is sent on its own and never joined to another message.
        package var handover: ChatHandover? = nil
        /// The id of the automation that sent the message. Those are never put back in the Mac input.
        package var automation: String? = nil
        /// The user said it aloud, so its reply starts with a summary that is read aloud.
        package var spoken = false
        /// The client that sent it reads the reply aloud, so the reply starts with a summary the client reads and the turn waits for
        /// its turn instead of steering a running one. The Mac itself says nothing.
        package var readAloudBySender = false
        /// The text came from a voice note or dictation sent to the chat. Its reply is not read aloud, but the turn runs on the voice model.
        package var voiceInput = false
        /// Whether the turn runs on the voice model: the user said it, here or on a phone.
        package var isSpokenTurn: Bool { spoken || readAloudBySender || voiceInput }
        /// A turn that only delivers pending system notices. It has no text and never reaches the draft.
        package var notice = false
        /// Whether a running turn can take it. Automations and notices wait for the turn to end, and so does a question from the desktop agent,
        /// which needs a turn of its own so the answer is to that question.
        package var steerable: Bool { automation == nil && !notice && !readAloudBySender && origin?.client != ChatOrigin.desktopClient }
    }

    /// What happened to a turn that an automation started, for `onAutomation`.
    package enum AutomationEvent: Equatable {
        case started
        case finished
        /// The reply was the task review's "nothing to do" line. The chat removed the prompt and the reply.
        case noChange
        case failed(String)
        /// The user or the chat ended it before or during the run. Not a fault in the automation.
        case cancelled(String)
    }

    /// What happened to a turn that another client started, for `onTurn`.
    package enum TurnEvent: Equatable, Codable {
        /// The agent was busy, so the message waits its turn.
        case queued
        case started
        /// The turn needs an approval. The Mac shows the same card.
        case approval(id: UUID, title: String, detail: String)
        /// An approval card was answered, here or on the Mac, or went away because the turn ended.
        case approvalDecided(id: UUID, outcome: ApprovalOutcome)
        /// The turn ended; the text is the last thing the agent wrote.
        case finished(String?)
        case failed(String)
    }

    package enum ApprovalOutcome: Equatable, Codable { case allowed, denied, ended }

    package nonisolated static let automationOrigin = ChatOrigin.automationClient
    /// A prompt or follow-up that a background job ran (`JobService`).
    package nonisolated static let jobOrigin = ChatOrigin.jobClient
    /// A message the user said aloud (`SpokenMessageController`).
    package nonisolated static let voiceOrigin = ChatOrigin.voiceClient

    package struct Approval: Identifiable {
        package init(title: String, detail: String, options: [PermissionOption] = [], responders: [(ApprovalDecision) -> Void]) {
            self.title = title
            self.detail = detail
            self.options = options
            self.responders = responders
        }

        package let id = UUID()
        package let title: String
        package let detail: String
        /// Exactly the answers the agent offered. Empty for a request that came without any.
        package let options: [PermissionOption]
        /// One request, one card, one answer: the option ids belong to the request that offered them.
        package var responders: [(ApprovalDecision) -> Void]

        package func respond(_ decision: ApprovalDecision) {
            responders.forEach { $0(decision) }
        }
    }

    /// A form the agent is waiting on (`elicitation/create`), with what the user has entered so far.
    package struct PendingForm: Identifiable {
        package init(form: ElicitationForm, answers: ElicitationAnswers = [:], respond: @escaping (ElicitationReply) -> Void) {
            self.form = form
            self.answers = answers
            self.respond = respond
        }

        package let id = UUID()
        package let form: ElicitationForm
        package var answers: ElicitationAnswers = [:]
        package let respond: (ElicitationReply) -> Void
    }

    /// Set just before an edit to the last item alone. That edit skips the copy of the old array, which would cost a pass over the
    /// whole transcript on every chunk, and `publishItemChanges` names the last item without comparing the rest.
    private var onlyLastItemEdited = false
    private var itemsBefore: [Item] = []
    /// Position of each held item by id, built on the first lookup after a change. An edit to the last item keeps it, because that
    /// edit changes no id and no position. Any other change drops it. A transcript that opens with thousands of items sends one
    /// `chat.item` for each, and each of those reads its item by id, so a scan per read costs a pass over the whole transcript.
    private var itemIndex: [UUID: Int]?
    package var items: [Item] = [] {
        willSet {
            changes.send()
            if !onlyLastItemEdited { itemsBefore = items }
        }
        didSet { publishItemChanges() }
    }
    /// Where `chat.item` and `chat.state` are published for API clients.
    package weak var events: APIEventBus?

    /// Publishes on the event bus, tagged with this chat's agent unless it is agent 1, so a client that watches several agents' chats can
    /// tell whose message changed.
    private func publish(_ kind: APIEventKind, id: String? = nil) {
        events?.publish(kind, id: id, agentId: ownerAgentID == AgentOwner.defaultID ? nil : ownerAgentID)
    }

    /// Publishes `chat.item` with the id of each item that was added or changed. A removal, a reset or a change to many items at once
    /// publishes it without an id, which tells a client to read the transcript again.
    private func publishItemChanges() {
        let lastOnly = onlyLastItemEdited
        onlyLastItemEdited = false
        if !lastOnly { itemIndex = nil }
        let old = itemsBefore
        itemsBefore = []
        guard events != nil else { return }
        if lastOnly, let last = items.last { return publish(.chatItem, id: last.id.uuidString) }
        guard let changed = Self.changedItems(old: old, new: items) else { return publish(.chatItem) }
        for id in changed { publish(.chatItem, id: id.uuidString) }
    }

    /// The most items one change may add or edit and still be published by id. A change to more items is a reset or a reload of the
    /// thread. One event for each of thousands of items makes every window read each of them in turn, so it publishes one event
    /// without an id, which tells a client to read the transcript again.
    private static let changeIDLimit = 8

    /// The ids of added or edited items, or nil when the change is not that: a removal, a reorder, a reset, or more than a few edits
    /// or additions.
    package static func changedItems(old: [Item], new: [Item]) -> [UUID]? {
        guard new.count >= old.count else { return old.isEmpty && new.isEmpty ? [] : nil }
        guard new.count - old.count <= changeIDLimit else { return nil }
        var changed: [UUID] = []
        for index in old.indices {
            guard old[index].id == new[index].id else { return nil }
            if old[index] != new[index] {
                changed.append(new[index].id)
                if changed.count > changeIDLimit { return nil }
            }
        }
        return changed + new[old.count...].map(\.id)
    }
    package var workspace: URL? {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    /// Set when the chat opened outside a coding app; the user picks a folder before sending.
    package private(set) var needsWorkspace = false {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    package private(set) var recents: [URL] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    /// The permission mode the agent reported for this chat's session, and every mode it advertises. Both are empty until the session
    /// starts. The chat offers exactly those modes and adds none.
    package private(set) var agentMode: String? {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    package private(set) var agentModes: [AgentMode] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }

    private static func modeKey(_ agent: ACPAgent) -> String { modeKey(agentID: agent.id) }
    private nonisolated static func modeKey(agentID: String) -> String { "chatMode.\(agentID)" }

    /// The mode the user picked in the chat for an agent, by its catalog id. Nil when there is no pick. The inbox review starts its
    /// session in this mode.
    package nonisolated static func pickedMode(agentID: String, defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: modeKey(agentID: agentID))
    }

    /// The mode the user picked for the current agent, kept across new chats, saved threads and restarts. Nil means the agent's own
    /// default, which is the mode the user set up in that agent (Claude Code reads `permissions.defaultMode`).
    package var pickedMode: String? {
        UserDefaults.standard.string(forKey: Self.modeKey(agent))
    }

    /// The user picked one of the agent's modes. Saved per agent, and applied to the open session at once.
    package func setMode(_ id: String) {
        guard agentModes.isEmpty || agentModes.contains(where: { $0.id == id }) else { return }
        if persists { UserDefaults.standard.set(id, forKey: Self.modeKey(agent)) }
        ChatLog.note("\(agent.name): user picked mode \(id)")
        if let acp { Task { await acp.setMode(id) } } else { agentMode = id }
    }

    /// Sets the model list without caching it, for previews and tests.
    package func receiveModels(_ list: [ChatModel]) { models = list }

    package func receiveModes(current: String?, modes: [AgentMode]) {
        agentModes = modes
        agentMode = current
    }

    package private(set) var state: State = .idle {
        willSet { changes.send() }
        didSet { if state != oldValue { publish(.chatState) } }
    }
    /// Approvals, forms and the queue change without `state` changing, so each publishes `chat.state` with what changed as the id.
    package private(set) var approvals: [Approval] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "approvals") }
    }
    package private(set) var forms: [PendingForm] = [] {
        willSet { changes.send() }
        didSet {
            publish(.chatState, id: "forms")
            onFormsChanged?()
        }
    }
    /// The agent whose main chat this is. Its threads are the ones `history` lists.
    package let ownerAgentID: String
    package private(set) var history: [ChatThread] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "threads") }
    }
    /// Messages typed while a turn runs. Each keeps the attachments present when it was queued.
    package private(set) var queue: [QueuedMessage] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "queue") }
    }
    /// Everything still going on in the background, and what finished: subagents, shells, monitors, workflows and IronPet jobs.
    package private(set) var background = BackgroundWorkList() {
        willSet { changes.send() }
        didSet {
            publish(.chatState, id: "background")
            scheduleBackgroundPrune()
        }
    }
    private var backgroundPruneTask: Task<Void, Never>?
    /// The clock for background rows. Tests set it.
    package var backgroundClock: () -> Date = Date.init
    /// Reads the last lines of a shell's or monitor's output file off the main actor.
    package var outputTail: (String) async -> [String]? = { path in await Task.detached { OutputTail.lines(at: path) }.value }
    /// Stops an IronPet job by its id. The Mac sets it to the job service's stop.
    package var jobStopper: ((String) -> Void)?
    /// Replaces `ACPBackend.stopAsyncTask` in tests.
    package var asyncTaskStopper: ((String) -> Void)?
    /// When each tool call started, for the elapsed time of the one that turns out to be a subagent.
    private var toolStarts: [String: Date] = [:]
    /// What the agent is doing right now, e.g. "Running `npm test`".
    package private(set) var activity: String? {
        willSet { changes.send() }
        didSet { if activity != oldValue { publish(.chatState, id: "status") } }
    }
    package private(set) var runStartedAt: Date? {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "status") }
    }
    package private(set) var lastRunDuration: TimeInterval? {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "status") }
    }
    /// Models the agent offered in its last session. Empty hides the picker.
    package private(set) var models: [ChatModel] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    package private(set) var agent: ACPAgent =
        AgentCatalog.agent(id: ChatAgentPreference.resolveID())! {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    /// Installed agents that answer `initialize`. Starts as just the current one until the check finishes.
    package private(set) var agents: [ACPAgent] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    package private(set) var commands: [SlashCommand] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "commands") }
    }
    package func receiveCommands(_ list: [SlashCommand]) {
        commands = list
        if persists { SlashCommand.store(list, for: agent.id) }
    }
    /// nil uses the agent's default model. Stored per agent.
    package var model: String? {
        willSet { changes.send() }
        didSet {
            if let registry { _ = try? registry.update(ownerAgentID, AgentRecordPatch(model: .some(model))) }
            else { UserDefaults.standard.set(model, forKey: "chatModel.\(agent.id)") }
            publish(.chatState, id: "options")
        }
    }
    /// The model a spoken message runs on. Nil is "Same as chat". Stored per agent, next to `model`.
    package var voiceModel: String? {
        willSet { changes.send() }
        didSet {
            if let registry { _ = try? registry.update(ownerAgentID, AgentRecordPatch(voiceModel: .some(voiceModel))) }
            else { UserDefaults.standard.set(voiceModel, forKey: "chatVoiceModel.\(agent.id)") }
            publish(.chatState, id: "options")
        }
    }
    /// The model a turn runs on. A queued message keeps whether it was spoken, and this resolves the setting when its turn starts, so a
    /// queued message follows its own kind (spoken or typed) and not the kind of the turn before it.
    package func turnModel(spoken: Bool) -> String? {
        spoken ? (voiceModel ?? model) : model
    }
    /// This chat's agent record. Once set, the chat's CLI and model are read from it and written to it, not kept in `UserDefaults`.
    private var registry: AgentRegistry?
    /// What the user calls this chat's agent. Agent 1 is the pet, named in Settings. Another agent has its own name.
    package var agentDisplayName: String {
        if ownerAgentID != AgentOwner.defaultID, let name = registry?.get(ownerAgentID)?.name { return name }
        return ConfigStore.shared.config.pet.name
    }

    /// The agent's standing instructions. They go with the first turn of every new agent session, after the memory notes.
    package private(set) var instructions: String = ""

    /// Starts reading and writing the chat's agent CLI and model on this chat's agent record. The registry needs the database, which opens
    /// after the chat is built, so the app calls this once it is open (after `AgentRegistry.adoptLegacySettings`). Calling it again reads
    /// the record again, which is how a changed CLI, model or instruction reaches a running chat.
    package func attach(registry: AgentRegistry) {
        guard let record = registry.get(ownerAgentID) else { return }
        self.registry = registry
        instructions = record.instructions
        guard let stored = AgentCatalog.agent(id: record.agentCli) else { return }
        if stored != agent {
            agent = stored
            models = Self.cachedModels(for: stored)
            commands = SlashCommand.cached(for: stored.id)
            if !agents.contains(stored) { agents.append(stored) }
        }
        if model != record.model { model = record.model }
        if voiceModel != record.voiceModel { voiceModel = record.voiceModel }
    }
    /// Set when an adapter has no runtime: the chat offers a one-time Bun download.
    package private(set) var runtimeOffer: String? {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    package private(set) var installingRuntime = false {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }
    /// Set when the agent asks the user to sign in.
    package private(set) var signInOptions: [AuthMethod] = [] {
        willSet { changes.send() }
        didSet { publish(.chatState, id: "options") }
    }

    package var modelName: String {
        guard let model else { return "Default" }
        return models.first { $0.id == model }?.name ?? model
    }

    /// Called when something needs the user while the chat is hidden.
    package var onAttention: ((String) -> Void)?
    /// A new approval card while the chat is hidden; answered from a notification.
    package var onApprovalNeeded: ((Approval) -> Void)?
    package var onApprovalResolved: ((UUID) -> Void)?
    /// A new form while the chat is hidden: a title and the form's message.
    package var onFormNeeded: ((String, String) -> Void)?
    package var isVisible = false
    /// Reports progress of turns that another client sent (`submit`), with the origin it gave.
    package var onTurn: ((ChatOrigin, TurnEvent) -> Void)?
    /// A form opened, closed or got an answer.
    package var onFormsChanged: (() -> Void)?
    /// Reports the start and end of a turn that an automation sent (`submitFromAutomation`).
    package var onAutomation: ((String, AutomationEvent) -> Void)?
    /// The final reply of an automation's turn, with the automation's id, for Ghost's memory to read as outside text.
    package var onAutomationAnswer: ((String, String) -> Void)?
    /// A turn ended in this thread, so its quiet time starts.
    package var onTurnEnded: ((String) -> Void)?
    /// Something happened that a voice client may answer or must forget: a reply that was read aloud, or a message sent to this chat.
    package var onMoved: ((Move) -> Void)?
    package enum Move: Equatable {
        /// A turn ended and its reply was read aloud. The text is what was read.
        case replyRead(String)
        /// The user, or a client on their behalf, sent a message.
        case userSent
    }
    /// The chat has nothing running or queued any more, after the reply was read aloud if it is read. The flag is true when the turn
    /// failed or was stopped. The Mac's spoken messages listen again on it.
    package var onSpokenTurnEnded: ((_ failed: Bool) -> Void)?
    /// The user moved on from this thread: a new chat, or another thread opened.
    package var onThreadLeft: ((String) -> Void)?
    private var automationRun: String?
    /// The `quiet` reply of an automation, by id. A turn whose final reply is exactly that text is hidden.
    package var quietReply: (String) -> [String]? = { _ in nil }
    private var turnOrigin: ChatOrigin?

    /// The IronPet thread. It is the first agent session's id and never changes, so memory search hits stay valid. A chat whose
    /// agent has not started a session yet (the agent is not installed, or failed to start) gets a new lowercase UUID string
    /// when its first message is sent, so the message is saved. That id then stays the thread's id, and the agent's first
    /// session is recorded as the thread's `session`.
    package private(set) var threadID: String? {
        didSet {
            if let openThreads {
                try? openThreads.saveOpenThread(threadID, agent: ownerAgentID)
            } else {
                guard persists else { return }
                UserDefaults.standard.set(threadID, forKey: threadKey)
            }
            // Other devices label the chat each agent has open (sync step 4).
            SyncFiles.shared?.current(agent: ownerAgentID, thread: threadID)
        }
    }
    /// The device that runs the open thread, for a thread synced from another device. Nil for this Mac's own.
    package private(set) var threadOwner: String?
    /// Whether this Mac runs the open thread. A thread of another device is read here and never gets a turn on this Mac: a message,
    /// an automation's prompt or a notice that would start one is refused.
    package var isLocalThread: Bool { threadOwner.map { $0 == ThreadStore.localNode } ?? true }
    /// A turn runs on the other Mac in the session of that Mac this chat shows (`RemoteSessionChat`). This Mac runs nothing.
    package private(set) var remoteRunning = false {
        willSet { changes.send() }
        didSet { if remoteRunning != oldValue { publish(.chatState) } }
    }
    /// Notices that came while a thread of another device was open. They go into the next thread of this Mac the chat shows.
    private var heldNotices: [(kind: String, text: String, title: String?, triggersTurn: Bool)] = []
    /// The agent session the thread runs on. Differs from `threadID` after a rollover; nil before the first turn and
    /// between a rollover and the first turn of the new session.
    package private(set) var agentSessionID: String?
    /// Writes the thread in the background, a moment after the last change.
    package var threadSaver = ThreadSaver.shared
    /// The index in the saved thread of `items[0]`. The chat holds the newest items of a long thread, and the saved ones before it stay
    /// in the store until a client asks for them (`page`). Zero when the chat holds the whole thread.
    package private(set) var windowStart = 0
    /// Whether the saved thread has items older than the ones this chat holds.
    package var hasEarlierItems: Bool { windowStart > 0 }

    /// The saved file of the open thread without its items, kept so a save does not read it again.
    private var earlierCache: (id: String, thread: ChatThread?)?
    /// The open thread without its items, as the last save left it.
    private var liveSummary: ChatThread?
    /// Sessions the thread left at a rollover, oldest first.
    private var previousSessions: [String] = []
    /// What the next new session's first turn carries after a rollover. Cleared once the new session exists.
    private var pendingHandoff: String?
    /// Set while the old session writes its handoff summary. The chat shows as busy, so messages queue.
    private var rollover: UUID?
    private var rolloverWaiting = false
    private var rolledFrom: (id: String, bytes: Int64)?
    /// The transcript size at which the chat moves to a fresh agent session.
    package var rolloverLimit: () -> Int64 = { Int64(Config.load().config.chat.sessionRolloverMB) * 1_048_576 }
    /// The size of an agent session's transcript: agent id, folder, session id. Nil when it cannot be located.
    package var sessionSize: (String, String, String) -> Int64? = { AgentTranscript.size(agent: $0, workspace: $1, session: $2) }
    /// How long the old session gets to write its summary before the chat builds one from its messages.
    package var handoffTimeout: Duration = .seconds(90)
    /// False for preview sessions, so rendering screenshots neither reads nor overwrites the real chat.
    private let persists: Bool
    /// Where the open thread's id is kept between launches instead of `UserDefaults`. The host passes its `ironpet.db` store, so each
    /// `IRONPET_ROOT` keeps its own chat. A session with it reopens that thread even when `restore` is false.
    private let openThreads: ChatStateStore?
    /// Where the open thread's id is kept between launches. Agent 1 keeps the key it always had.
    private var threadKey: String { ownerAgentID == AgentOwner.defaultID ? "chatThread" : "chatThread.\(ownerAgentID)" }
    private var acp: ACPBackend?
    /// Ignores events from a turn the user stopped.
    private var turnID: UUID?
    private var lastTurn: ACPTurn?
    /// Replaces the agent turn in tests: receives the turn and the callback that delivers its events.
    package var turnRunner: ((ACPTurn, @escaping (AgentEvent) -> Void) async -> Void)?
    /// Replaces `ACPBackend.steer` in tests. Setting it also turns steering on, as an agent that advertises it would.
    package var steerRunner: ((ACPTurn) async -> ACPBackend.SteerOutcome)?
    /// True while a steered message is being handed to the agent, so they go one at a time and in order.
    private var steering = false
    /// Set when the agent refused a steered message. The rest of this turn's queue waits for the turn to end.
    private var steerFailed = false
    /// Counts `stop()` calls, so a steer that was in flight when the user pressed Stop does not send its message after it.
    private var stops = 0
    /// Senders whose messages went into the running turn. They hear how the turn ended, like the sender that started it.
    private var steeredOrigins: [ChatOrigin] = []
    private var toolItems: [String: UUID] = [:]
    /// A tool row's own summary, before the count of its subagent's tool calls is added.
    private var toolBase: [String: String] = [:]
    /// The tool calls each subagent has made, by the subagent's tool-use id, in the order they started.
    private var subagentCalls: [String: [(id: String, ok: Bool?)]] = [:]
    /// The reply item that late updates extend, so a later result starts its own item.
    private var backgroundReply: UUID?
    /// The reply that was still streaming when a steered message landed below it. Further text of the same turn extends it, so the
    /// reply stays in one bubble above that message. A tool step or a new turn clears it. It stays after the turn ends so the turn's answer can still be found, and text only joins it while a turn runs.
    private var splitReply: UUID?
    /// How many widgets the running turn showed. A turn may show `ChatWidgetRuntime.maxWidgetsPerTurn`.
    private var widgetsThisTurn = 0
    /// Decisions made during the current run, so a repeated identical check isn't asked twice.
    /// Reads replies aloud. The Mac passes its speech player; without one nothing is spoken.
    package let speech: SpeechOutput
    private var speechChanges: [ChangeToken] = []
    /// The running turn was sent from the chat, not by another client or an automation, and it is a voice mode message, so its
    /// reply is read aloud, sentence by sentence as it streams in.
    private var turnSpeaks = false
    /// The running turn was sent by a client that reads the reply aloud itself. Its prompt tells the agent to keep the reply brief,
    /// and the client gets each sentence through `onReplyPiece`.
    private var turnReadAloudBySender = false
    /// Hands a client that reads replies aloud each sentence of the turn's reply, as soon as the sentence is complete. After the last
    /// sentence it is called with nil, just before `onTurn` reports the turn as finished. A failed turn gets no nil.
    package var onReplyPiece: ((ChatOrigin, String?) -> Void)?
    /// Cuts the message being written into sentences. A tool call or the end of the turn closes the message.
    private var replyStream = ReplySpeech.Stream()
    /// `speech.stopCount` when the turn started. A higher count means the user cut the speech short, so the rest of the turn is not read.
    private var turnSpeechStops = 0
    /// The user talked over the message that was being read (`cutReply`). The rest of that message stays silent, and the next message of
    /// the turn, the one after its next tool call, is read again.
    private var replyCut = false
    /// A tool call ended the assistant message, and no text of the next one has come yet.
    private var replyEndedByTool = false
    /// Something of the running turn was actually handed to the speaker, not skipped.
    private var turnSpoke = false
    /// The sentences of this turn that were read aloud.
    private var turnSpokenText: [String] = []
    /// True once an approval card was shown during the running turn. The user took part, so a quiet reply stays visible.
    private var turnAskedApproval = false
    /// True during a call or a meeting recording, when a reply is not read aloud on its own. Set by `AppDelegate`.
    package var isQuiet: () -> Bool = { false }
    /// False for an agent that is not the active one: its replies show as text and are not read aloud on their own. The speaker button
    /// on a reply still works. Set by `AppDelegate`; a chat with no other agent beside it always speaks.
    package var speaksReplies: () -> Bool = { true }

    package nonisolated static let scratchWorkspace = Paths.root.appendingPathComponent("scratch")

    /// `restore` reopens the chat that was open when the app last quit: its thread, folder and backend,
    /// plus the unsent draft and attachments. The picked permission mode is kept per agent, not per chat.
    /// Starts the agent's process and the probes. `AppDelegate` sets the Mac one right after creating the session.
    package var spawner: ProcessSpawner = UnsupportedProcessSpawner()

    /// `loadsThreads: false` leaves the thread list and the last chat unread until `loadThreadsAfterLaunch()`. The Mac app builds its
    /// first chat before `ThreadStore.database` is set, and reading threads then finds none.
    package init(restore: Bool = true, loadsThreads: Bool = true, speech: SpeechOutput? = nil, agentID: String = AgentOwner.defaultID,
                  openThreads: ChatStateStore? = nil) {
        ownerAgentID = AgentOwner.id(agentID)
        self.openThreads = openThreads
        history = loadsThreads ? ThreadStore.recent(agent: ownerAgentID, synced: ownerAgentID == AgentOwner.defaultID) : []
        threadsLoaded = loadsThreads
        self.speech = speech ?? UnsupportedSpeechOutput()
        persists = restore
        recents = (UserDefaults.standard.stringArray(forKey: "recentWorkspaces") ?? [])
            .map(URL.init(fileURLWithPath:))
            .filter { FileManager.default.fileExists(atPath: $0.path) && $0 != Self.scratchWorkspace }
        workspace = recents.first
        model = UserDefaults.standard.string(forKey: "chatModel.\(agent.id)")
        voiceModel = UserDefaults.standard.string(forKey: "chatVoiceModel.\(agent.id)")
        models = Self.cachedModels(for: agent)
        commands = SlashCommand.cached(for: agent.id)
        agents = [agent]
        if restore { Task { await refreshAgents() } }
        if (restore || openThreads != nil) && loadsThreads { restoreLastChat() }
        speechChanges = [self.speech.changes.observe { [weak self] in self?.changes.send() }]
        // Chats of several agents share one speaker, so the first chat (agent 1's) keeps its failure messages.
        if self.speech.onFailure == nil { self.speech.onFailure = { [weak self] message in self?.items.append(Item(kind: .error(message))) } }
    }

    /// The user talked over the reply: its voice stops, and the rest of the message that was being read is not read. What the agent writes
    /// after its next tool call is read again. Esc and the stop button still end the reading for the whole turn, because they stop the
    /// speech without this call. Does nothing while the chat is not speaking, so a stop that nothing was playing for never silences a turn.
    package func cutReply() {
        guard let reading = speech.speakingID, turnSpeaks, items.contains(where: { $0.id == reading }) else { return }
        speech.stop()
        if replyEndedByTool {
            // The message being read already ended at its tool call, so the next one is read.
            turnSpeechStops = speech.stopCount
        } else {
            replyCut = true
        }
    }

    /// Reads a reply aloud, or stops it when it is the one being read.
    package func toggleSpeech(_ item: Item) {
        guard case .assistant(let text) = item.kind else { return }
        if speech.speakingID == item.id { speech.stop() } else { try? speech.speak(text, id: item.id) }
    }

    /// Adds an error line to the transcript, such as a voice note that could not be transcribed. Returns its id.
    @discardableResult
    package func appendNotice(_ message: String) -> UUID {
        let item = Item(kind: .error(message))
        items.append(item)
        return item.id
    }

    package func removeItem(_ id: UUID) { items.removeAll { $0.id == id } }

    /// Adds an assistant message that carries `widget`, with `text` as its text version. Only while a turn runs: the widget belongs to
    /// the answer being written. Text the agent streams afterwards opens a new message. Returns the new message's id, or the reason
    /// the agent can act on.
    package func showWidget(text: String, widget: ChatWidget) -> Result<UUID, ChatWidgetRuntime.Failure> {
        guard isRunning else { return .failure(.init("chat_widget_show works only while you answer in the chat")) }
        guard widgetsThisTurn < ChatWidgetRuntime.maxWidgetsPerTurn else {
            return .failure(.init("a turn may show at most \(ChatWidgetRuntime.maxWidgetsPerTurn) widgets"))
        }
        widgetsThisTurn += 1
        let item = Item(kind: .assistant(text), widget: widget)
        splitReply = nil
        backgroundReply = nil
        items.append(item)
        saveThread()
        return .success(item.id)
    }

    /// Replaces the widget of a message this chat holds, after a click. False when the chat does not hold the message.
    @discardableResult
    package func updateWidget(_ id: UUID, to widget: ChatWidget) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id && $0.widget != nil }) else { return false }
        items[index].widget = widget
        saveThread(immediately: true)
        return true
    }

    /// The held item with this id, found through `itemIndex`.
    private func held(_ id: UUID) -> Item? {
        if itemIndex == nil {
            var built: [UUID: Int] = [:]
            built.reserveCapacity(items.count)
            for (position, item) in items.enumerated() where built[item.id] == nil { built[item.id] = position }
            itemIndex = built
        }
        guard let position = itemIndex?[id], items.indices.contains(position), items[position].id == id else { return nil }
        return items[position]
    }

    /// The item with this id: one the chat holds, or a saved one before them, read from the store.
    package func item(_ id: UUID) -> Item? {
        if let held = held(id) { return held }
        guard windowStart > 0, let threadID, let position = ThreadStore.position(of: id, in: threadID), position < windowStart else { return nil }
        return ThreadStore.items(threadID, from: position, to: position + 1)?.first
    }

    /// The `limit` items that `visible` accepts before the item `before` (the newest ones without it), oldest first, and whether older
    /// ones exist. The items this chat holds come first, then the saved ones before them, read from the store: the older thousands are
    /// never held. Nil when `before` names an item neither holds, so a client never merges a page it cannot place.
    package func page(before: UUID?, limit: Int, visible: ((Item) -> Bool)? = nil) -> (items: [Item], hasMore: Bool)? {
        ThreadStore.page(window: items, earlier: windowStart, thread: threadID, before: before, limit: limit, visible: visible)
    }

    private var threadsLoaded = true

    /// Reads the thread list and reopens the last chat for a session built with `loadsThreads: false`. The Mac app builds its first
    /// chat before it opens `ironpet.db` and sets `ThreadStore.database`, so the chat calls this once the database is set and the
    /// storage migration has run. Does nothing when the threads were already loaded, so a second call changes nothing.
    package func loadThreadsAfterLaunch() {
        guard !threadsLoaded else { return }
        threadsLoaded = true
        refreshHistory()
        if persists || openThreads != nil { restoreLastChat() }
    }

    private func restoreLastChat() {
        let id = if let openThreads { openThreads.openThread(agent: ownerAgentID) } else { UserDefaults.standard.string(forKey: threadKey) }
        if let id, let thread = ThreadStore.tail(id, track: true) {
            apply(thread.restoredAfterQuit(), reason: "restore after launch")
        }
    }

    /// Writes the open thread to disk, e.g. when the app quits mid-run.
    package func persistForRelaunch() {
        guard persists || openThreads != nil else { return }
        saveThread(immediately: true)
        threadSaver.flush()
    }

    package var mood: PetMood? {
        if !approvals.isEmpty || !forms.isEmpty { return .needsInput }
        switch state {
        case .running: return .working
        case .done: return .done
        case .failed: return .failed
        case .idle: return isVisible ? .listening : nil
        }
    }

    package var isRunning: Bool { state == .running }

    /// Called when the chat opens. The session and folder stay as they are. Only when no folder was ever chosen does
    /// the picker show.
    package func prepareForShow() {
        if state == .done || state == .failed, approvals.isEmpty, forms.isEmpty { state = .idle }
        if workspace == nil { needsWorkspace = true }
    }

    package func use(_ url: URL) {
        let changed = workspace != url
        workspace = url
        needsWorkspace = false
        if url != Self.scratchWorkspace {
            recents = [url] + recents.filter { $0 != url }.prefix(7)
            UserDefaults.standard.set(recents.map(\.path), forKey: "recentWorkspaces")
        }
        if changed { ChatLog.note("workspace changed to \(url.path)") }
        if changed, !items.isEmpty, !isRunning { newChat(reason: "folder picked: \(url.path)") }
    }

    /// For general questions that are not about a project.
    package func useNoProject() {
        try? FileManager.default.createDirectory(at: Self.scratchWorkspace, withIntermediateDirectories: true)
        use(Self.scratchWorkspace)
    }

    package var workspaceLabel: String {
        guard let workspace else { return "Choose a folder" }
        return workspace == Self.scratchWorkspace ? "No project" : workspace.lastPathComponent
    }

    package func setAgent(_ next: ACPAgent) {
        guard next != agent, !isRunning else { return }
        ChatLog.note("agent changed from \(agent.id) to \(next.id)")
        select(next)
        if !items.isEmpty { newChat(reason: "agent changed to \(next.id)") }
    }

    private func select(_ next: ACPAgent) {
        agent = next
        if let registry {
            // The record brings back the model last picked for this CLI.
            let record = try? registry.update(ownerAgentID, AgentRecordPatch(agentCli: next.id))
            model = record?.model
            voiceModel = record?.voiceModel
        } else {
            UserDefaults.standard.set(next.id, forKey: ChatAgentPreference.key)
            model = UserDefaults.standard.string(forKey: "chatModel.\(next.id)")
            voiceModel = UserDefaults.standard.string(forKey: "chatVoiceModel.\(next.id)")
        }
        models = Self.cachedModels(for: next)
        commands = SlashCommand.cached(for: next.id)
        if !agents.contains(next) { agents.append(next) }
    }

    /// Lists the installed agents that speak ACP. The first launch switches to an installed one if the saved choice is missing.
    package func refreshAgents() async {
        // Before `AppDelegate` wires the Mac spawner every probe would fail, and the list would lose the agents that answer by spawning.
        guard spawner.isSupported else { return }
        let found = ACPProbe.chatAgents(from: await ACPProbe.installed(spawner: spawner))
        guard !found.isEmpty else { return }
        agents = found
        if !found.contains(agent), items.isEmpty, !isRunning, let first = found.first { select(first) }
    }

    /// Lists the agents whose program is on the PATH, without starting any of them. A host with no Mac app around it uses this where
    /// the Mac probes each agent with `initialize` (`refreshAgents`), which costs a process per agent. The list holds only agents that
    /// are installed, so the default agent is missing from it on a machine that does not have that CLI.
    package func listInstalledAgents() {
        agents = AgentCatalog.present()
    }

    package static func cachedModels(for agent: ACPAgent) -> [ChatModel] {
        ChatStateStore.shared?.cachedModels(for: agent.id) ?? []
    }

    /// Sample conversations for `--render-previews`.
    package enum Preview { case done, approval, markdown, form, rows }

    /// The `.done` sample with its turn still running, for the composer's Stop capsule.
    package func loadRunningPreview() {
        loadPreview(.done)
        state = .running
    }

    package func loadPreview(_ preview: Preview) {
        workspace = URL(fileURLWithPath: "/Users/you/code/demo-app")
        needsWorkspace = false
        if preview == .rows {
            // An automation notice above a folded run of commands, to compare the two quiet rows.
            items = [
                Item(kind: .notice("Automation: Task review\nReview the open tasks and report which are blocked.")),
                Item(kind: .tool("Ran `git status`", ok: true)),
                Item(kind: .tool("Ran `npm test`", ok: true)),
                Item(kind: .assistant("Two tasks are blocked on review.")),
            ]
            state = .done
            return
        }
        if preview == .markdown {
            items = [
                Item(kind: .user("how does login refresh the token?")),
                Item(kind: .assistant("""
                    ## Token refresh

                    `login()` stores the session, then **refreshes the token** before it expires:

                    1. Read the expiry from the session
                    2. Schedule `refreshToken()` 60 s early
                       - retries twice on a network error
                    3. Replace the stored token

                    | Step | File |
                    |------|------|
                    | Login | `src/auth/login.ts` |
                    | Refresh | `src/auth/session.ts` |

                    ```ts
                    await refreshToken(session)
                    ```

                    > The test was flaky because step 2 was not awaited.

                    ```mermaid
                    graph LR
                      A[login] --> B[store session] --> C[refresh token]
                    ```
                    """)),
            ]
            state = .done
            return
        }
        items = [
            Item(kind: .user("why is the login test flaky?")),
            Item(kind: .tool("Ran `npm test -- login`", ok: false)),
            Item(kind: .tool("Read src/auth/session.ts", ok: true)),
            Item(kind: .assistant("`refreshToken()` resolves after the test checks the session, so it fails whenever the mock server is slow. Awaiting it in `login()` fixes it. Want me to make the change?")),
            Item(kind: .user("yes please")),
        ]
        switch preview {
        case .approval:
            items.append(Item(kind: .tool("Edited src/auth/session.ts", ok: true)))
            state = .running
            activity = "Waiting for you"
            runStartedAt = Date().addingTimeInterval(-9)
            approvals = [Approval(title: "Run this command?", detail: "npm test -- login --runInBand", responders: [])]
        case .done:
            items.append(Item(kind: .tool("Edited src/auth/session.ts", ok: true)))
            items.append(Item(kind: .tool("Ran `npm test -- login`", ok: true)))
            items.append(Item(kind: .assistant("Done! `login()` now waits for the token refresh, and the test passed 20 runs in a row.")))
            state = .done
            lastRunDuration = 14
        case .markdown, .rows:
            break
        case .form:
            state = .running
            activity = "Waiting for you"
            runStartedAt = Date().addingTimeInterval(-9)
            if let form = ElicitationForm.parse(Self.sampleForm) {
                forms = [PendingForm(form: form, answers: ["question_0": .one("Swift Testing"), "question_1": .many(["lint"])], respond: { _ in })]
            }
        }
    }

    /// One moment of a sample conversation, for the `--render-videos` clips: running while `activity` or `approval` is set,
    /// otherwise done, or idle with no items.
    package func showPreview(_ items: [Item], activity: String? = nil, approval: (title: String, detail: String)? = nil, ranFor: TimeInterval? = nil) {
        workspace = URL(fileURLWithPath: "/Users/you/code/demo-app")
        needsWorkspace = false
        self.items = items
        let running = activity != nil || approval != nil
        state = running ? .running : items.isEmpty ? .idle : .done
        self.activity = approval == nil ? activity : "Waiting for you"
        runStartedAt = running ? Date().addingTimeInterval(-(ranFor ?? 4)) : nil
        lastRunDuration = running ? nil : ranFor
        approvals = approval.map { [Approval(title: $0.title, detail: $0.detail, responders: [])] } ?? []
    }

    /// A reply with every text block, for the markdown previews.
    package static let sampleMarkdown = """
    ## Plan
    The first paragraph has `code`, **bold**, a [link](https://example.com) and the path /etc/hosts, and it runs long enough to wrap onto a second line.

    - First item is long enough to wrap onto a second line at the narrow column width, so the hanging indent shows
      - Nested item
        - Deeper nested item
    - [ ] Open task item
    - [x] Done task item

    1. One
    2. Two is long enough to wrap onto a second line at the narrow column width, so the hanging indent shows
    3. Three

    > A quoted line that also wraps around when the column is narrow enough to need it, with `code` inside.

    ```swift
    let answer = 42
    ```

    Closing paragraph after the code block.
    """

    private static let sampleForm: JSON = [
        "mode": "form", "message": "Please answer the following questions.",
        "requestedSchema": ["type": "object", "properties": [
            "question_0": ["type": "string", "title": "Test runner", "description": "Which test runner should the new tests use?",
                           "oneOf": [["const": "XCTest", "title": "XCTest", "description": "Already used by every test in this repo"],
                                     ["const": "Swift Testing", "title": "Swift Testing", "description": "Newer macros, needs Xcode 16"]]],
            "question_0_custom": ["type": "string", "title": "Other", "description": "Type your own answer, or add a note to the option you chose above (optional)."],
            "question_1": ["type": "array", "title": "Checks", "description": "Which checks should run before the commit?",
                           "items": ["anyOf": [["const": "lint", "title": "Lint"], ["const": "build", "title": "Build", "description": "swift build"],
                                               ["const": "test", "title": "Tests", "description": "swift test, about two minutes"]]]],
            "question_1_custom": ["type": "string", "title": "Other", "description": "Type your own answer to add to your selection above (optional)."],
        ] as JSON],
    ]

    /// Most characters of the original that reach the agent.
    package static let replyLimit = 4000

    private static let replyTime: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    /// The prompt the agent receives for a reply: the original quoted in full, then the user's text.
    package static func replyPrompt(_ reply: Reply, text: String) -> String {
        var original = reply.text
        var note = ""
        if original.count > replyLimit {
            note = "\n[The original was cut here. It is \(original.count) characters long.]"
            original = String(original.prefix(replyLimit))
        }
        let owner = reply.fromUser ?? (reply.sender == "You") ? "your own" : "\(reply.sender)'s"
        let when = reply.date.map { " from \(replyTime.string(from: $0))" } ?? ""
        let quoted = (original + note).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        let lead = reply.selection == true ? "About this part of" : "Replying to"
        return "> \(lead) \(owner) message\(when):\n\(quoted)\n\n\(text)"
    }

    /// What the agent receives: optional front-app selection, then an optional reply quote, then the user's text.
    package static func outgoingPrompt(text: String, reply: Reply?, selection: FrontSelection?, handover: ChatHandover? = nil) -> String {
        if let handover {
            return DesktopHandoverPrompt.build(words: text, reason: handover.reason, note: handover.note, selection: selection)
        }
        let withReply = reply.map { replyPrompt($0, text: text) } ?? text
        return selection.map { FrontSelection.prompt($0, text: withReply) } ?? withReply
    }

    /// The picked permission mode is not touched: it is kept per agent, not per chat.
    package func newChat(reason: String = "new chat requested") {
        ChatLog.note("chat cleared (\(items.count) items, thread \(threadID ?? "none")): \(reason)")
        if let threadID { onThreadLeft?(threadID) }
        stop()
        shutdownAgent()
        items = []
        windowStart = 0
        threadID = nil
        threadOwner = nil
        remoteRunning = false
        agentSessionID = nil
        previousSessions = []
        pendingHandoff = nil
        jobMessages = []
        background.dropChatWork()
        toolStarts = [:]
        subagentCalls = [:]
        state = .idle
        lastRunDuration = nil
        postHeldNotices()
    }

    package func open(_ thread: ChatThread) {
        if let threadID, threadID != thread.id { onThreadLeft?(threadID) }
        stop()
        shutdownAgent()
        // The history list holds titles only for the open thread. Its latest state may still be waiting to be written.
        threadSaver.flush()
        // A thread without items, as the history list holds it, is read from the store: only its newest page. One that comes with its
        // items (a thread of another device, or one a caller built) is shown as it is.
        apply(thread.items.isEmpty ? ThreadStore.tail(thread.id, track: true) ?? thread : thread, reason: "opened from history")
    }

    private func apply(_ thread: ChatThread, reason: String) {
        ChatLog.note("thread \(thread.id) loaded (\(thread.items.count) of \(thread.storedCount ?? thread.items.count) items), replacing thread \(threadID ?? "none"): \(reason)")
        // A thread of another device names that device's agent and folder: this Mac runs no turn in it, so its own chat keeps the
        // agent and folder the next local turn uses. The test is `isLocalThread`'s: only sync writes an owner into a thread file
        // here, so a thread with one is another device's also at launch, when agent 1's chat restores it before the log is open.
        let local = thread.owner.map { $0 == ThreadStore.localNode } ?? true
        if local, let saved = AgentCatalog.agent(id: thread.agent), saved != agent { select(saved) }
        items = thread.items
        windowStart = thread.windowStart
        threadOwner = thread.owner
        remoteRunning = false
        threadID = thread.id
        var kind = thread
        kind.items = []
        earlierCache = (thread.id, kind)
        // Another device's thread names that device's agent session, which no agent here has: a fork automation gets none.
        agentSessionID = local ? thread.activeSession : nil
        previousSessions = thread.previousSessions ?? []
        pendingHandoff = thread.handoff
        jobMessages = []
        state = .idle
        guard local else { return }
        let url = URL(fileURLWithPath: thread.workspace)
        workspace = url
        needsWorkspace = false
        if url != Self.scratchWorkspace { recents = [url] + recents.filter { $0 != url }.prefix(7) }
        postHeldNotices()
    }

    // MARK: Another Mac's session

    /// Shows the messages of the other Mac's chat while it has this session open, and whether a turn runs there. Only for the open
    /// thread of another device: this Mac's own threads are never written from outside. Nothing is saved, as for any such thread.
    package func mirror(_ items: [Item], running: Bool, thread: String) {
        guard !isLocalThread, threadID == thread else { return }
        if items != self.items {
            // The other Mac sends its newest messages, which start elsewhere than the page this chat read from the store. The
            // saved messages before the first one it sent are the earlier ones, so a page back does not repeat any message.
            if items.first?.id != self.items.first?.id {
                windowStart = items.first.flatMap { ThreadStore.position(of: $0.id, in: thread) } ?? 0
            }
            self.items = items
        }
        remoteRunning = running
    }

    /// Adds a message to the open thread of another device: one sent from here until the other Mac has it, or an error.
    package func mirror(appending item: Item, thread: String) {
        guard !isLocalThread, threadID == thread else { return }
        items.append(item)
    }

    package func mirror(running: Bool, thread: String) {
        guard !isLocalThread, threadID == thread else { return }
        remoteRunning = running
    }

    /// Writes the thread in the background. The snapshot is cheap to take: it shares the items array, and the encode and
    /// the file write run on `threadSaver`'s queue. `immediately` skips the wait, for the end of a turn.
    /// A thread of another device is written only by sync (`ThreadStore.applySynced`): a save here would put back what the chat
    /// loaded over a newer synced file.
    private func saveThread(immediately: Bool = false) {
        guard let threadID, let workspace, isLocalThread else { return }
        let firstPrompt = items.lazy.compactMap { item -> String? in
            if case .user(let text) = item.kind { return text } else { return nil }
        }.first ?? "Chat"
        let title = firstPrompt.count > 60 ? String(firstPrompt.prefix(57)) + "…" : firstPrompt
        var thread = ChatThread(id: threadID, title: title, workspace: workspace.path, updatedAt: Date(), items: items, agent: agent.id,
                                agentId: ownerAgentID, windowStart: windowStart)
        // Continuing an automation's thread keeps it marked as one, and keeps its run count.
        let earlier = earlierThread(threadID)
        // The first message is not in the items this chat holds, so the title the thread has stays.
        if windowStart > 0, let earlier { thread.title = earlier.title }
        if let earlier, earlier.automation != nil {
            thread.title = earlier.title
            thread.automation = earlier.automation
            thread.automationName = earlier.automationName
            thread.runs = earlier.runs
        }
        if let earlier, earlier.job != nil || earlier.voice == true {
            thread.title = earlier.title
            thread.job = earlier.job
            thread.voice = earlier.voice
        }
        // An empty session marks a thread whose agent has not started one (`ChatThread.activeSession`).
        thread.session = agentSessionID == threadID ? nil : agentSessionID ?? (pendingHandoff == nil ? "" : nil)
        thread.previousSessions = previousSessions.isEmpty ? nil : previousSessions
        thread.handoff = pendingHandoff
        // The reply still streaming is logged once, with its final text, by the save at the end of the turn.
        if isRunning, let last = items.last, case .assistant = last.kind, last.widget == nil { thread.streaming = last.id }
        if immediately { threadSaver.scheduleNow(thread) } else { threadSaver.schedule(thread) }
        var summary = thread
        summary.items = []
        liveSummary = summary
        history = ThreadStore.recent(merging: summary, into: history)
    }

    /// The thread's file as it was when the chat took the thread up, without items. Read once per thread, so a save during
    /// a turn does not decode the file. Values another writer changes later arrive through `apply` and `threadSaved`.
    private func earlierThread(_ id: String) -> ChatThread? {
        if let cached = earlierCache, cached.id == id { return cached.thread }
        let thread = ThreadStore.header(id)
        earlierCache = (id, thread)
        return thread
    }

    /// Reloads the thread list after something else saved a thread, such as an automation run.
    package func refreshHistory() {
        let saved = ThreadStore.recent(agent: ownerAgentID, synced: ownerAgentID == AgentOwner.defaultID)
        // The open thread may not be on disk yet, or only in an older state.
        if let live = liveSummary, saved.first(where: { $0.id == live.id }).map({ $0.updatedAt < live.updatedAt }) ?? true {
            history = ThreadStore.recent(merging: live, into: saved)
        } else {
            history = saved
        }
    }

    /// A background job saved `thread`. When it is the one on screen and no turn of the chat's own is running, the
    /// transcript shows the job's new steps.
    package func threadSaved(_ thread: ChatThread) {
        if thread.id == threadID {
            var kind = thread
            kind.items = []
            earlierCache = (thread.id, kind)
        }
        refreshHistory()
        guard thread.id == threadID, !isRunning else { return }
        let sent = Set(thread.items.compactMap { item -> String? in
            if case .user(let text) = item.kind { return text } else { return nil }
        })
        // Messages typed here that the job has not started on yet are not in its transcript.
        jobMessages.removeAll { sent.contains($0.sent) }
        windowStart = thread.windowStart
        items = thread.items + jobMessages.map(\.item)
    }

    /// What a message typed in a job's thread sends to the job.
    package static func jobMessage(_ text: String, reply: Reply?, files: [URL], selection: FrontSelection? = nil, handover: ChatHandover? = nil) -> String {
        var message = outgoingPrompt(text: text, reply: reply, selection: selection, handover: handover)
        if !files.isEmpty { message += (message.isEmpty ? "" : "\n\n") + "Attached files:\n" + files.map { "- \($0.path)" }.joined(separator: "\n") }
        return message
    }

    /// Messages typed into the open job thread that are waiting for the job's current turn to end.
    private var jobMessages: [(item: Item, sent: String)] = []

    /// Takes a message typed in a thread whose background job is still running (thread id, text). Returns false when no
    /// job runs there, so the chat sends it itself.
    package var jobFollowUp: ((String, String) -> Bool)?
    /// Whether a reply to a message sent from the chat is read aloud: only a voice mode message is, and only when a speech model
    /// is set. Such a turn tells the agent to keep its reply very brief.
    /// A turn is running whose reply is read aloud, so a job it starts has its updates said.
    package var readsReply: Bool { isRunning && turnSpeaks }

    /// Whether voice mode is on. Set by `AppDelegate` from the voice recorder. While it is on, every reply of the chat is read aloud,
    /// whether the message was spoken, typed or pasted.
    package var voiceModeActive: () -> Bool = { false }

    /// `desktopControl.speakReplies`, set by `AppDelegate`. Read only for the reply to a request the desktop helper handed over.
    package var speakHandoverReplies: () -> Bool = { false }

    /// Called when a handed-over request's turn ends without an error and no chat window is on screen, with the card text for the
    /// reply (its first sentences). The Mac shows it by the flame.
    package var onHandoverReply: ((String) -> Void)?
    private var turnIsHandover = false

    private func replySpoken(afterSpokenMessage spoken: Bool, handover: Bool = false) -> Bool {
        guard (spoken || voiceModeActive()) && speech.isEnabled() else { return false }
        // One gate for the helper's lines and the read-aloud of a handover reply. A message spoken into voice mode is not the helper's.
        let context = DesktopEndNotice.SpeakContext(speechOn: true, quiet: false, voiceModeActive: voiceModeActive(), chatReading: false,
                                                    startedByChat: false, speakReplies: speakHandoverReplies())
        return DesktopSpeakGate.speaks(origin: handover ? .handoverReply : .voiceModeReply, setting: speakHandoverReplies(), context: context)
    }

    /// What happened to a message typed on this Mac.
    package enum LocalSend: String, Codable { case ignored, sent, queued, toJob, needsFolder }

    /// A message typed on this Mac. A running turn queues it, a running background job in this thread takes it, and with no
    /// folder chosen it is refused so the picker can show. The caller keeps the draft until the answer says it was taken.
    package func submitLocal(_ text: String, files: [URL], reply: Reply?, selection: FrontSelection? = nil, spoken: Bool = false,
                              voiceInput: Bool = false, handover: ChatHandover? = nil, itemID: UUID? = nil, fileItemIDs: [UUID]? = nil) -> LocalSend {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !files.isEmpty, isLocalThread else { return .ignored }
        onMoved?(.userSent)
        speech.stop()
        // This stop ends the reading of the turn before it. A steered message joins the running turn, whose reply is read again.
        turnSpeechStops = speech.stopCount
        // A second process on the job's session would race it, so everything typed here goes to the job: a reply as its
        // quoted prompt, attachments as their paths.
        let message = Self.jobMessage(prompt, reply: reply, files: files, selection: selection, handover: handover)
        if !isRunning, let threadID, jobFollowUp?(threadID, message) == true {
            let item = Item(id: itemID ?? UUID(), kind: .user(prompt.isEmpty ? "Attached files" : prompt), origin: Self.jobOrigin, reply: reply, handover: handover)
            items.append(item)
            jobMessages.append((item, message))
            return .toJob
        }
        if isRunning {
            queue.append(QueuedMessage(text: prompt, attachments: files, reply: reply, selection: selection, spoken: spoken, voiceInput: voiceInput, handover: handover,
                                       id: itemID ?? UUID(), fileItemIDs: fileItemIDs))
            steerNext()
            return .queued
        }
        return start(prompt: prompt, shots: files, reply: reply, selection: selection, spoken: spoken, voiceInput: voiceInput, handover: handover,
                     itemID: itemID, fileItemIDs: fileItemIDs) ? .sent : .needsFolder
    }

    /// Starts a turn. Returns false, without sending, when no folder is chosen or the hooks are missing.
    @discardableResult
    private func start(prompt: String, shots: [URL], from client: ChatOrigin? = nil, reply: Reply? = nil,
                       selection: FrontSelection? = nil, automation: String? = nil, silent: Bool = false, spoken: Bool = false,
                       readAloudBySender: Bool = false, voiceInput: Bool = false, clientID: String? = nil,
                       handover: ChatHandover? = nil, itemID: UUID? = nil, fileItemIDs: [UUID]? = nil) -> Bool {
        // The last guard: whatever asked for the turn, none runs in a thread of another device.
        guard isLocalThread else { return false }
        var prompt = prompt
        let pendingMeta = items.flatMap { $0.meta != nil && $0.metaSent != true ? $0.meta! : [] }
        // A notice turn with nothing left to deliver (a message went first and took it) has nothing to do.
        if silent, pendingMeta.isEmpty { return true }
        let background = client != nil || automation != nil || silent
        if background, workspace == nil {
            // No chat has a folder yet. The no-project folder is what a chat with no code context uses.
            try? FileManager.default.createDirectory(at: Self.scratchWorkspace, withIntermediateDirectories: true)
            workspace = Self.scratchWorkspace
            needsWorkspace = false
        }
        // A message from another client uses the chat as it is, so it does not wait for a folder pick.
        guard background || !needsWorkspace, let workspace else {
            needsWorkspace = true
            return false
        }
        if background, state == .done || state == .failed { state = .idle }
        if prompt.isEmpty, !silent { prompt = client == nil ? "Help me with what's on my screen." : "Help me with the attached file." }
        let origin = client?.client ?? (automation != nil ? Self.automationOrigin : spoken ? Self.voiceOrigin : nil)
        let sender = client?.sender
        splitReply = nil
        widgetsThisTurn = 0
        let spokenTurn = !silent && automation == nil && (spoken || readAloudBySender || voiceInput)
        let modelForTurn = turnModel(spoken: spokenTurn)
        if !silent {
            items += shots.enumerated().map { index, shot in
                Item(id: fileItemIDs.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? UUID(), kind: .screenshot(shot.path), origin: origin, sender: sender)
            }
            var user = Item(id: itemID ?? UUID(), kind: .user(prompt), origin: origin, reply: reply, selection: selection, sender: sender, handover: handover)
            user.answeredBy = answeringModelName(modelForTurn)
            items.append(user)
            // The agent may fail before it names a session, and the message must survive that and a hard stop of the server.
            if threadID == nil {
                threadID = UUID().uuidString.lowercased()
                saveThread()
            }
        }
        // The first turn of every new agent session carries the memory notes. Building them and recalling the memories for this message read
        // the memory store, so `run` does both off the main actor after the message is on screen. What they need from this actor is taken here.
        let handoff = pendingHandoff
        let instructions = self.instructions
        let deviceBlock = ChatDevices.shared?.current().agentBlock
        let firstPrompt = prompt
        let recallQuery = (!silent && automation == nil) ? prompt : nil
        if agentSessionID == nil || recallQuery != nil { MemoryPreamble.refreshSettings() }
        let notesBuilder: @Sendable () -> String? = {
            var built = Self.preambleBuilder(workspace, firstPrompt)
            if let handoff, let notes = built { built = SessionHandoff.insert(handoff, into: notes) }
            if let deviceBlock { built = [built, deviceBlock].compactMap { $0 }.joined(separator: "\n\n") }
            return Self.withWordList(Self.withInstructions(instructions, built))
        }
        let buildPreamble: (@Sendable () -> String?)? = agentSessionID == nil ? notesBuilder : nil
        turnOrigin = client
        turnIsHandover = handover != nil
        turnSpeaks = client == nil && automation == nil && !silent && replySpoken(afterSpokenMessage: spoken, handover: handover != nil)
        turnReadAloudBySender = client != nil && readAloudBySender && automation == nil && !silent
        replyStream = ReplySpeech.Stream()
        turnSpeechStops = speech.stopCount
        replyCut = false
        replyEndedByTool = false
        turnSpoke = false
        turnSpokenText = []
        turnAskedApproval = false
        if let client { onTurn?(client, .started) }
        automationRun = automation
        if let automation { onAutomation?(automation, .started) }
        // Pending notices go with this turn once. What the user, a client or a tool wrote cannot contain a genuine meta tag.
        for index in items.indices where items[index].meta != nil && items[index].metaSent != true { items[index].metaSent = true }
        let sent = MetaTag.escape(Self.outgoingPrompt(text: prompt, reply: reply, selection: selection, handover: handover))
        // A dictated or voice-mode message ends with the spoken marker, so the agent knows a misheard word may be the transcript's.
        var text = silent ? MetaTag.triggerLead : ReplySpeech.prompt(WordListAgent.marked(sent, spoken: spokenTurn), on: turnSpeaks || turnReadAloudBySender)
        if !pendingMeta.isEmpty { text += "\n\n" + MetaTag.block(pendingMeta) }
        if !silent { markHandedOver(clientID) }
        run(ACPTurn(prompt: text, preamble: nil, workspace: workspace, resume: agentSessionID, model: modelForTurn,
                    images: shots.filter(FolderFileIntake.isImageFile), files: shots.filter { !FolderFileIntake.isImageFile($0) }),
            laterPreamble: buildPreamble, autoRecallQuery: recallQuery)
        return true
    }

    /// The model's name for the transcript when it is not the chat model, so a turn on the voice model says which one answered.
    private func answeringModelName(_ id: String?) -> String? {
        guard id != model, let id else { return nil }
        return models.first { $0.id == id }?.name ?? id
    }

    /// The agent's standing instructions after the memory notes. Empty instructions change nothing, so agent 1 sends what it always did.
    package nonisolated static func withInstructions(_ instructions: String, _ preamble: String?) -> String? {
        let text = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return preamble }
        let block = "<agent_instructions>\n\(text)\n</agent_instructions>"
        guard let preamble, !preamble.isEmpty else { return block }
        return preamble + "\n\n" + block
    }

    /// `preamble` with the word list instruction and the chat widget rule after it. Only a chat session gets them, not a job or an automation.
    package nonisolated static func withWordList(_ preamble: String?) -> String? {
        let added = WordListAgent.instructions + "\n\n" + ChatWidgetAgent.rule
        guard let preamble, !preamble.isEmpty else { return added }
        return preamble + "\n\n" + added
    }

    /// Builds the memory notes for a new agent session. A test replaces it to make the build slow.
    /// It runs off the main actor, so a replacement must not touch main-actor state.
    package nonisolated(unsafe) static var preambleBuilder: @Sendable (URL, String) -> String? = { workspace, firstMessage in
        guard let store = EntityMemoryStore.openStore else { return nil }
        return MemoryPreamble.buildOffMain(store: store, workspace: workspace, firstMessage: firstMessage, settings: MemoryPreamble.settings)
    }

    /// Builds the per-turn recalled memory block for a user turn (async, used for remote clients).
    package static var autoRecallBuilder: (String, String?) async -> String? = { query, preamble in
        await MemoryPreamble.buildAutoRecall(query: query, store: EntityMemoryStore.shared, excludingPreamble: preamble)
    }

    /// Synchronous per-turn recalled memory builder for Mac turns and steered messages. It runs off the main actor.
    package nonisolated(unsafe) static var autoRecallBuilderSync: @Sendable (String, String?) -> String? = { query, preamble in
        guard let store = EntityMemoryStore.openStore else { return nil }
        return MemoryPreamble.autoRecallOffMain(query: query, store: store, excludingPreamble: preamble, settings: MemoryPreamble.settings)
    }

    /// Starts the turn. With `laterPreamble` or `autoRecallQuery`, the turn is marked running at once and the notes are built and the
    /// memories recalled off the main actor, so the message that started it stays on screen and a caller waiting on this actor (the
    /// phone's ack) is not held up by the disk reads. The agent starts when they are done, unless a stop came first.
    /// When `autoRecallQuery` is set, relevant memory claims are recalled and prepended to `turn.prompt` before launch.
    private func run(_ turn: ACPTurn, laterPreamble: (@Sendable () -> String?)? = nil, autoRecallQuery: String? = nil) {
        lastTurn = turn
        runtimeOffer = nil
        signInOptions = []
        state = .running
        activity = "Thinking"
        runStartedAt = Date()
        lastRunDuration = nil
        let id = UUID()
        turnID = id
        if laterPreamble != nil || autoRecallQuery != nil {
            let launching = Task { [weak self] in
                defer { Self.launches[id] = nil }
                guard let self, self.turnID == id else { return }
                let existing = turn.preamble
                let (preamble, recalled) = await Task.detached(priority: .userInitiated) { () -> (String?, String?) in
                    let built = laterPreamble?()
                    let recalled = autoRecallQuery.flatMap { Self.autoRecallBuilderSync($0, laterPreamble == nil ? existing : built) }
                    return (built, recalled)
                }.value
                guard self.turnID == id else { return }
                var turn = turn
                if laterPreamble != nil { turn.preamble = preamble }
                if let recalled { turn.prompt = MemoryPreamble.injectAutoRecall(recalled, into: turn.prompt) }
                self.launch(turn, id: id)
            }
            Self.launches[id] = launching
            return
        }
        launch(turn, id: id)
    }

    /// The turns of every session that are building notes and recalling memories before they start, for a test to wait on.
    private static var launches: [UUID: Task<Void, Never>] = [:]

    /// Waits until no turn is still in the memory work: each has launched, or a stop ended it.
    package static func finishLaunching() async {
        while true {
            if let task = launches.values.first { await task.value; continue }
            if startingRunners > 0 { await Task.yield(); continue }
            return
        }
    }

    /// Turns whose agent task is created but has not yet begun its first step, so a test can wait until the runner has been called.
    private static var startingRunners = 0

    private func launch(_ turn: ACPTurn, id: UUID) {
        lastTurn = turn
        if let turnRunner {
            Self.startingRunners += 1
            Task { [weak self] in
                Self.startingRunners -= 1
                await turnRunner(turn) { event in self?.handle(event, turn: id) }
            }
            return
        }
        if agent.id == "cursor", Config.load().config.integrations.shareMCPSignIns { MCPAuthSharing.prepare(workspace: turn.workspace) }
        let backend = acp?.agent == agent ? acp! : makeBackend()
        Self.startingRunners += 1
        Task { [weak self] in
            Self.startingRunners -= 1
            await backend.runTurn(turn) { event in self?.handle(event, turn: id) }
        }
    }

    package func removeQueued(_ id: UUID) {
        if let automation = queue.first(where: { $0.id == id })?.automation { onAutomation?(automation, .cancelled("Removed from the queue.")) }
        queue.removeAll { $0.id == id }
    }

    /// Hands queued messages back to the Mac's draft (`takeRestoredDraft`), so nothing is lost. Messages that came
    /// from another client go back to it as a failure instead: they are not the Mac user's draft.
    /// Queued Mac messages that were cancelled before they started, for the draft to take back.
    package struct RestoredDraft: Equatable {
        package init(text: String, attachments: [URL], reply: Reply? = nil, selection: FrontSelection? = nil) {
            self.text = text
            self.attachments = attachments
            self.reply = reply
            self.selection = selection
        }

        package var text: String
        package var attachments: [URL]
        package var reply: Reply?
        package var selection: FrontSelection?
    }

    package private(set) var restoredDraft: RestoredDraft?

    /// The messages `stop` or a failed start handed back, once.
    package func takeRestoredDraft() -> RestoredDraft? {
        defer { restoredDraft = nil }
        return restoredDraft
    }

    private func restoreQueue(reason: String = "Cancelled on the Mac before it started.") {
        for message in queue { if let origin = message.origin { onTurn?(origin, .failed(reason)) } }
        queue.removeAll { $0.origin != nil }
        for message in queue { if let id = message.automation { onAutomation?(id, .cancelled(reason)) } }
        queue.removeAll { $0.automation != nil }
        // A notice turn has no text for the draft. The notice stays pending and goes with the next turn.
        queue.removeAll { $0.notice }
        guard !queue.isEmpty else { return }
        // Sending never joins messages: each queued message, a handed-over one too, goes out on its own. Only this draft joins their text,
        // so the words the user said come back in the input box and are not lost.
        let text = queue.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let earlier = restoredDraft
        restoredDraft = RestoredDraft(text: [earlier?.text, text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n"),
                                      attachments: (earlier?.attachments ?? []) + queue.flatMap(\.attachments),
                                      reply: earlier?.reply ?? queue.compactMap(\.reply).first,
                                      selection: earlier?.selection ?? queue.compactMap(\.selection).first)
        queue = []
        publish(.chatState, id: "draft")
    }

    /// True when the running turn takes a message typed now: the agent advertised steering.
    private var canSteer: Bool {
        if turnRunner != nil { return steerRunner != nil }
        return acp?.canSteer == true
    }

    /// True while queued messages wait for the user to answer an approval or a form. The agent would hold a steered message
    /// until then, and an interrupting one would cancel the card, so ironpet sends it after the answer.
    package var queueWaitsForAnswer: Bool {
        isRunning && canSteer && !steerFailed && (!approvals.isEmpty || !forms.isEmpty) && queue.contains { $0.steerable }
    }

    /// A steered message joins the running turn, which cannot change model mid-turn. A typed one that wants another model waits for
    /// the turn's end. A spoken one joins at once and runs on the model of the turn, not the voice model.
    private func steersOnRunningModel(_ message: QueuedMessage) -> Bool {
        message.isSpokenTurn || turnModel(spoken: false) == lastTurn?.model
    }

    /// Hands the oldest steerable queued message to the running turn, then the next, in order. Does nothing for an agent that
    /// did not advertise steering, or while an approval or form is open. The row becomes a normal sent message once the agent has it.
    private func steerNext() {
        guard !steering, isRunning, canSteer, !steerFailed, approvals.isEmpty, forms.isEmpty,
              let message = queue.first(where: { $0.steerable && steersOnRunningModel($0) }) else { return }
        steering = true
        steeringClientID = message.clientID
        let generation = stops
        queue.removeAll { $0.id == message.id }
        let steerBase = steerTurn(message)
        let recallQuery = message.automation == nil ? Self.displayText(message) : nil
        if recallQuery != nil { MemoryPreamble.refreshSettings() }
        let steerID = UUID()
        Self.launches[steerID] = Task { [weak self] in
            var turn = steerBase
            if let recallQuery {
                let recalled = await Task.detached(priority: .userInitiated) { Self.autoRecallBuilderSync(recallQuery, nil) }.value
                if let recalled { turn.prompt = MemoryPreamble.injectAutoRecall(recalled, into: turn.prompt) }
            }
            // Only the memory work is tracked for a test. The steer call below may take as long as the agent does.
            Self.launches[steerID] = nil
            let outcome: ACPBackend.SteerOutcome
            if self?.stops != generation {
                // Stop came during the memory lookup. The message goes back to the draft, not to the agent.
                outcome = .notRunning
            } else if let run = self?.steerRunner { outcome = await run(turn) } else { outcome = await self?.acp?.steer(turn) ?? .notRunning }
            self?.steered(message, outcome: outcome, generation: generation)
        }
    }

    private static func displayText(_ message: QueuedMessage) -> String {
        message.text.isEmpty ? (message.origin == nil ? "Help me with what's on my screen." : "Help me with the attached file.") : message.text
    }

    private func steerTurn(_ message: QueuedMessage) -> ACPTurn {
        let prompt = Self.displayText(message)
        let sent = MetaTag.escape(Self.outgoingPrompt(text: prompt, reply: message.reply, selection: message.selection, handover: message.handover))
        let text = ReplySpeech.prompt(sent, on: message.origin == nil && message.automation == nil && replySpoken(afterSpokenMessage: message.spoken, handover: message.handover != nil))
        return ACPTurn(prompt: text,
                       preamble: nil, workspace: workspace ?? Self.scratchWorkspace,
                       resume: agentSessionID, model: lastTurn?.model,
                       images: message.attachments.filter(FolderFileIntake.isImageFile), files: message.attachments.filter { !FolderFileIntake.isImageFile($0) })
    }

    private func steered(_ message: QueuedMessage, outcome: ACPBackend.SteerOutcome, generation: Int) {
        steering = false
        steeringClientID = nil
        switch outcome {
        case .delivered:
            let origin = message.origin?.client ?? (message.spoken ? Self.voiceOrigin : nil)
            if isRunning, case .assistant = items.last?.kind { splitReply = items.last?.id }
            // The user's own message may have stopped the speech (speaking over it, a new voice note). That stop belongs to the message,
            // so the rest of the turn is read again. A message from another client never touched this Mac's speech, so an Esc or a stop
            // on the speaker bar before it arrived still holds.
            if message.origin == nil { turnSpeechStops = speech.stopCount }
            // A message that is read aloud turns the reading on for a turn that was not. Text before it was never queued, so only
            // text after it is read.
            if isRunning, !turnSpeaks, turnOrigin == nil, automationRun == nil, message.origin == nil, message.automation == nil,
               replySpoken(afterSpokenMessage: message.spoken, handover: message.handover != nil) {
                turnSpeaks = true
            }
            items += message.attachments.enumerated().map { index, file in
                Item(id: message.fileItemIDs.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? UUID(), kind: .screenshot(file.path), origin: origin,
                     sender: message.origin?.sender)
            }
            let prompt = Self.displayText(message)
            var user = Item(id: message.id, kind: .user(prompt), origin: origin, reply: message.reply, selection: message.selection, sender: message.origin?.sender,
                            handover: message.handover)
            user.answeredBy = answeringModelName(lastTurn?.model)
            items.append(user)
            markHandedOver(message.clientID)
            if let sender = message.origin, stops != generation {
                // Stop came while the message was on its way. Nothing is left to report the turn's end to this sender.
                onTurn?(sender, .failed("Stopped on the Mac."))
            } else if let sender = message.origin {
                if turnOrigin == nil { turnOrigin = sender } else if turnOrigin != sender, !steeredOrigins.contains(sender) { steeredOrigins.append(sender) }
                if turnOrigin == sender { onTurn?(sender, .started) }
            }
            if isRunning { activity = "Thinking" }
        case .notRunning, .failed:
            if case .failed(let reason) = outcome { steerFailed = true; ChatLog.note("steering failed: \(reason)\(message.clientID.map { " (message \($0.prefix(8)))" } ?? "")") }
            queue.insert(message, at: 0)
            if stops != generation {
                restoreQueue()
            } else if !isRunning {
                // The turn ended while the message was on its way. Its end found a queue without it.
                sendNextQueued()
            }
        }
        // A message that found no running turn waits for the turn's end, so only a delivery moves on to the next one.
        if case .delivered = outcome { steerNext() }
    }

    /// Sends the oldest queued message through the normal path.
    private func sendNextQueued() {
        guard let next = queue.first else { return }
        if start(prompt: next.text, shots: next.attachments, from: next.origin, reply: next.reply, selection: next.selection,
                 automation: next.automation, silent: next.notice, spoken: next.spoken,
                 readAloudBySender: next.readAloudBySender, voiceInput: next.voiceInput, clientID: next.clientID,
                 handover: next.handover, itemID: next.id, fileItemIDs: next.fileItemIDs) {
            queue.removeFirst()
        } else {
            restoreQueue()
        }
    }

    package enum Submitted: Equatable {
        case sent, queued
        /// The client id was already queued or handed to the agent, so nothing was added. `waiting` is true while the first copy still queues.
        case duplicate(waiting: Bool)
    }

    /// The ids, lower case, of the messages this process handed to the agent, oldest first. A client that sends a message again (a retry
    /// after a lost answer, a second stream of the same voice message) must not run it twice, however long after.
    private var handedOver: [String] = []
    private static let handedOverCapacity = 512
    /// The id of the message whose steer is in flight. It left the queue and is not handed over yet.
    private var steeringClientID: String?

    /// Records `id` as handed to the agent. Only a turn that starts or a steer that returns `.delivered` calls it, so a message that
    /// never reached the agent can still be sent again.
    private func markHandedOver(_ id: String?) {
        guard let id = id?.lowercased(), !handedOver.contains(id) else { return }
        handedOver.append(id)
        if handedOver.count > Self.handedOverCapacity { handedOver.removeFirst() }
    }

    /// A message from another client (Telegram, a remote app). It goes into the chat that is open now, the same way typed
    /// text does, and never changes the chat's thread or folder. A busy agent queues it with the Mac's own queue until the
    /// turn ends. `files` are shown and sent like Mac attachments, without touching the draft the user may be composing.
    /// `onTurn` tells the sender how the turn goes.
    /// With `readAloud`, the sender reads the reply aloud: the turn tells the agent to keep it brief and `onReplyPiece` hands each
    /// sentence of the reply to the sender.
    @discardableResult
    package func submit(_ text: String, from origin: ChatOrigin, files: [URL] = [], reply: Reply? = nil, readAloud: Bool = false,
                        voiceInput: Bool = false, clientID: String? = nil) -> Submitted {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !files.isEmpty else { return .sent }
        guard isLocalThread else {
            onTurn?(origin, .failed("This chat runs on another device."))
            return .sent
        }
        let id = clientID?.lowercased()
        if let id {
            let waiting = queue.contains { $0.clientID == id } || steeringClientID == id
            if waiting || handedOver.contains(id) {
                ChatLog.note("dropped a repeat of message \(id.prefix(8))")
                return .duplicate(waiting: waiting)
            }
        }
        onMoved?(.userSent)
        guard !isRunning else {
            queue.append(QueuedMessage(text: prompt, attachments: files, origin: origin, reply: reply, readAloudBySender: readAloud, voiceInput: voiceInput,
                                       clientID: id))
            onTurn?(origin, .queued)
            steerNext()
            return .queued
        }
        start(prompt: prompt, shots: files, from: origin, reply: reply, readAloudBySender: readAloud, voiceInput: voiceInput, clientID: id)
        return .sent
    }

    /// A prompt from an automation. It goes into the chat that is open now, in the current thread and folder, and
    /// waits in the queue behind a running turn. The user's draft and attachments stay as they are. Without a folder
    /// it uses the no-project folder instead of asking. Returns false when this automation's earlier message is still
    /// queued or running, or the message could not start.
    @discardableResult
    package func submitFromAutomation(_ text: String, automation: String) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !hasAutomationRun(automation), isLocalThread else { return false }
        guard !isRunning else {
            queue.append(QueuedMessage(text: prompt, attachments: [], automation: automation))
            return true
        }
        return start(prompt: prompt, shots: [], automation: automation)
    }

    /// Posts a system notice into the chat. It is a message with metadata, never a user message. `text` goes to the agent
    /// with the next turn, once, in an `<ironpet-meta>` block. A non-nil `title` also shows one line in the transcript, with
    /// `text` shown when expanded. With no title the notice draws nothing. A newer unsent notice with the same `kind`
    /// replaces the older one. `triggersTurn` starts a turn on the notice, behind the running turn if there is one.
    package func postSystemNotice(kind: String, text: String, title: String?, triggersTurn: Bool) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        // A thread of another device is never saved or run here, so a notice put in it would show in that device's chat and be lost.
        // It waits for the next thread of this Mac instead, replacing an earlier one of its kind as it would in the chat.
        guard isLocalThread else {
            heldNotices.removeAll { $0.kind == kind }
            heldNotices.append((kind, text, title, triggersTurn))
            ChatLog.note("\(kind) notice held: thread \(threadID ?? "none") runs on another device")
            return
        }
        items.removeAll { $0.metaSent != true && $0.meta?.contains { $0.source == kind } == true }
        let visible = title.map { $0.components(separatedBy: .newlines).joined(separator: " ") + "\n\n" + body } ?? ""
        items.append(Item(kind: .notice(visible), origin: nil, meta: [ItemMeta(source: kind, text: body)]))
        guard triggersTurn else { return }
        if isRunning {
            if !queue.contains(where: \.notice) { queue.append(QueuedMessage(text: "", attachments: [], notice: true)) }
        } else {
            start(prompt: "", shots: [], silent: true)
        }
    }

    private func postHeldNotices() {
        guard isLocalThread, !heldNotices.isEmpty else { return }
        let held = heldNotices
        heldNotices = []
        for notice in held { postSystemNotice(kind: notice.kind, text: notice.text, title: notice.title, triggersTurn: notice.triggersTurn) }
    }

    /// True while a message from this automation is queued or its turn is running.
    package func hasAutomationRun(_ id: String) -> Bool {
        automationRun == id || queue.contains { $0.automation == id }
    }

    /// Tells the automation how its turn ended. Called before the next queued message starts.
    private func finishAutomationTurn(error: String?, noChange: Bool = false) {
        guard let id = automationRun else { return }
        automationRun = nil
        if error == nil, !noChange, let answer = lastAnswer() { onAutomationAnswer?(id, answer) }
        onAutomation?(id, error.map { .failed($0) } ?? (noChange ? .noChange : .finished))
    }

    /// Removes an automation's whole turn from the transcript when its final reply is exactly its `quiet` text. Tool
    /// calls do not matter, since a check runs tools before it finds nothing to report. The turn stays when the agent
    /// wrote any other text, asked for an approval or a form. A message the user typed waits in the queue, so it is never in the removed range. Returns true when it removed the turn.
    private func hideQuietTurn() -> Bool {
        guard let id = automationRun, let replies = quietReply(id), !replies.isEmpty,
              !turnAskedApproval,
              let start = items.lastIndex(where: { if case .user = $0.kind { return true } else { return false } }),
              items[start].origin == Self.automationOrigin,
              let quiet = lastAnswer()?.trimmingCharacters(in: .whitespacesAndNewlines), replies.contains(quiet) else { return false }
        let rest = items[(start + 1)...]
        let onlyQuiet = rest.allSatisfy { item in
            switch item.kind {
            case .tool: return true
            case .assistant(let text):
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty || t == quiet
            default: return false
            }
        }
        guard onlyQuiet else { return false }
        items.removeSubrange(start...)
        return true
    }

    package func hasPendingApproval(_ id: UUID) -> Bool { approvals.contains { $0.id == id } }

    /// Messages waiting for the agent, not counting automations'.
    package var userQueueCount: Int { queue.filter { $0.automation == nil && !$0.notice }.count }

    /// Forgets a sender's queued messages and the answer it was waiting for.
    package func cancel(from origin: ChatOrigin) {
        queue.removeAll { $0.origin == origin }
        if turnOrigin == origin { turnOrigin = nil }
    }

    /// Tells the sender how its turn ended. Called before the next queued message starts, which replaces `turnOrigin`.
    private func finishTurn(error: String?, noChange: Bool = false) {
        finishAutomationTurn(error: error, noChange: noChange)
        let origins = ([turnOrigin].compactMap { $0 }) + steeredOrigins
        turnOrigin = nil
        steeredOrigins = []
        steerFailed = false
        let answer = error == nil ? lastAnswer() : nil
        if turnReadAloudBySender, error == nil, let origin = origins.first { onReplyPiece?(origin, nil) }
        turnReadAloudBySender = false
        for origin in origins {
            if let error { onTurn?(origin, .failed(error)) } else { onTurn?(origin, .finished(answer)) }
        }
    }

    /// The last assistant message after the newest user message.
    private func lastAnswer() -> String? {
        guard let item = lastAnswerItem(), case .assistant(let text) = item.kind else { return nil }
        return text
    }

    private func lastAnswerItem() -> Item? {
        guard let start = items.lastIndex(where: { if case .user = $0.kind { return true } else { return false } }) else { return nil }
        let answer = items[start...].last { item in
            if case .assistant(let text) = item.kind { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        // A reply that kept growing above a steered message is the answer when nothing came after that message.
        if answer == nil, let id = splitReply, let item = items.first(where: { $0.id == id }),
           case .assistant(let text) = item.kind, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return item }
        return answer
    }

    private func makeBackend() -> ACPBackend {
        if acp != nil { ChatLog.note("agent backend replaced: \(agent.id), thread \(threadID ?? "none") kept") }
        acp?.shutdown()
        // A new process knows nothing of the old one's tasks. It reports the ones it still runs, which reopens their rows.
        endStaleBackground()
        let backend = ACPBackend(agent: agent, spawner: spawner)
        backend.usageFeature = .chat
        backend.onPermission = { [weak self] call, respond in self?.handlePermission(call, respond: respond) }
        backend.onElicitation = { [weak self] form, respond in self?.handleElicitation(form, respond: respond) }
        backend.onBackground = { [weak self] event in self?.handleBackground(event) }
        backend.onPromptSent = { [weak self] in self?.steerNext() }
        backend.onUnexpectedExit = { [weak self] in
            // An idle agent that exits is simply started again by the next message. Only a process that dies in a turn is a crash.
            guard let self, self.isRunning else { return }
            self.onAgentCrash?()
        }
        backend.onModes = { [weak self] current, modes in self?.receiveModes(current: current, modes: modes) }
        backend.preferredMode = pickedMode
        agentModes = []
        agentMode = nil
        acp = backend
        return backend
    }

    private func shutdownAgent() {
        acp?.shutdown()
        acp = nil
    }

    /// For the test endpoints: which process and session the chat is using.
    package var processID: Int32? { acp?.processID }
    package var sessionID: String? { acp?.sessionID ?? agentSessionID }
    package var activeModel: String? { acp?.activeModel }

    package func stop() {
        stops += 1
        rollover = nil
        steerFailed = false
        let steered = steeredOrigins
        steeredOrigins = []
        for origin in steered { onTurn?(origin, .failed("Stopped on the Mac.")) }
        restoreQueue()
        speech.stop()
        turnSpeaks = false
        turnID = nil
        onSpokenTurnEnded?(true)
        acp?.cancel()
        for approval in approvals {
            approval.respond(.deny("Stopped in ironpet"))
            onApprovalResolved?(approval.id)
            if let origin = turnOrigin { onTurn?(origin, .approvalDecided(id: approval.id, outcome: .ended)) }
        }
        approvals = []
        cancelForms()
        activity = nil
        runStartedAt = nil
        if state == .running { state = .idle }
        if let id = automationRun {
            automationRun = nil
            onAutomation?(id, .cancelled("Stopped on the Mac."))
        }
        if let origin = turnOrigin {
            turnOrigin = nil
            onTurn?(origin, .failed("Stopped on the Mac."))
        }
    }

    /// The agent's process ended while a turn ran. The supervisor restarts it with a delay.
    package var onAgentCrash: (() -> Void)?

    /// Stops the agent's process and leaves the chat as it is. The next message starts a new one.
    package func stopAgentProcess() {
        shutdownAgent()
    }

    /// Stops the agent process for good, e.g. when the app quits.
    package func shutdown() {
        stop()
        shutdownAgent()
    }

    package func decide(_ approval: Approval, allow: Bool) {
        decide(id: approval.id, allow: allow)
    }

    /// Allow or deny from a client that has no option buttons (Telegram, the phone): the agent's once-only option of that kind, or
    /// its first one of that kind.
    package func decide(id: UUID, allow: Bool) {
        guard let current = approvals.first(where: { $0.id == id }) else { return }
        let prefix = allow ? "allow" : "reject"
        let option = current.options.first { $0.kind == prefix + "_once" } ?? current.options.first { $0.kind.hasPrefix(prefix) }
        finish(current, option.map(ApprovalDecision.choose) ?? (allow ? .allow : .deny()), allowed: allow)
    }

    /// The user chose one of the options the agent offered.
    package func decide(id: UUID, optionID: String) {
        guard let current = approvals.first(where: { $0.id == id }), let option = current.options.first(where: { $0.id == optionID }) else { return }
        finish(current, .choose(option), allowed: option.allows)
    }

    private func finish(_ current: Approval, _ decision: ApprovalDecision, allowed: Bool) {
        approvals.removeAll { $0.id == current.id }
        current.respond(decision)
        onApprovalResolved?(current.id)
        if let origin = turnOrigin { onTurn?(origin, .approvalDecided(id: current.id, outcome: allowed ? .allowed : .denied)) }
        steerNext()
        if rolloverWaiting { rolloverIfDue() }
    }

    /// Shows the agent's `elicitation/create` form as a card. The reply goes out when the user submits or skips.
    package func handleElicitation(_ form: ElicitationForm, respond: @escaping (ElicitationReply) -> Void) {
        if rollover != nil { return respond(.cancel) }
        let pending = PendingForm(form: form, respond: respond)
        forms.append(pending)
        if !isVisible {
            onFormNeeded?("\(agentDisplayName) has a question for you", String(form.message.prefix(240)))
        }
    }

    package func setAnswer(form id: UUID, field: String, _ value: ElicitationValue?) {
        guard let index = forms.firstIndex(where: { $0.id == id }) else { return }
        forms[index].answers[field] = value
    }

    package func submitForm(_ id: UUID) {
        guard let pending = forms.first(where: { $0.id == id }), pending.form.canSubmit(pending.answers) else { return }
        finishForm(pending, reply: .accept(pending.form.content(pending.answers)),
                   record: ElicitationRecord(message: pending.form.message, skipped: false, lines: pending.form.lines(pending.answers)))
    }

    package func skipForm(_ id: UUID) {
        guard let pending = forms.first(where: { $0.id == id }) else { return }
        finishForm(pending, reply: .decline, record: ElicitationRecord(message: pending.form.message, skipped: true, lines: []))
    }

    private func finishForm(_ pending: PendingForm, reply: ElicitationReply, record: ElicitationRecord) {
        forms.removeAll { $0.id == pending.id }
        items.append(Item(kind: .form(record)))
        pending.respond(reply)
        steerNext()
        if rolloverWaiting { rolloverIfDue() }
    }

    /// The turn stopped or ended with forms open. The agent aborts the tool call that asked.
    private func cancelForms() {
        let open = forms
        forms = []
        open.forEach { $0.respond(.cancel) }
    }

    /// Shows the agent's `session/request_permission` as a card with the options the agent offered. ironpet never answers one
    /// itself and never drops one: the agent's mode decides what it asks, and every request that arrives waits for the user.
    package func handlePermission(_ call: ACPToolCall, respond: @escaping (ApprovalDecision) -> Void) {
        if rollover != nil { return respond(.deny("IronPet is writing a session summary and needs no tools")) }
        // `apps_call` and the Mac Calendar and Reminders tools ask inside the tool, on a card that names it. A card for the agent's request would be a second one.
        if ApprovalRules.asksInsideTool(call) {
            let once = call.permissionOptions.first { $0.kind == "allow_once" }
            return respond(once.map(ApprovalDecision.choose) ?? .allow)
        }
        let card = ApprovalRules.card(for: call)
        ask(title: card.title, detail: card.detail, options: call.permissionOptions, respond: respond)
    }

    package func retryAfterFix() {
        guard let turn = lastTurn, !isRunning, isLocalThread else { return }
        items.removeAll { if case .error = $0.kind { return true } else { return false } }
        run(turn)
    }

    /// Shows the download offer for `name`, as when an adapter finds no runtime.
    package func offerRuntime(for name: String) { runtimeOffer = name }

    /// The setups the Install button runs. Tests replace them.
    package var claudeSetup: ClaudeAgentSetup = .shared
    package var builtinSetup: BuiltinAgentSetup = .shared

    /// The user allowed the one-time runtime download (Node.js on Windows, Bun elsewhere).
    package func installRuntime() {
        guard runtimeOffer != nil, !installingRuntime else { return }
        installingRuntime = true
        Task {
            defer { installingRuntime = false }
            if agent.builtin {
                // The offer stays after a failure, so Install works again, and the chat shows the reason.
                if await builtinSetup.install() {
                    runtimeOffer = nil
                    retryAfterFix()
                } else if case .failed(let why) = builtinSetup.state {
                    reportInstallFailure(why)
                }
                return
            }
            if agent.id == ClaudeAgent.id {
                if await claudeSetup.install() {
                    runtimeOffer = nil
                    retryAfterFix()
                } else if case .failed(let why) = claudeSetup.state {
                    reportInstallFailure(why)
                }
                return
            }
            do {
                try await DownloadedRuntime.install(spawner: spawner)
                runtimeOffer = nil
                retryAfterFix()
            } catch {
                runtimeOffer = nil
                items.append(Item(kind: .error(error.localizedDescription)))
                state = .failed
                saveThread()
            }
        }
    }

    private func reportInstallFailure(_ why: String) {
        NSLog("ironpet: installing the runtime for \(agent.name) failed: \(why)")
        items.append(Item(kind: .error(why)))
    }

    package func declineRuntime() {
        runtimeOffer = nil
        if agent.builtin {
            BuiltinAgentSetup.shared.dismissFailure()
            items.append(Item(kind: .error("The built-in agent is not downloaded. Pick another agent, or send again to download it.")))
            state = .failed
            saveThread()
            return
        }
        if agent.id == ClaudeAgent.id {
            ClaudeAgentSetup.shared.dismissFailure()
            let message = ClaudeAgentSetup.shared.needsCLIInstall
                ? "Claude Code is not downloaded. Pick another agent, or send again to download it."
                : "Claude Code needs Node 22 or newer, or the Bun download. Install Node, then send again."
            items.append(Item(kind: .error(message)))
            state = .failed
            saveThread()
            return
        }
        items.append(Item(kind: .error("\(agent.name) needs Node 22 or newer, or the Bun download. Install Node, then send again.")))
        state = .failed
        saveThread()
    }

    package func signIn(_ method: AuthMethod, inTerminal: Bool = false) {
        if method.id == BuiltinAgent.chatGPTAuthMethodID {
            Task {
                if await ChatGPTAccount.shared.signIn() {
                    signInOptions = []
                    retryAfterFix()
                }
            }
            return
        }
        if !inTerminal, agent.id == ClaudeAgent.id, method.id == "claude-ai-login" {
            Task {
                if await ClaudeAgentSetup.shared.signIn() {
                    signInOptions = []
                    retryAfterFix()
                }
            }
            return
        }
        if method.type == "terminal" || inTerminal {
            if agent.id == ClaudeAgent.id, method.id == "claude-ai-login" {
                TerminalLauncher.openClaudeSignIn(spawner: spawner)
            } else {
                TerminalLauncher.open(agent: agent, method: method, spawner: spawner)
            }
            return
        }
        Task {
            do {
                try await acp?.authenticate(method)
                signInOptions = []
                retryAfterFix()
            } catch {
                items.append(Item(kind: .error("Sign-in failed: \(error.localizedDescription)")))
            }
        }
    }

    private static func presentTense(_ summary: String) -> String {
        let line = ChatToolSteps.singleLine(summary)
        for (past, present) in [("Ran ", "Running "), ("Edited ", "Editing "), ("Read ", "Reading "),
                                ("Deleted ", "Deleting "), ("Searched ", "Searching ")] where line.hasPrefix(past) {
            return present + line.dropFirst(past.count)
        }
        return line
    }

    /// A question from inside `apps_call`: the card names the app tool about to run, with IronPet's own options.
    package func askApp(title: String, detail: String, options: [PermissionOption], respond: @escaping (ApprovalDecision) -> Void) {
        ask(title: title, detail: detail, options: options, respond: respond)
    }

    private func ask(title: String, detail: String, options: [PermissionOption] = [], respond: @escaping (ApprovalDecision) -> Void) {
        let approval = Approval(title: title, detail: detail, options: options, responders: [respond])
        approvals.append(approval)
        turnAskedApproval = true
        if let origin = turnOrigin { onTurn?(origin, .approval(id: approval.id, title: approval.title, detail: approval.detail)) }
        if !isVisible { onApprovalNeeded?(approval) }
    }

    private func handle(_ event: AgentEvent, turn: UUID) {
        guard turn == turnID else { return }
        switch event {
        case .session(let id):
            // The agent started a fresh session because it could not resume the old one. The chat keeps its thread
            // and transcript; only the agent's own context starts over.
            if threadID == nil {
                threadID = id
                agentSessionID = id
            } else if let current = agentSessionID, current != id {
                ChatLog.note("agent session \(id) replaced unresumable \(current); chat thread and \(items.count) items kept")
            } else if agentSessionID == nil {
                // The first turn of the new session after a rollover.
                if let from = rolledFrom {
                    ChatLog.note("session rollover done: thread \(threadID ?? "none"), old session \(from.id) (\(from.bytes) bytes), new session \(id)")
                }
                rolledFrom = nil
                agentSessionID = id
                pendingHandoff = nil
            }
            // Saved now, not only when the turn ends, so quitting mid-run keeps the question.
            saveThread()
        case .models(_, let list):
            models = list
            try? ChatStateStore.shared?.saveCachedModels(list, for: agent.id)
            if let model, !list.isEmpty, !list.contains(where: { $0.id == model }) { self.model = nil }
            if let voiceModel, !list.isEmpty, !list.contains(where: { $0.id == voiceModel }) { self.voiceModel = nil }
        case .commands(let list):
            receiveCommands(list)
        case .toolUpdated, .subagentTool, .asyncTask:
            applyTranscript(event)
        case .needsSignIn(let methods):
            endTurn()
            signInOptions = methods
            items.append(Item(kind: .error("\(agent.name) needs you to sign in.")))
            state = .failed
            saveThread()
            let message = "\(agent.name) needs you to sign in on \(ThisMachine.phrase())."
            finishTurn(error: message)
            restoreQueue(reason: message)
            onSpokenTurnEnded?(true)
        case .needsRuntime:
            endTurn()
            // Not a failure: the chat waits for the user to allow the download.
            runtimeOffer = agent.name
            state = .idle
            finishTurn(error: "\(agent.name) needs a runtime download. Approve it on the Mac.")
            restoreQueue(reason: "\(agent.name) needs a runtime download. Approve it on the Mac.")
            onSpokenTurnEnded?(true)
        case .assistant, .toolStarted, .toolFinished:
            // A tool call ends the message before it, so its last sentence is read now, while the tool runs.
            if case .assistant = event { replyEndedByTool = false }
            if case .toolStarted = event {
                replyEndedByTool = true
                let tail = replyStream.finish()
                if replyCut {
                    // The message the user talked over ends here. Its tail stays unread, and the next message is read.
                    replyCut = false
                    turnSpeechStops = speech.stopCount
                } else {
                    speakPieces(tail)
                }
            }
            applyTranscript(event)
            // Each sentence is read as soon as it is complete, while the rest of the reply is still being written.
            if case .assistant(let text) = event, turnSpeaks || turnReadAloudBySender { speakPieces(replyStream.add(text)) }
        case .finished(let error):
            // Before `finishTurn` tells the sender the turn is over: a reply that came whole, at the end, is read too.
            if error == nil { speakPieces(replyStream.finish()) } else { replyStream = ReplySpeech.Stream() }
            endTurn()
            if let error { items.append(Item(kind: .error(error))) }
            state = error == nil ? .done : .failed
            let hidden = error == nil && hideQuietTurn()
            saveThread(immediately: true)
            if let threadID { onTurnEnded?(threadID) }
            // Before the queue moves on: the next message replaces the origin this turn belongs to.
            finishTurn(error: error, noChange: hidden)
            // A reply that was read aloud needs no "finished" bubble. Failures and unspoken turns still get one.
            if !isVisible, !hidden, error != nil || !turnSpoke {
                let name = agentDisplayName
                onAttention?(error == nil ? "\(name) finished your task" : "\(name)'s task failed")
            }
            turnSpeaks = false
            if error == nil, turnIsHandover, !isVisible, !turnSpoke, let card = DesktopHandoverReplyCard.text(reply: lastReplyText()) { onHandoverReply?(card) }
            if error == nil, turnSpoke { onMoved?(.replyRead(turnSpokenText.joined(separator: " "))) }
            if error == nil { sendNextQueued() } else { restoreQueue(reason: "The turn before it failed, so this message did not run.") }
            if error != nil || (!isRunning && queue.isEmpty) { onSpokenTurnEnded?(error != nil) }
            rolloverIfDue()
        }
    }

    /// The assistant text after the last message of the user.
    private func lastReplyText() -> String {
        var parts: [String] = []
        for item in items.reversed() {
            if case .user = item.kind { break }
            if case .assistant(let text) = item.kind { parts.insert(text, at: 0) }
        }
        return parts.joined(separator: " ")
    }

    /// Reads sentences of the running turn's reply. They play in order, behind the ones before them. The user's own stop, such as
    /// speaking over the reply, ends the reading for the rest of the turn.
    private func speakPieces(_ pieces: [String]) {
        guard !pieces.isEmpty else { return }
        if turnReadAloudBySender, let origin = turnOrigin {
            for piece in pieces { onReplyPiece?(origin, piece) }
        }
        guard turnSpeaks else { return }
        // The switch comes first: the quiet check starts polling the microphone list, which must not happen while off.
        guard speech.isEnabled(), speaksReplies(), !isQuiet(), speech.stopCount == turnSpeechStops else { return }
        let id = items.last { if case .assistant = $0.kind { true } else { false } }?.id ?? UUID()
        for piece in pieces {
            turnSpoke = true
            turnSpokenText.append(piece)
            try? speech.enqueue(piece, id: id)
        }
    }

    /// Updates that arrive after the turn ended, such as a background subagent's result. They join the transcript
    /// without a turn, so the chat stays idle and new messages start at once. An update that lands while the next
    /// turn is still connecting joins that turn's reply instead of being lost.
    package func handleBackground(_ event: AgentEvent) {
        switch event {
        case .assistant, .toolStarted, .toolUpdated, .toolFinished, .subagentTool, .asyncTask: applyTranscript(event)
        default: break
        }
    }

    /// A reply that stopped at the end of a sentence is finished. Text after a steered message then opens a new reply below it. A reply cut
    /// mid-sentence keeps growing above the message, so one sentence stays in one bubble.
    private static func endsSentence(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        if last.isNewline { return true }
        guard let end = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return ".!?".contains(end)
    }

    /// Text and tool items. Outside a running turn, text opens a new item instead of extending the last reply.
    private func applyTranscript(_ event: AgentEvent) {
        switch event {
        case .assistant(let text):
            if isRunning, activity != "Writing" { activity = "Writing" }
            // Text after a widget opens a new message: the widget's message keeps its text version.
            if case .assistant(let previous) = items.last?.kind, items.last?.widget == nil, isRunning || items.last?.id == backgroundReply {
                onlyLastItemEdited = true
                items[items.count - 1].kind = .assistant(previous + text)
            } else if isRunning, let id = splitReply, let index = items.firstIndex(where: { $0.id == id }),
                      items[index].widget == nil, case .assistant(let previous) = items[index].kind, !Self.endsSentence(previous) {
                items[index].kind = .assistant(previous + text)
            } else {
                let item = Item(kind: .assistant(text))
                backgroundReply = isRunning ? nil : item.id
                items.append(item)
            }
        case .toolStarted(let id, let summary, let name):
            if isRunning { activity = Self.presentTense(summary) }
            splitReply = nil
            // A tool of another device (`macbook_pro__files_read`) ran there. Every other tool runs on this Mac.
            let node = ThreadStore.localNode
            let ran = name.flatMap { Self.deviceRanNode?($0) } ?? node
            let ranName = name.flatMap { Self.deviceRanName?($0) }
            let item = Item(kind: .tool(summary, ok: nil), run: ToolRun(name: name, askedNode: node, askedAgent: ownerAgentID, ranNode: ran, ranName: ranName))
            toolBase[id] = summary
            toolItems[id] = item.id
            toolStarts[id] = backgroundClock()
            items.append(item)
        case .toolUpdated(let id, let summary):
            if let itemID = toolItems[id], let index = items.firstIndex(where: { $0.id == itemID }),
               case .tool(_, let ok) = items[index].kind {
                toolBase[id] = summary
                items[index].kind = .tool(composedSummary(id), ok: ok)
            }
        case .subagentTool(let parent, let id, let summary, let ok):
            // A subagent's calls count on its own row. They never open an item, so the reply's text keeps one message.
            if isRunning, ok == nil { activity = Self.presentTense(summary) }
            var calls = subagentCalls[parent] ?? []
            if let index = calls.firstIndex(where: { $0.id == id }) { calls[index].ok = ok } else { calls.append((id, ok)) }
            subagentCalls[parent] = calls
            let now = backgroundClock()
            background.apply(subagentCall: id, parent: parent, summary: summary, ok: ok, title: toolBase[parent] ?? "Agent",
                             startedAt: toolStarts[parent] ?? now, steps: calls.count, now: now)
            if let itemID = toolItems[parent], let index = items.firstIndex(where: { $0.id == itemID }),
               case .tool(_, let parentOK) = items[index].kind {
                items[index].kind = .tool(composedSummary(parent), ok: parentOK)
            }
            if !isRunning { saveThread() }
        case .asyncTask(let update):
            applyAsyncTask(update)
        case .toolFinished(let id, let ok):
            background.finishAgent(id, ok: ok, result: nil, now: backgroundClock())
            if isRunning { activity = "Thinking" }
            if let itemID = toolItems[id], let index = items.firstIndex(where: { $0.id == itemID }),
               case .tool(let summary, _) = items[index].kind {
                items[index].kind = .tool(summary, ok: ok)
            }
            if !isRunning { saveThread() }
        default:
            break
        }
    }

    private func applyAsyncTask(_ update: AsyncTaskUpdate) {
        background.apply(update, now: backgroundClock())
        guard let item = background.item(update.id), item.kind != .workflow, let path = item.outputFile else { return }
        let id = update.id
        Task { [weak self] in
            guard let lines = await self?.outputTail(path) else { return }
            self?.background.setOutput(id, lines: lines)
        }
    }

    // MARK: Background work list

    /// The user opened the list. Failures that were waiting for them count as seen.
    package func openBackground() { background.setOpen(true, now: backgroundClock()) }

    /// The user closed the list. Rows that finished while it was open leave now.
    package func closeBackground() { background.setOpen(false, now: backgroundClock()) }

    /// Removes finished rows that have shown for ten seconds.
    package func pruneBackground() { background.prune(now: backgroundClock()) }

    private func scheduleBackgroundPrune() {
        backgroundPruneTask?.cancel()
        backgroundPruneTask = nil
        guard let due = background.nextRemoval else { return }
        let delay = max(0, due.timeIntervalSince(backgroundClock()))
        backgroundPruneTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.pruneBackground()
        }
    }

    /// Removes finished rows. Running and waiting ones stay.
    package func clearFinishedBackground() { background.clearFinished() }

    /// The chat resumed in a new process. Rows still running close as Ended, unless the process reports them again.
    package func endStaleBackground() { background.endStale(now: backgroundClock()) }

    /// Stops one row. A shell or workflow gets the agent's stop call and its row changes when the agent reports `stopped`. A job
    /// goes through the job service. An agent or a monitor cannot be stopped.
    package func stopBackground(_ id: String) {
        guard let item = background.item(id), item.stoppable else { return }
        switch item.kind {
        case .job: jobStopper?(String(id.dropFirst("job:".count)))
        case .shell, .workflow: if let asyncTaskStopper { asyncTaskStopper(id) } else { acp?.stopAsyncTask(id) }
        case .agent, .monitor: break
        }
    }

    /// Mirrors the Mac's job store into the list.
    package func syncJobs(_ jobs: [Job]) { background.sync(jobs: jobs, now: backgroundClock()) }

    /// A tool row's summary with its subagent's tool-call count, e.g. "Run research · 3 tool calls".
    private func composedSummary(_ id: String) -> String {
        let base = toolBase[id] ?? ""
        let count = subagentCalls[id]?.count ?? 0
        guard count > 0 else { return base }
        return "\(base) · \(count) tool call\(count == 1 ? "" : "s")"
    }

    // MARK: Session rollover

    /// Moves the thread to a fresh agent session when the agent's transcript file is over the limit and the chat is idle:
    /// no turn running, no approval or form open, no message queued. Called after each finished turn, at launch, and when
    /// an approval or form that held it back is answered. A busy chat is left alone and rechecked at its next idle moment.
    package func rolloverIfDue() {
        rolloverWaiting = false
        guard rollover == nil, let threadID, let workspace, let session = agentSessionID, !items.isEmpty,
              let bytes = sessionSize(agent.id, workspace.path, session), bytes > rolloverLimit() else { return }
        // Threads that belong to a job, an automation or voice mode have their own limits.
        if let saved = earlierThread(threadID), saved.automation != nil || saved.job != nil || saved.voice == true { return }
        guard !isRunning, approvals.isEmpty, forms.isEmpty, queue.isEmpty else {
            rolloverWaiting = true
            return
        }
        let id = UUID()
        rollover = id
        let before = state
        state = .running
        activity = "Starting a fresh session"
        runStartedAt = Date()
        let turn = ACPTurn(prompt: SessionHandoff.prompt, preamble: nil, workspace: workspace, resume: session, model: model, images: [], files: [])
        Task { [weak self] in
            guard let self else { return }
            let summary = await self.requestHandoff(turn)
            self.finishRollover(id, thread: threadID, old: session, bytes: bytes, summary: summary, stateBefore: before)
        }
    }

    /// Runs the summary request on the old session. Its events never reach the transcript. Nil when the turn failed or timed out.
    private func requestHandoff(_ turn: ACPTurn) async -> String? {
        let collector = HandoffCollector()
        let timeout = handoffTimeout
        let backend: ACPBackend? = turnRunner == nil ? (acp?.agent == agent ? acp : makeBackend()) : nil
        return await withCheckedContinuation { continuation in
            collector.wait(timeout: timeout, continuation)
            Task { @MainActor in
                if let turnRunner = self.turnRunner {
                    await turnRunner(turn) { collector.receive($0) }
                } else {
                    await backend?.runTurn(turn) { collector.receive($0) }
                }
            }
        }
    }

    private func finishRollover(_ id: UUID, thread: String, old: String, bytes: Int64, summary: String?, stateBefore: State) {
        // The user stopped the chat, or left the thread, while the summary was being written.
        guard rollover == id, threadID == thread else { return }
        rollover = nil
        state = stateBefore == .running ? .idle : stateBefore
        activity = nil
        runStartedAt = nil
        let fromAgent = SessionHandoff.clean(summary)
        pendingHandoff = SessionHandoff.compose(summary: fromAgent ?? SessionHandoff.fallbackSummary(items: items), items: items)
        previousSessions.append(old)
        agentSessionID = nil
        rolledFrom = (old, bytes)
        items.append(Item(kind: .notice(SessionHandoff.systemLine)))
        shutdownAgent()
        ChatLog.note("session rollover: thread \(thread) left session \(old) (\(bytes) bytes), summary from \(fromAgent == nil ? "chat messages" : "the agent"); the next message starts the new session")
        saveThread()
        pruneOldSessions()
        sendNextQueued()
    }

    /// Deletes transcripts of earlier sessions that are past `chat.sessionRetentionDays`. It only touches ids that threads
    /// recorded as left behind, never a session any thread still runs on.
    package func pruneOldSessions() {
        AgentTranscript.pruneInBackground(alsoActive: agentSessionID.map { Set([$0]) } ?? [])
    }

    private func endTurn() {
        turnID = nil
        activity = nil
        lastRunDuration = runStartedAt.map { Date().timeIntervalSince($0) }
        runStartedAt = nil
        for approval in approvals {
            approval.respond(.deny("The run ended"))
            onApprovalResolved?(approval.id)
            if let origin = turnOrigin { onTurn?(origin, .approvalDecided(id: approval.id, outcome: .ended)) }
        }
        approvals = []
        cancelForms()
    }
}
