import Foundation
import enum IronPetKit.SharedSymbols
import struct IronPetKit.SyncedImage

/// Who sent a chat message when it was not typed on the Mac. The chat tells the sender how its turn goes (`ChatAPI.onTurn`),
/// so a client only hears about its own messages.
package struct ChatOrigin: Codable, Equatable, Hashable {
    package init(client: String, ref: String, device: String? = nil, sender: ChatSender? = nil) {
        self.client = client
        self.ref = ref
        self.device = device
        self.sender = sender
    }

    /// The kind of client: `telegram`, `ios`.
    package var client: String
    /// The client's own id for the conversation, such as a Telegram chat id or a device id.
    package var ref: String
    /// The paired device the message came from, the id of its `ClientSession.deviceID`. Nil for clients that are not a device, such as
    /// Telegram, and for the Mac's own input box. "My screen" in this turn means this device's screen.
    package var device: String?
    /// The paired device's kind and name, for the message the chat shows. Nil for a client that is not a paired device.
    package var sender: ChatSender?

    package static let telegramClient = "telegram"
    /// Messages an automation sent into the chat.
    package static let automationClient = "automation"
    /// A prompt or follow-up that a background job ran.
    package static let jobClient = "job"
    /// Something the user said in voice mode on the Mac.
    package static let voiceClient = "voice"
    /// Something the user sent from the iPhone app or the desktop app.
    package static let iosClient = "ios"
    /// Something the user sent from another Mac paired with this one (sync step 4).
    package static let macClient = "mac"
    /// A question the desktop agent asked the chat (`ask_main_agent`).
    package static let desktopClient = "desktop"
    /// A prompt a button on a dashboard sent. `ref` is the dashboard's id.
    package static let dashboardClient = "dashboard"

    /// The badge under a message that came from the iPhone, the desktop app or another Mac. Nil for any other client. `sender` names
    /// the device. A desktop app message has client `ios` and sender kind `windows`, so it shows the device name and a computer symbol.
    package static func badge(for client: String?, sender: ChatSender? = nil) -> (label: String, help: String, symbol: String)? {
        switch client {
        case iosClient:
            if let sender, sender.kind == ChatSender.windows {
                let name = sender.name.isEmpty ? "Computer" : sender.name
                return (name, "Sent from \(sender.name.isEmpty ? "a computer" : sender.name)", SharedSymbols.sourceComputer)
            }
            let name = sender?.name ?? "iPhone"
            return ("iPhone", "Sent from \(name)", SharedSymbols.sourceIPhone)
        case macClient:
            let name = sender?.name ?? "another Mac"
            return (sender?.name ?? "Mac", "Sent from \(name)", SharedSymbols.sourceMac)
        default:
            return nil
        }
    }

    package static func telegram(chat: Int64) -> ChatOrigin { ChatOrigin(client: telegramClient, ref: String(chat)) }

    /// A message from a paired iPhone. Its `ref` and `device` are both the device id.
    package static func ios(device: String) -> ChatOrigin { ChatOrigin(client: iosClient, ref: device, device: device) }

    // `sender` is what the chat shows, not who the sender is: a phone's message from the chat route (with a sender) and its voice
    // socket (`RemoteVoice`, without one) are the same origin, so its turn events and spoken reply reach it either way.
    package static func == (lhs: ChatOrigin, rhs: ChatOrigin) -> Bool {
        lhs.client == rhs.client && lhs.ref == rhs.ref && lhs.device == rhs.device
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(client)
        hasher.combine(ref)
        hasher.combine(device)
    }

    /// A message from a paired device: `mac` for another Mac, `ios` for every other kind (`phone`, `windows`), with the device's
    /// kind (as `SyncPeerKind`) and name stamped on it.
    package static func paired(device: String, kind: String, name: String) -> ChatOrigin {
        ChatOrigin(client: kind == ChatSender.mac ? macClient : iosClient, ref: device, device: device,
                   sender: ChatSender(device: device, kind: kind, name: name))
    }
}

/// The paired device a user message came from, as the Mac that ran the turn knew it: the id of its token on that Mac, its kind
/// (`phone`, `mac` or `windows`) and its name. It is saved with the message, so it syncs with the session and every device shows the same sender.
package struct ChatSender: Codable, Equatable, Hashable, Sendable {
    package init(device: String, kind: String, name: String) {
        self.device = device
        self.kind = kind
        self.name = name
    }

    package static let phone = "phone"
    package static let mac = "mac"
    package static let windows = "windows"

    package var device: String
    package var kind: String
    package var name: String
}

package typealias ChatItem = ChatSession.Item
package typealias ChatReply = ChatSession.Reply
package typealias ChatTurnEvent = ChatSession.TurnEvent
package typealias ChatApprovalOutcome = ChatSession.ApprovalOutcome

/// A file a remote client sends with a message. The chat saves it on this Mac and hands the agent its path.
package struct ChatUpload: Codable, Equatable {
    package init(fileName: String, data: Data) {
        self.fileName = fileName
        self.data = data
    }

    package var fileName: String
    package var data: Data
}

/// A message for the open chat.
package struct SendChatRequest: Codable, Equatable {
    package init(text: String, origin: ChatOrigin? = nil, files: [URL] = [], uploads: [ChatUpload] = [], reply: ChatReply? = nil,
                 selection: FrontSelection? = nil, agentId: String? = nil, spoken: Bool? = nil, voiceInput: Bool? = nil, clientID: String? = nil,
                 handover: ChatHandover? = nil, itemID: UUID? = nil, fileItemIDs: [UUID]? = nil) {
        self.itemID = itemID
        self.fileItemIDs = fileItemIDs
        self.clientID = clientID
        self.handover = handover
        self.voiceInput = voiceInput
        self.agentId = agentId
        self.spoken = spoken
        self.text = text
        self.origin = origin
        self.files = files
        self.uploads = uploads
        self.reply = reply
        self.selection = selection
    }

    package var text: String
    /// Who is sending. Nil is the Mac's own input box: a missing folder asks for one, a running turn queues the message, and the
    /// reply is read aloud when that is on. Any other sender never changes the chat's thread or folder.
    package var origin: ChatOrigin?
    /// Files already on this Mac, such as a screenshot or a file the Mac user dropped.
    package var files: [URL] = []
    /// Files the sender carries, saved on this Mac first.
    package var uploads: [ChatUpload] = []
    package var reply: ChatReply?
    /// Text selected in another app when the Mac chat opened. Ignored for remote origins.
    package var selection: FrontSelection?
    /// The agent whose chat gets the message. Nil is agent 1.
    package var agentId: String?
    /// The user said the message aloud. Its reply is brief and is read aloud as it streams in: on the Mac for the voice shortcut, and for
    /// a remote origin by the sender, which hears the sentences through `ChatAPI.onReplyPiece`.
    package var spoken: Bool?
    /// The text came from a voice note or dictation. Its reply is not read aloud, but the turn runs on the voice model.
    package var voiceInput: Bool?
    /// The id the sending client made for this message, a UUID. A repeat of it, queued or already handed to the agent, adds nothing.
    package var clientID: String?
    /// The desktop helper heard the text and handed it over. The text stays the user's words. Only the Mac's own input takes it.
    package var handover: ChatHandover?
    /// The id of the user message the chat adds, when the sender shows it before the chat does (the Mac's input box). Only the Mac's own input takes it.
    package var itemID: UUID?
    /// The ids of the screenshot messages the files become, one per file in `files`, in order.
    package var fileItemIDs: [UUID]?
}

package enum ChatSendOutcome: String, Codable {
    /// The message was empty.
    case ignored
    /// A turn started.
    case sent
    /// The agent was busy, so the message waits its turn.
    case queued
    /// A background job runs in this thread and took the message.
    case toJob
    /// No folder is chosen yet, so nothing was sent. Choose one with `useFolder` or `useNoProject`.
    case needsFolder
}

package struct ChatSendResult: Codable, Equatable {
    package init(outcome: ChatSendOutcome) {
        self.outcome = outcome
    }

    package var outcome: ChatSendOutcome
}

/// Mac messages that were cancelled before they started, handed back so the sender can edit them.
package struct ChatRestoredDraft: Codable, Equatable {
    package init(text: String, files: [URL], reply: ChatReply? = nil, selection: FrontSelection? = nil) {
        self.text = text
        self.files = files
        self.reply = reply
        self.selection = selection
    }

    package var text: String
    package var files: [URL]
    package var reply: ChatReply?
    package var selection: FrontSelection?
}

package struct ChatStopResult: Codable, Equatable {
    package init(restored: ChatRestoredDraft? = nil) {
        self.restored = restored
    }

    package var restored: ChatRestoredDraft?
}

/// An approval card as a client that cannot draw the Mac's sees it.
package struct ChatApprovalInfo: Codable, Equatable, Identifiable {
    package init(id: UUID, title: String, detail: String, options: [PermissionOption]? = nil, agentId: String? = nil, agentName: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.options = options
        self.agentId = agentId
        self.agentName = agentName
    }

    package var id: UUID
    package var title: String
    package var detail: String
    /// The answers the agent offered, in its order. Nil from a build that predates them.
    package var options: [PermissionOption]?
    /// The agent that is asking, and its name, so a client with several agents can say who wants what. Nil from a build that predates
    /// them, and for a background request, which belongs to a job or an automation and not to one agent's chat.
    package var agentId: String?
    package var agentName: String?
}

package struct DecideApprovalRequest: Codable, Equatable {
    package init(id: UUID, allow: Bool, option: String? = nil, agentId: String? = nil) {
        self.agentId = agentId
        self.id = id
        self.allow = allow
        self.option = option
    }

    package var id: UUID
    package var allow: Bool
    /// The `optionId` the user chose. When set it wins over `allow`.
    package var option: String?
    /// The agent whose chat holds the approval. Nil is agent 1.
    package var agentId: String?
}

/// A question the agent asked, with what has been entered so far.
package struct ChatFormInfo: Codable, Equatable, Identifiable {
    package init(id: UUID, form: ElicitationForm, answers: [String: ElicitationValue], agentId: String? = nil, agentName: String? = nil) {
        self.id = id
        self.form = form
        self.answers = answers
        self.agentId = agentId
        self.agentName = agentName
    }

    package var id: UUID
    package var form: ElicitationForm
    package var answers: [String: ElicitationValue]
    /// The agent that is asking, and its name. Nil from a build that predates them.
    package var agentId: String?
    package var agentName: String?
}

package struct AnswerFormRequest: Codable, Equatable {
    package init(id: UUID, field: String, value: ElicitationValue? = nil, agentId: String? = nil) {
        self.agentId = agentId
        self.id = id
        self.field = field
        self.value = value
    }

    package var id: UUID
    package var field: String
    /// Nil clears the answer.
    package var value: ElicitationValue?
    /// The agent whose chat holds the form. Nil is agent 1.
    package var agentId: String?
}

/// `chat.openThread`: a thread, and the agent whose chat opens it.
package struct ChatOpenRequest: Codable, Equatable {
    package init(id: String, agentId: String? = nil) {
        self.id = id
        self.agentId = agentId
    }

    package var id: String
    package var agentId: String?
}

/// `chat.submitForm` and `chat.skipForm`: a form, and the agent whose chat holds it.
package struct ChatFormTarget: Codable, Equatable {
    package init(id: UUID, agentId: String? = nil) {
        self.id = id
        self.agentId = agentId
    }

    package var id: UUID
    package var agentId: String?
}

package struct ChatQueuedInfo: Codable, Equatable, Identifiable {
    package init(id: UUID, text: String, files: [URL], reply: ChatReply? = nil, fromMac: Bool, waitsForAnswer: Bool? = nil) {
        self.id = id
        self.text = text
        self.files = files
        self.reply = reply
        self.fromMac = fromMac
        self.waitsForAnswer = waitsForAnswer
    }

    package var id: UUID
    package var text: String
    package var files: [URL]
    package var reply: ChatReply?
    /// Typed on this Mac, so a stop gives it back to the draft. Others are told their turn failed.
    package var fromMac: Bool
    /// True while an open approval or form holds the message. The agent takes it into the running turn once that is answered.
    package var waitsForAnswer: Bool? = nil
}

package struct ChatThreadInfo: Codable, Equatable, Identifiable {
    package init(
        id: String,
        title: String,
        workspace: String,
        updatedAt: Date,
        agent: String,
        automation: String? = nil,
        automationName: String? = nil,
        voice: Bool? = nil,
        ref: String? = nil,
        agentId: String? = nil
    ) {
        self.ref = ref
        self.agentId = agentId
        self.id = id
        self.title = title
        self.workspace = workspace
        self.updatedAt = updatedAt
        self.agent = agent
        self.automation = automation
        self.automationName = automationName
        self.voice = voice
    }

    package var id: String
    package var title: String
    package var workspace: String
    package var updatedAt: Date
    package var agent: String
    /// The automation whose run this thread holds, if any.
    package var automation: String?
    package var automationName: String?
    /// A voice-mode conversation on the Mac.
    package var voice: Bool?
    /// The thread's public id (`chat_…`).
    package var ref: String?
    /// The agent that owns the thread. Nil for a thread saved before agents owned threads, which is agent 1's.
    package var agentId: String?
    /// The node of the device that runs the thread, for a thread synced from another device (sync step 4). Nil for this Mac's own.
    package var owner: String? = nil
    /// The device's name and symbol when the thread is the chat open on that device, for the label in Previous chats. Nil otherwise.
    package var device: ChatDeviceLabel? = nil
    /// The name and symbol of the device that runs a synced thread, for the phone's read-only notice (sync step 4d). Nil for this
    /// Mac's own threads.
    package var ownerDevice: ChatDeviceLabel? = nil

    package var isAutomationRun: Bool { automation != nil }
    /// This Mac runs the thread, so it can delete it. Only the device that owns a session deletes it (decision 8 of sync step 4).
    package var isLocal: Bool { owner == nil }
}

/// A device as a chat label shows it: its name and an SF Symbol for its kind.
package struct ChatDeviceLabel: Codable, Equatable, Hashable, Sendable {
    package var name: String
    package var symbol: String

    package init(name: String, symbol: String) {
        self.name = name
        self.symbol = symbol
    }
}

/// The device that runs the open thread, when it is not this Mac, and what this Mac can do in it (sync step 4c).
package struct ChatSessionDevice: Equatable {
    package var label: ChatDeviceLabel
    package var access: SessionAccess

    package init(label: ChatDeviceLabel, access: SessionAccess) {
        self.label = label
        self.access = access
    }

    /// The notice above the input when nothing can be sent. Nil while this Mac can chat in the session.
    package var notice: String? {
        if case .readOnly(let text) = access { return text }
        return nil
    }
}

package struct ChatStatus: Codable, Equatable {
    package init(
        state: String,
        running: Bool,
        title: String,
        threadID: String? = nil,
        queued: Int,
        pendingApprovals: Int,
        pendingForms: Int,
        activity: String? = nil,
        runStartedAt: Date? = nil,
        lastRunDuration: TimeInterval? = nil
    ) {
        self.state = state
        self.running = running
        self.title = title
        self.threadID = threadID
        self.queued = queued
        self.pendingApprovals = pendingApprovals
        self.pendingForms = pendingForms
        self.activity = activity
        self.runStartedAt = runStartedAt
        self.lastRunDuration = lastRunDuration
    }

    /// `idle`, `running`, `done` or `failed`.
    package var state: String
    package var running: Bool
    /// The first message of the open chat, or "New chat".
    package var title: String
    package var threadID: String?
    package var queued: Int
    package var pendingApprovals: Int
    package var pendingForms: Int
    /// What the agent is doing now, such as "Running `npm test`".
    package var activity: String?
    package var runStartedAt: Date?
    package var lastRunDuration: TimeInterval?
}

package struct ChatNamedInfo: Codable, Equatable, Identifiable {
    package init(id: String, name: String, detail: String = "") {
        self.id = id
        self.name = name
        self.detail = detail
    }

    package var id: String
    package var name: String
    package var detail = ""
}

package enum ChatCommandKind: String, Codable {
    /// A command the agent offers after a slash.
    case command
    /// A skill the agent offers after a slash. Agents that report skills as commands show as `command`.
    case skill
}

/// One row of the slash popup: what the agent offers after a `/`. A client fetches the list when the user types `/`, then
/// filters and highlights it itself.
package struct ChatCommandInfo: Codable, Equatable, Identifiable {
    package init(name: String, detail: String, hint: String? = nil, kind: ChatCommandKind = .command) {
        self.name = name
        self.detail = detail
        self.hint = hint
        self.kind = kind
    }

    package var id: String { name }
    package var name: String
    package var detail: String
    /// What to type after the name, such as `<path>`.
    package var hint: String?
    package var kind: ChatCommandKind = .command
}

/// Which agent's commands to list. With `thread`, the agent that thread belongs to; else `agent`; else the open chat's agent.
package struct ChatCommandsRequest: Codable, Equatable {
    package init(thread: String? = nil, agent: String? = nil) {
        self.thread = thread
        self.agent = agent
    }

    package var thread: String?
    package var agent: String?
}

/// A page of the chat's messages: the newest `limit` (50 without one, 1 to 200), or the `limit` before the message `before` names.
package struct ChatMessagesRequest: Codable, Equatable {
    package init(agentId: String? = nil, before: String? = nil, limit: Int? = nil) {
        self.agentId = agentId
        self.before = before
        self.limit = limit
    }

    package var agentId: String?
    package var before: String?
    package var limit: Int?
}

/// A search over the whole chat, or over the saved thread `thread`, not only the messages a window holds.
package struct ChatFindRequest: Codable, Equatable {
    package init(agentId: String? = nil, thread: String? = nil, query: String, messagesOnly: Bool? = nil) {
        self.agentId = agentId
        self.thread = thread
        self.query = query
        self.messagesOnly = messagesOnly
    }

    package var agentId: String?
    package var thread: String?
    package var query: String
    /// True searches only what a person or the agent wrote, as the phone's find does. Left out, every row the Mac draws is searched.
    package var messagesOnly: Bool?
}

/// One occurrence of a search: the message, the piece of text it renders and the number of the match inside that piece.
package struct ChatFindMatch: Codable, Equatable {
    package init(item: String, segment: Int, occurrence: Int) {
        self.item = item
        self.segment = segment
        self.occurrence = occurrence
    }

    package var item: String
    package var segment: Int
    package var occurrence: Int
}

/// Which agent, model and folder the chat runs with, and what is blocking it.
package struct ChatOptions: Codable, Equatable {
    package init(
        agent: ChatNamedInfo,
        agents: [ChatNamedInfo],
        model: String? = nil,
        voiceModel: String? = nil,
        models: [ChatNamedInfo],
        folder: String? = nil,
        folderLabel: String,
        recentFolders: [String],
        needsFolder: Bool,
        modes: [ChatNamedInfo] = [],
        mode: String? = nil,
        runtimeOffer: String? = nil,
        installingRuntime: Bool,
        signInMethods: [ChatNamedInfo]
    ) {
        self.agent = agent
        self.agents = agents
        self.model = model
        self.voiceModel = voiceModel
        self.models = models
        self.folder = folder
        self.folderLabel = folderLabel
        self.recentFolders = recentFolders
        self.needsFolder = needsFolder
        self.modes = modes
        self.mode = mode
        self.runtimeOffer = runtimeOffer
        self.installingRuntime = installingRuntime
        self.signInMethods = signInMethods
    }

    package var agent: ChatNamedInfo
    package var agents: [ChatNamedInfo]
    package var model: String?
    /// The model a spoken message runs on. Nil is "Same as chat".
    package var voiceModel: String?
    package var models: [ChatNamedInfo]
    package var folder: String?
    package var folderLabel: String
    package var recentFolders: [String]
    package var needsFolder: Bool
    /// The permission modes the agent advertises, empty until its session starts, and the current one.
    package var modes: [ChatNamedInfo]
    package var mode: String?
    /// The agent the chat offers to download a runtime for, or nil.
    package var runtimeOffer: String?
    package var installingRuntime: Bool
    /// Ways to sign in when the agent asked for it.
    package var signInMethods: [ChatNamedInfo]
}

/// Everything a client reads about the chat, at one moment.
/// One page of messages, oldest first, and whether older ones exist.
package struct ChatPage: Codable, Equatable {
    package init(items: [ChatItem], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }

    package var items: [ChatItem]
    package var hasMore: Bool
}

package struct ChatSnapshot: Codable, Equatable {
    package init(
        status: ChatStatus,
        messages: [ChatItem],
        approvals: [ChatApprovalInfo],
        forms: [ChatFormInfo],
        queue: [ChatQueuedInfo],
        threads: [ChatThreadInfo],
        options: ChatOptions,
        background: [BackgroundItem] = [],
        backgroundIndicator: BackgroundIndicator = .idle,
        earlier: Int = 0
    ) {
        self.earlier = earlier
        self.status = status
        self.messages = messages
        self.approvals = approvals
        self.forms = forms
        self.queue = queue
        self.background = background
        self.backgroundIndicator = backgroundIndicator
        self.threads = threads
        self.options = options
    }

    package var status: ChatStatus
    package var messages: [ChatItem]
    package var approvals: [ChatApprovalInfo]
    package var forms: [ChatFormInfo]
    package var queue: [ChatQueuedInfo]
    package var threads: [ChatThreadInfo]
    package var options: ChatOptions
    /// The background work list in display order, and what the capsule above the input shows for it.
    package var background: [BackgroundItem]
    package var backgroundIndicator: BackgroundIndicator
    /// How many saved messages come before `messages`, which are only the newest ones of the thread. Not part of the wire format: a
    /// client pages back with `ChatAPI.messages(before:limit:)`.
    package var earlier = 0
    package var hasEarlier: Bool { earlier > 0 }

    private enum CodingKeys: String, CodingKey { case status, messages, approvals, forms, queue, threads, options, background }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(ChatStatus.self, forKey: .status)
        messages = try c.decode([ChatItem].self, forKey: .messages)
        approvals = try c.decode([ChatApprovalInfo].self, forKey: .approvals)
        forms = try c.decode([ChatFormInfo].self, forKey: .forms)
        queue = try c.decode([ChatQueuedInfo].self, forKey: .queue)
        threads = try c.decode([ChatThreadInfo].self, forKey: .threads)
        options = try c.decode(ChatOptions.self, forKey: .options)
        background = try c.decodeIfPresent([BackgroundItem].self, forKey: .background) ?? []
        backgroundIndicator = .idle
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(messages, forKey: .messages)
        try c.encode(approvals, forKey: .approvals)
        try c.encode(forms, forKey: .forms)
        try c.encode(queue, forKey: .queue)
        try c.encode(threads, forKey: .threads)
        try c.encode(options, forKey: .options)
        try c.encode(background, forKey: .background)
    }

    package static func == (lhs: ChatSnapshot, rhs: ChatSnapshot) -> Bool {
        lhs.status == rhs.status && lhs.messages == rhs.messages && lhs.approvals == rhs.approvals && lhs.forms == rhs.forms && lhs.queue == rhs.queue
            && lhs.threads == rhs.threads && lhs.options == rhs.options && lhs.background == rhs.background
    }
}

/// The one shared chat. The Mac's chat view model and the Telegram bridge are two clients of it, and the iOS app will be a third:
/// they send, stop, answer approvals and forms, and open threads through the same calls. Everything here is a `Codable` value or
/// an event on the bus: `chat.item` carries the id of the message that was added or changed (no id means read them all again) and
/// `chat.state` says what else moved (`approvals`, `forms`, `queue`, `draft`, or no id for the turn state). Draft text, the slash
/// popup, find and voice are the Mac window's own state and live in `ChatViewModel`, not here.
@MainActor
package final class ChatAPI {
    private let session: ChatSession
    private let files: FileIntake
    /// The chat this API serves, for the host that owns it. Clients never read it.
    package var chatSession: ChatSession { session }
    package var fileIntake: FileIntake { files }
    /// The agent whose chat this is. Agent 1 unless `AgentChats` made the API for another agent.
    package var agentID: String { session.ownerAgentID }
    private var listeners: [UUID: (ChatOrigin, ChatTurnEvent) -> Void] = [:]
    private var pieceListeners: [UUID: (ChatOrigin, String?) -> Void] = [:]
    private var formListeners: [UUID: () -> Void] = [:]
    private var moveListeners: [UUID: (ChatSession.Move) -> Void] = [:]
    private var backgroundListeners: [UUID: (BackgroundPermissions.Request?, UUID?, BackgroundPermissions.Outcome?) -> Void] = [:]
    private var stopBackground: (() -> Void)?
    /// The chat of an agent, set by the API that owns every agent's chat. `showWidget` uses it to reach the chat of the agent that
    /// called. Without it the call goes to this chat.
    package var chatFor: ((String?) throws -> ChatAPI)?

    /// Permission requests from jobs and automation sessions. They show up in `approvals()` next to the chat's own, with the same
    /// options, and `decide` answers them. `status().pendingApprovals` leaves them out: they do not hold the chat.
    package var background: BackgroundPermissions? {
        didSet {
            stopBackground?()
            stopBackground = background?.observe(raised: { [weak self] request in
                guard let self else { return }
                session.events?.publish(.chatState, id: "approvals", agentId: session.ownerAgentID == AgentOwner.defaultID ? nil : session.ownerAgentID)
                for listener in Array(backgroundListeners.values) { listener(request, nil, nil) }
            }, resolved: { [weak self] id, outcome in
                guard let self else { return }
                session.events?.publish(.chatState, id: "approvals", agentId: session.ownerAgentID == AgentOwner.defaultID ? nil : session.ownerAgentID)
                for listener in Array(backgroundListeners.values) { listener(nil, id, outcome) }
            })
        }
    }

    /// Hears a background request as it is raised (first value) and as it is resolved (the id and how).
    @discardableResult
    package func onBackgroundApproval(_ listener: @escaping (BackgroundPermissions.Request?, UUID?, BackgroundPermissions.Outcome?) -> Void) -> () -> Void {
        let id = UUID()
        backgroundListeners[id] = listener
        return { [weak self] in self?.backgroundListeners[id] = nil }
    }

    /// `files` receives what a client uploads. `IronPetAPI` passes the platform's; the default copies them into the attachments folder and converts nothing.
    package init(session: ChatSession, files: FileIntake = FolderFileIntake(directory: Paths.attachments)) {
        self.session = session
        self.files = files
        session.onTurn = { [weak self] origin, event in
            guard let self else { return }
            for listener in Array(listeners.values) { listener(origin, event) }
        }
        session.onReplyPiece = { [weak self] origin, piece in
            guard let self else { return }
            for listener in Array(pieceListeners.values) { listener(origin, piece) }
        }
        session.onMoved = { [weak self] move in
            guard let self else { return }
            for listener in Array(moveListeners.values) { listener(move) }
        }
        session.onFormsChanged = { [weak self] in
            guard let self else { return }
            for listener in Array(formListeners.values) { listener() }
        }
    }

    /// The models an agent offered in its last session, kept between runs.
    package static func cachedModels(forAgent id: String) -> [ChatNamedInfo] {
        guard let agent = AgentCatalog.agent(id: id) else { return [] }
        return ChatSession.cachedModels(for: agent).map { ChatNamedInfo(id: $0.id, name: $0.name) }
    }

    /// The unsent chat draft and its attachment paths, kept in `ironpet.db`.
    package static func draft() -> ChatStateStore.Draft {
        ChatStateStore.shared?.draft() ?? ChatStateStore.Draft()
    }

    package static func saveDraftText(_ text: String) {
        try? ChatStateStore.shared?.saveDraftText(text)
    }

    package static func saveDraftAttachments(_ paths: [String]) {
        try? ChatStateStore.shared?.saveDraftAttachments(paths)
    }

    // MARK: Turns from other clients

    /// Hears how the turns of messages sent with an origin go: queued, started, an approval to answer, the answer, a failure.
    @discardableResult
    package func onTurn(_ listener: @escaping (ChatOrigin, ChatTurnEvent) -> Void) -> () -> Void {
        let id = UUID()
        listeners[id] = listener
        return { [weak self] in self?.listeners[id] = nil }
    }

    /// Hears each sentence of the reply to a message sent with `spoken`, the sentences its sender reads aloud, as soon as each is
    /// complete. After the last sentence of a turn the listener gets nil, before `onTurn` reports that turn as finished. A failed turn gets no nil.
    @discardableResult
    package func onReplyPiece(_ listener: @escaping (ChatOrigin, String?) -> Void) -> () -> Void {
        let id = UUID()
        pieceListeners[id] = listener
        return { [weak self] in self?.pieceListeners[id] = nil }
    }

    /// Hears that a form opened, closed or got an answer, whoever started the turn. Read `forms()` for what is open now.
    @discardableResult
    package func onFormsChanged(_ listener: @escaping () -> Void) -> () -> Void {
        let id = UUID()
        formListeners[id] = listener
        return { [weak self] in self?.formListeners[id] = nil }
    }

    /// Hears that a reply was read aloud when its turn ended, and that a message was sent to this chat.
    @discardableResult
    package func onMoved(_ listener: @escaping (ChatSession.Move) -> Void) -> () -> Void {
        let id = UUID()
        moveListeners[id] = listener
        return { [weak self] in self?.moveListeners[id] = nil }
    }

    /// What the chat waits for right now, read at once: tool approvals of this chat and the forms that are open.
    package func waiting() -> (approvals: Int, forms: [ChatFormInfo]) { (session.approvals.count, currentForms) }

    /// Forgets an origin's queued messages and the answer it was waiting for.
    package func cancel(from origin: ChatOrigin) async { session.cancel(from: origin) }

    // MARK: Reading

    /// All the reads at once. It does not wait for anything, so a window can draw its first frame, or a test can check the chat, at once.
    package func snapshot() -> ChatSnapshot {
        ChatSnapshot(status: currentStatus, messages: session.items, approvals: currentApprovals, forms: currentForms, queue: currentQueue,
                     threads: currentThreads, options: currentOptions,
                     background: session.background.ordered, backgroundIndicator: session.background.indicator, earlier: session.windowStart)
    }

    // MARK: Background work

    /// The rows of the background work list, running ones first, and what the capsule shows.
    package func backgroundWork() async -> (items: [BackgroundItem], indicator: BackgroundIndicator) {
        (session.background.ordered, session.background.indicator)
    }

    /// The user opened the list, so failures that waited for them count as seen.
    package func openBackground() async { session.openBackground() }
    /// The user closed the list. Rows that finished while it was open leave now.
    package func closeBackground() async { session.closeBackground() }
    package func clearFinishedBackground() async { session.clearFinishedBackground() }
    /// Stops one row, if it can be stopped. The row changes when the agent or the job store reports it.
    package func stopBackground(_ id: String) async { session.stopBackground(id) }
    /// The text of the idle list.
    package func backgroundIdleSummary(now: Date = Date()) -> String { session.background.idleSummary(now: now) }

    package func status() async -> ChatStatus { currentStatus }

    private var currentStatus: ChatStatus {
        ChatStatus(state: Self.name(session.state), running: session.isRunning || session.remoteRunning, title: title, threadID: session.threadID,
                   queued: session.userQueueCount, pendingApprovals: session.approvals.count, pendingForms: session.forms.count,
                   activity: session.activity, runStartedAt: session.runStartedAt, lastRunDuration: session.lastRunDuration)
    }

    /// How many messages a window reads when it opens a chat and for each step back.
    package static let pageSize = ThreadStore.pageSize

    /// How many messages the open chat holds in memory: the newest page and what came after it.
    package var heldCount: Int { session.items.count }

    /// A page of the open chat's messages, oldest first: the newest `limit` (50 without one), or the `limit` before the message `before`
    /// names, with whether older ones exist. `limit` is held to 1 to 200, the cursor of `GET /v1/chat/current`. No client reads the
    /// whole transcript: it pages back from the newest. A `before` that names no message of the chat is `notFound`.
    package func messages(before: String? = nil, limit: Int? = nil) async throws -> ChatPage {
        let size = min(max(limit ?? ThreadStore.pageSize, 1), 200)
        return try await page(before: try before.map(Self.itemID), limit: size)
    }

    /// `messages` without the 200 cap, for the Mac window, which reads again as many messages as it shows. `visible` leaves out the
    /// messages a client does not draw, so a page holds `limit` of the ones it shows.
    package func page(before: UUID?, limit: Int, visible: (@Sendable (ChatItem) -> Bool)? = nil) async throws -> ChatPage {
        // The window is copied here, on the main actor; the store reads the older messages on another thread.
        let window = session.items, earlier = session.windowStart, thread = session.threadID
        let page: (items: [ChatItem], hasMore: Bool)?
        if earlier == 0 {
            // The chat holds the whole thread: nothing is read from disk, so there is nothing to wait for.
            page = ThreadStore.page(window: window, earlier: 0, thread: thread, before: before, limit: limit, visible: visible)
        } else {
            page = await Task.detached(priority: .userInitiated) {
                ThreadStore.page(window: window, earlier: earlier, thread: thread, before: before, limit: limit, visible: visible)
            }.value
        }
        guard let found = page else {
            throw APIError.notFound("no message with id \"\(before?.uuidString ?? "")\"")
        }
        return ChatPage(items: found.items, hasMore: found.hasMore)
    }

    private static func itemID(_ text: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw APIError.invalid("\"\(text)\" is not a message id") }
        return id
    }

    /// The message with this id as it is now, without a suspension point. The event socket reads it when it sends a `chat.item`.
    package func currentItem(_ id: UUID) -> ChatItem? { session.item(id) }

    /// One message, for a client that heard a `chat.item` event with its id. An older message that is not loaded is read from the store.
    package func message(_ id: UUID) async throws -> ChatItem {
        guard let item = session.item(id) else { throw APIError.notFound("no message with id \"\(id.uuidString)\"") }
        return item
    }

    /// The message `id` of the saved thread `thread`, or of the open chat when `thread` is nil or the open one.
    package func message(_ id: UUID, thread: String?) async throws -> ChatItem {
        guard let thread, thread != session.threadID else { return try await message(id) }
        session.threadSaver.flush(id: thread)
        guard ThreadStore.header(thread) != nil else { throw APIError.notFound("no thread with id \"\(thread)\"") }
        guard let position = ThreadStore.position(of: id, in: thread), let item = ThreadStore.items(thread, from: position, to: position + 1)?.first else {
            throw APIError.notFound("no message with id \"\(id.uuidString)\"")
        }
        return item
    }

    /// Every match of `query` in the whole thread, in reading order, found by reading the saved thread a chunk at a time, so a chat
    /// with only its newest page loaded still counts the old messages. The open chat is saved first. Nil `thread` is the open chat.
    /// `messagesOnly` searches what a person or the agent wrote and nothing else, as the phone does; otherwise every row the Mac draws.
    package func findMatches(query: String, thread: String? = nil, messagesOnly: Bool = false) async -> [ChatFind.Match] {
        guard !query.isEmpty else { return [] }
        let find: (ChatItem) -> [ChatFind.Match] = { messagesOnly ? ChatFind.messageMatches(query: query, in: $0) : ChatFind.matches(query: query, in: [$0]) }
        guard let id = thread ?? session.threadID else { return session.items.flatMap(find) }
        session.threadSaver.flush(id: id)
        var found: [ChatFind.Match] = []
        ThreadStore.forEach(id) { found += find($0) }
        return found
    }

    /// The messages of the open chat from `context` messages above `item` up to the message `before`, oldest first, and whether
    /// older ones remain. A window that holds the newest page asks for this to show an old match: it grows back to the match without
    /// a gap. Nil when `item` or `before` is not in the thread, or `item` comes after `before`.
    package func messages(through item: UUID, before: UUID, context: Int = 10, thread: String? = nil) async -> ChatPage? {
        guard let id = thread ?? session.threadID else { return nil }
        session.threadSaver.flush(id: id)
        guard let target = ThreadStore.position(of: item, in: id) else { return nil }
        let lower = max(0, target - context)
        // For the open chat, `before` may be a message that is not saved yet, and the messages after the saved window are the chat's.
        let held = id == session.threadID ? session.windowStart : Int.max
        let upper: Int
        if id == session.threadID, let index = session.items.firstIndex(where: { $0.id == before }) {
            upper = session.windowStart + index
        } else if let position = ThreadStore.position(of: before, in: id) {
            upper = position
        } else {
            return nil
        }
        guard lower < upper else { return nil }
        var items = ThreadStore.items(id, from: lower, to: min(upper, held)) ?? []
        if upper > held { items += session.items.prefix(upper - held) }
        return ChatPage(items: items, hasMore: lower > 0)
    }

    package func approvals() async -> [ChatApprovalInfo] { currentApprovals }
    package func forms() async -> [ChatFormInfo] { currentForms }
    package func queue() async -> [ChatQueuedInfo] { currentQueue }
    package func threads() async -> [ChatThreadInfo] { currentThreads }

    /// The threads this agent owns, newest first. Nil is agent 1, which is what the Mac's window shows. An id no agent has is `notFound`.
    package func threads(agentId: String?) async throws -> [ChatThreadInfo] {
        let agent = try AgentOwner.resolve(agentId, registry: registry)
        if agent == session.ownerAgentID { return currentThreads }
        // Another agent's chat may hold a save that is not on disk yet.
        session.threadSaver.flush()
        let history = ThreadStore.recent(agent: agent)
        let refs = records?.refs(.chat, history.map(\.id)) ?? [:]
        return history.map { Self.info($0, ref: refs[$0.id]) }
    }
    package func options() async -> ChatOptions { currentOptions }

    /// The slash commands for an agent, in the agent's order. The list is data: nothing here depends on what the user has typed. The
    /// open chat's agent returns what its session reported last; any other agent returns what was kept from its last session.
    package func commands(_ request: ChatCommandsRequest = ChatCommandsRequest()) async throws -> [ChatCommandInfo] {
        var agentID = request.agent ?? session.agent.id
        if let thread = request.thread {
            guard let saved = ThreadStore.header(thread) else { throw APIError.notFound("no thread with id \"\(thread)\"") }
            agentID = saved.agent
        }
        guard AgentCatalog.agent(id: agentID) != nil else { throw APIError.notFound("no agent \"\(agentID)\"") }
        let list = agentID == session.agent.id ? session.commands : SlashCommand.cached(for: agentID)
        return list.map { ChatCommandInfo(name: $0.name, detail: $0.detail, hint: $0.hint, kind: .command) }
    }

    private var currentApprovals: [ChatApprovalInfo] {
        session.approvals.map { ChatApprovalInfo(id: $0.id, title: $0.title, detail: $0.detail, options: $0.options, agentId: agentID, agentName: agentName) }
            + (background?.pending ?? []).map { ChatApprovalInfo(id: $0.id, title: $0.heading, detail: $0.detail, options: $0.options) }
    }
    private var currentForms: [ChatFormInfo] {
        session.forms.map { ChatFormInfo(id: $0.id, form: $0.form, answers: $0.answers, agentId: agentID, agentName: agentName) }
    }

    /// The name of the agent whose chat this is, from its record.
    package var agentName: String? { registry?.get(session.ownerAgentID)?.name }

    private var currentQueue: [ChatQueuedInfo] {
        session.queue.filter { $0.automation == nil && !$0.notice }.map {
            ChatQueuedInfo(id: $0.id, text: $0.text, files: $0.attachments, reply: $0.reply, fromMac: $0.origin == nil,
                            waitsForAnswer: $0.steerable && session.queueWaitsForAnswer ? true : nil)
        }
    }

    private var currentThreads: [ChatThreadInfo] {
        let history = session.history
        let refs = records?.refs(.chat, history.map(\.id)) ?? [:]
        let node = ThreadStore.localNode
        // Each device's open chat carries the device's label (mockup 01b). Without the devices, as in most tests, no row has one.
        let devices = ChatDevices.shared?.current()
        let open = devices == nil ? [] : ChatSessionsAPI().current()
        return history.map { thread in
            var info = Self.info(thread, ref: refs[thread.id])
            info.owner = thread.isOwned(by: node) ? nil : thread.owner
            if let owner = info.owner {
                let device = devices?.device(owner) ?? SessionDevice(node: owner, name: SessionDevices.unknownName, kind: .unknown)
                info.ownerDevice = ChatDeviceLabel(name: device.name, symbol: device.symbol)
            }
            if let devices, let runs = info.owner ?? node, open.contains(where: { $0.node == runs && $0.session == thread.id }) {
                let device = devices.device(info.owner)
                info.device = ChatDeviceLabel(name: device.name, symbol: device.symbol)
            }
            return info
        }
    }

    private static func info(_ thread: ChatThread, ref: String? = nil) -> ChatThreadInfo {
        ChatThreadInfo(id: thread.id, title: thread.title, workspace: thread.workspace, updatedAt: thread.updatedAt, agent: thread.agent,
                       automation: thread.automation, automationName: thread.automationName, voice: thread.voice, ref: ref,
                       agentId: thread.agentId)
    }

    /// The public id of a message in a thread (`msg_…`), created on first use. Nil when the chat database is not attached.
    package func messageRef(thread: String, item: UUID) -> String? {
        records?.ref(.msg, "\(thread)/\(item.uuidString)")
    }

    /// The public ids of the chat threads and messages, set by the API owner once the database is open.
    package var records: RecordRefs?

    /// The agents on this install, for checking an agent id a call names. Set by the API owner when there is a database.
    package var registry: AgentRegistry?

    private var currentOptions: ChatOptions {
        ChatOptions(agent: Self.info(session.agent), agents: session.agents.map(Self.info), model: session.model, voiceModel: session.voiceModel,
                    models: session.models.map { ChatNamedInfo(id: $0.id, name: $0.name) }, folder: session.workspace?.path,
                    folderLabel: session.workspaceLabel, recentFolders: session.recents.map(\.path), needsFolder: session.needsWorkspace,
                    modes: session.agentModes.map { ChatNamedInfo(id: $0.id, name: $0.name, detail: $0.detail ?? "") }, mode: session.agentMode, runtimeOffer: session.runtimeOffer, installingRuntime: session.installingRuntime,
                    signInMethods: session.signInOptions.map { ChatNamedInfo(id: $0.id, name: $0.name, detail: $0.detail) })
    }

    // MARK: Sending and stopping

    package func send(_ request: SendChatRequest) async throws -> ChatSendResult {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = request.files + (try save(request.uploads))
        guard !text.isEmpty || !files.isEmpty else {
            if request.origin == nil { return ChatSendResult(outcome: .ignored) }
            throw APIError.invalid("the message is empty")
        }
        // The Mac's own window in a session of another Mac: that Mac runs the turn (sync step 4c). Files stay here for now.
        if request.origin == nil, !session.isLocalThread {
            guard let remote, remote.threadID == session.threadID, !text.isEmpty, files.isEmpty else { return ChatSendResult(outcome: .ignored) }
            remote.send(text)
            return ChatSendResult(outcome: .sent)
        }
        guard let origin = request.origin else {
            return ChatSendResult(outcome: Self.outcome(session.submitLocal(text, files: files, reply: request.reply,
                                                                            selection: request.selection, spoken: request.spoken == true,
                                                                            voiceInput: request.voiceInput == true, handover: request.handover,
                                                                            itemID: request.itemID, fileItemIDs: request.fileItemIDs)))
        }
        // A thread of another device runs no turn here: `submit` tells the sender it failed, and nothing was sent.
        guard session.isLocalThread else {
            session.submit(text, from: origin, files: files)
            return ChatSendResult(outcome: .ignored)
        }
        let submitted = session.submit(text, from: origin, files: files, reply: request.reply, readAloud: request.spoken == true,
                                       voiceInput: request.voiceInput == true, clientID: request.clientID)
        switch submitted {
        case .queued, .duplicate(waiting: true): return ChatSendResult(outcome: .queued)
        case .sent, .duplicate(waiting: false): return ChatSendResult(outcome: .sent)
        }
    }

    /// Stops the running turn and answers what it cancelled. Queued messages that were typed on the Mac come back as a draft.
    /// With `keepDraft`, the draft stays for the Mac's own input to take, so a client that is not the Mac cannot swallow it.
    package func stop(keepDraft: Bool = false) async -> ChatStopResult {
        if !session.isLocalThread, let remote, remote.threadID == session.threadID {
            await remote.stop()
            return ChatStopResult(restored: nil)
        }
        session.stop()
        return ChatStopResult(restored: keepDraft ? nil : await takeRestoredDraft())
    }

    /// Mac messages that a stop or a failed start cancelled, once. A client hears `chat.state` with the id `draft` when there are some.
    package func takeRestoredDraft() async -> ChatRestoredDraft? {
        session.takeRestoredDraft().map {
            ChatRestoredDraft(text: $0.text, files: $0.attachments, reply: $0.reply, selection: $0.selection)
        }
    }

    package func removeQueued(_ id: UUID) async { session.removeQueued(id) }

    // MARK: Approvals and questions

    /// Allows or denies a tool call, the same as the Allow and Deny buttons on the Mac.
    package func decide(_ request: DecideApprovalRequest) async throws {
        if let background, background.has(request.id) {
            if let option = request.option {
                guard background.answer(request.id, optionID: option) else { throw APIError.invalid("the agent did not offer that option") }
            } else {
                background.answer(request.id, allow: request.allow)
            }
            return
        }
        guard session.hasPendingApproval(request.id) else { throw APIError.notFound("that approval is no longer waiting") }
        if let option = request.option {
            guard session.approvals.first(where: { $0.id == request.id })?.options.contains(where: { $0.id == option }) == true else {
                throw APIError.invalid("the agent did not offer that option")
            }
            session.decide(id: request.id, optionID: option)
        } else {
            session.decide(id: request.id, allow: request.allow)
        }
    }

    package func answerForm(_ request: AnswerFormRequest) async throws {
        guard session.forms.contains(where: { $0.id == request.id }) else { throw APIError.notFound("that question is no longer waiting") }
        session.setAnswer(form: request.id, field: request.field, request.value)
    }

    package func submitForm(_ id: UUID) async throws {
        guard let form = session.forms.first(where: { $0.id == id }) else { throw APIError.notFound("that question is no longer waiting") }
        guard form.form.canSubmit(form.answers) else { throw APIError.invalid("a required answer is missing") }
        session.submitForm(id)
    }

    package func skipForm(_ id: UUID) async throws {
        guard session.forms.contains(where: { $0.id == id }) else { throw APIError.notFound("that question is no longer waiting") }
        session.skipForm(id)
    }

    // MARK: Threads

    /// Opens a saved thread in the chat, stopping the running turn.
    package func openThread(_ id: String) async throws {
        // The thread's latest state may still be waiting for its background write.
        session.threadSaver.flush(id: id)
        // Agent 1's chat lists the sessions of other devices too, whatever agent runs them there (sync step 4c).
        guard let thread = ThreadStore.header(id),
              thread.ownerAgentID == session.ownerAgentID || (!ThreadStore.isLocal(thread) && session.ownerAgentID == AgentOwner.defaultID) else {
            throw APIError.notFound("no thread with id \"\(id)\"")
        }
        session.open(thread)
        _ = sessionDevice()
    }

    package func newChat() async {
        session.newChat()
        _ = sessionDevice()
    }

    // MARK: Sessions of other devices

    /// Chats in the open session of another Mac while that Mac is reachable. Nil for any other thread.
    private var remote: RemoteSessionChat?

    /// The device that runs the open thread and what this Mac can do in it. Nil for a thread of this Mac. Reading it also starts
    /// chatting with a reachable Mac that runs the thread, and stops when the thread or the Mac's state changed, so the window reads
    /// it when the thread changes and every few seconds while such a thread is open.
    package func sessionDevice() -> ChatSessionDevice? {
        guard !session.isLocalThread, let id = session.threadID, let owner = session.threadOwner else {
            endRemote()
            return nil
        }
        let devices = ChatDevices.shared?.current(tokenFor: owner, held: remote?.threadID == id ? true : nil)
        let device = devices?.device(owner) ?? SessionDevice(node: owner, name: SessionDevices.unknownName, kind: .unknown)
        var access = devices?.access(owner: owner) ?? .readOnly("\(device.name) is not paired with this Mac. This chat is read-only.")
        if access == .online {
            if remote?.threadID != id {
                endRemote()
                if let client = ChatDevices.shared?.client(for: owner) {
                    let me = ChatSender(device: devices?.thisNode ?? "", kind: ChatSender.mac, name: devices?.thisName ?? "Mac")
                    // The session's own agent on that Mac, as sync wrote it into the thread file. Nil is that Mac's agent 1.
                    let chat = RemoteSessionChat(threadID: id, agentID: ThreadStore.header(id)?.agentId, owner: owner, deviceName: device.name,
                                                 sender: me, client: client, session: session,
                                                 reconnect: { ChatDevices.shared?.client(for: owner) })
                    remote = chat
                    chat.start()
                }
            }
            if remote == nil { access = .readOnly("\(device.name) cannot be reached from this Mac now. This chat is read-only.") }
        } else {
            // The session stays open but its Mac cannot take messages now: those still waiting say so.
            endRemote(reason: "it cannot be reached from this Mac now")
        }
        return ChatSessionDevice(label: ChatDeviceLabel(name: device.name, symbol: device.symbol), access: access)
    }

    /// "Ran on <device name>" for a tool step of the open thread that ran on another device than the one that runs the thread. Nil for
    /// a step that ran on the thread's own device, which is every step today, and for one saved before steps recorded their device.
    package func toolRanOn(_ item: ChatItem) -> String? {
        guard let ran = item.run?.ranNode else { return nil }
        let owner = session.threadOwner ?? ThreadStore.localNode
        guard ran != owner else { return nil }
        return ChatDevices.shared?.current().ranOn(item.run, sessionOwner: session.threadOwner)
    }

    private func endRemote(reason: String? = nil) {
        remote?.cancel(reason: reason)
        remote = nil
        session.mirror(running: false, thread: session.threadID ?? "")
    }

    /// An image of a session synced from another device, `ironpet-image://…`, fetched from the device that made it. Throws with a
    /// line that names the device when it cannot be fetched: not reachable, not a Mac, or the file is gone there.
    package func syncedImage(_ reference: String) async throws -> Data {
        guard let image = SyncedImage(reference: reference) else { throw APIError.invalid("not an image of another device") }
        let client = ChatDevices.shared?.client(for: image.node)
        let devices = ChatDevices.shared?.current(tokenFor: image.node, held: client != nil)
        let name = devices?.device(image.node).name ?? SessionDevices.unknownName
        guard devices?.access(owner: image.node) == .online, let client else {
            throw APIError.unavailable("The image is on \(name).")
        }
        do { return try await client.image(image) } catch {
            throw APIError.unavailable("The image is on \(name), which could not send it: \(error.localizedDescription)")
        }
    }

    /// Deletes a thread of this Mac, on every device: the file goes and the change log records the delete. A thread of another
    /// device is `readOnly`: only the device that owns a session deletes it (decision 8 of sync step 4). The open thread is closed first.
    package func deleteThread(_ id: String) async throws {
        session.threadSaver.flush(id: id)
        guard let thread = ThreadStore.header(id) else { throw APIError.notFound("no thread with id \"\(id)\"") }
        guard ThreadStore.isLocal(thread) else { throw APIError.unsupported("this chat runs on another device, which alone can delete it") }
        if session.threadID == id { session.newChat(reason: "the open chat was deleted") }
        ThreadStore.delete(id)
        ThreadStore.logRemoval(id, agent: AgentID(thread.ownerAgentID))
        session.refreshHistory()
    }

    /// A saved thread to read, without opening it, one page at a time like `messages`. A `before` that names no message of the thread
    /// gives no page.
    package func thread(_ id: String, before: UUID? = nil, limit: Int = ThreadStore.pageSize, visible: ((ChatItem) -> Bool)? = nil)
        async throws -> (info: ChatThreadInfo, page: ChatPage?) {
        // The open thread's latest messages may still be waiting for their background write.
        session.threadSaver.flush(id: id)
        guard let thread = ThreadStore.header(id) else { throw APIError.notFound("no thread with id \"\(id)\"") }
        let info = Self.info(thread, ref: records?.ref(.chat, id))
        guard let found = ThreadStore.page(id, before: before, limit: limit, visible: visible) else { return (info, nil) }
        return (info, ChatPage(items: found.items, hasMore: found.hasMore))
    }

    // MARK: Agent, model and folder

    package func setAgent(_ id: String) async throws {
        guard let agent = session.agents.first(where: { $0.id == id }) ?? AgentCatalog.agent(id: id) else { throw APIError.notFound("no agent \"\(id)\"") }
        guard !session.isRunning else { throw APIError.conflict("the agent is working") }
        session.setAgent(agent)
    }

    /// Nil uses the agent's default model.
    package func setModel(_ id: String?) async { session.model = id }
    /// The model spoken messages run on. Nil is "Same as chat".
    package func setVoiceModel(_ id: String?) async { session.voiceModel = id }

    package func setMode(_ id: String) async { session.setMode(id) }

    /// Chooses the folder the chat works in. A different folder starts a new chat.
    package func useFolder(_ path: String) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw APIError.invalid("\"\(path)\" is not a folder on this Mac")
        }
        session.use(URL(fileURLWithPath: path))
    }

    /// For general questions that are not about a project.
    package func useNoProject() async { session.useNoProject() }

    package func installRuntime() async { session.installRuntime() }
    package func declineRuntime() async { session.declineRuntime() }

    package func signIn(_ methodID: String, inTerminal: Bool = false) async throws {
        guard let method = session.signInOptions.first(where: { $0.id == methodID }) else { throw APIError.notFound("no sign-in method \"\(methodID)\"") }
        session.signIn(method, inTerminal: inTerminal)
    }

    package func retryAfterFix() async { session.retryAfterFix() }

    // MARK: Notices

    /// Adds an error line to the transcript, such as a voice note that could not be transcribed. Returns its id.
    package func addNotice(_ message: String) async -> UUID { session.appendNotice(message) }

    package func removeMessage(_ id: UUID) async { session.removeItem(id) }

    // MARK: Helpers

    private var title: String {
        // The title of a chat the window holds from its first message is that message. For a longer one, the saved title.
        if session.hasEarlierItems, let id = session.threadID, let saved = ThreadStore.header(id)?.title { return saved }
        guard let first = session.items.lazy.compactMap({ item -> String? in
            if case .user(let text) = item.kind { return text } else { return nil }
        }).first else { return "New chat" }
        return first.count > 60 ? String(first.prefix(57)) + "…" : first
    }

    private func save(_ uploads: [ChatUpload]) throws -> [URL] {
        guard !uploads.isEmpty else { return [] }
        return try uploads.map { upload in
            // A file name only: a remote client must not choose where on this Mac the file lands.
            try files.save(upload.data, named: (upload.fileName as NSString).lastPathComponent)
        }
    }

    private static func info(_ agent: ACPAgent) -> ChatNamedInfo { ChatNamedInfo(id: agent.id, name: agent.name) }

    private static func name(_ state: ChatSession.State) -> String {
        switch state {
        case .idle: return "idle"
        case .running: return "running"
        case .done: return "done"
        case .failed: return "failed"
        }
    }

    private static func outcome(_ send: ChatSession.LocalSend) -> ChatSendOutcome {
        switch send {
        case .ignored: return .ignored
        case .sent: return .sent
        case .queued: return .queued
        case .toJob: return .toJob
        case .needsFolder: return .needsFolder
        }
    }
}
