import Foundation

// The phase 3 chat: the one shared chat the Mac has open, as `RemoteChat` writes it. Keys are snake_case. Every field a newer Mac may
// add or drop is optional, and `kind` is a plain string, so an item kind this app does not know decodes like any other.

/// A quote of an earlier message, kept with the message that answers it.
public struct RemoteChatReply: Codable, Equatable, Hashable, Sendable {
    public var itemID: String
    public var sender: String
    public var text: String
    public var selection: Bool?
    public var fromUser: Bool?

    enum CodingKeys: String, CodingKey {
        case sender, text, selection
        case itemID = "item_id"
        case fromUser = "from_user"
    }

    public init(itemID: String, sender: String, text: String, selection: Bool? = nil, fromUser: Bool? = nil) {
        self.itemID = itemID; self.sender = sender; self.text = text; self.selection = selection; self.fromUser = fromUser
    }
}

/// Text selected in another app that went with a user message, as the Mac sends it.
public struct RemoteChatSelection: Codable, Equatable, Hashable, Sendable {
    public var appName: String
    public var windowTitle: String?
    public var text: String
    public var trimmed: Bool?

    enum CodingKeys: String, CodingKey {
        case text, trimmed
        case appName = "app_name"
        case windowTitle = "window_title"
    }

    public init(appName: String, windowTitle: String? = nil, text: String, trimmed: Bool? = nil) {
        self.appName = appName; self.windowTitle = windowTitle; self.text = text; self.trimmed = trimmed
    }

    /// The source as the Mac shows it, for example `Notes — Shopping`.
    public var sourceLabel: String {
        let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return "\(appName) — \(title)" }
        return appName
    }
}

public struct RemoteFormLine: Codable, Equatable, Hashable, Sendable {
    public var question: String
    public var answer: String
    public init(question: String, answer: String) { self.question = question; self.answer = answer }
}

/// How a row of the transcript draws. An unknown `kind` is `.unsupported` and carries whatever text the item has.
public enum RemoteChatRow: Equatable, Sendable {
    case user(String)
    case assistant(String)
    case tool(String, ok: Bool?)
    case error(String)
    /// A file sent with a message. `isImage` tells a photo from another file.
    case attachment(fileName: String, isImage: Bool)
    case form(message: String, skipped: Bool, lines: [RemoteFormLine])
    /// A system notice from IronPet. The first line is its label and the rest shows when it is expanded.
    case notice(String)
    case unsupported(String)
}

/// The paired device that sent a chat message: the id of its token on the Mac that ran the turn, `phone`, `mac` or `windows`, and its name.
public struct RemoteChatSender: Codable, Equatable, Hashable, Sendable {
    public var deviceID: String
    public var kind: String
    public var name: String

    enum CodingKeys: String, CodingKey {
        case kind, name
        case deviceID = "device_id"
    }

    public init(deviceID: String, kind: String, name: String) {
        self.deviceID = deviceID; self.kind = kind; self.name = name
    }

    /// True when another Mac sent it.
    public var isMac: Bool { kind == "mac" }
}

/// Which tool a tool row ran, who asked for it and where it ran. Every field is optional: rows saved before this existed have none,
/// and an older device drops the whole value and still shows the row. Keys are snake_case, as on the wire and in a saved thread.
public struct ToolRun: Codable, Equatable, Hashable, Sendable {
    /// The agent's own name for the tool, for example `Bash`.
    public var name: String?
    /// The node id of the device whose agent asked for the call.
    public var askedNode: String?
    /// The id of the agent that asked, as `AgentID` has it.
    public var askedAgent: String?
    /// The node id of the device that ran the call.
    public var ranNode: String?
    /// The name of the device that ran the call, as the server that ran it knew it. A chat uses it when it has no name for `ranNode`,
    /// as for a desktop client that has no node id of its own.
    public var ranName: String?

    enum CodingKeys: String, CodingKey {
        case name
        case askedNode = "asked_node"
        case askedAgent = "asked_agent"
        case ranNode = "ran_node"
        case ranName = "ran_name"
    }

    /// The id of the agent a device attributes its own calls to until the agent list exists, for a device outside this package.
    public static let defaultAgent = AgentID.default.rawValue

    public init(name: String? = nil, askedNode: String? = nil, askedAgent: String? = nil, ranNode: String? = nil, ranName: String? = nil) {
        self.name = name; self.askedNode = askedNode; self.askedAgent = askedAgent; self.ranNode = ranNode; self.ranName = ranName
    }

    /// The value as a JSON object with its set fields, as a saved Mac chat item holds it. Nil when no field is set.
    public var object: [String: String]? {
        var object: [String: String] = [:]
        if let name { object["name"] = name }
        if let askedNode { object["asked_node"] = askedNode }
        if let askedAgent { object["asked_agent"] = askedAgent }
        if let ranNode { object["ran_node"] = ranNode }
        if let ranName { object["ran_name"] = ranName }
        return object.isEmpty ? nil : object
    }

    /// The value as JSON text for a database column. Nil when no field is set.
    public var json: String? {
        guard let object, let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Reads the JSON text of a column or a saved item's `run` value. Nil when it is not an object.
    public init?(json: String) {
        guard let data = json.data(using: .utf8), let run = try? JSONDecoder().decode(ToolRun.self, from: data) else { return nil }
        self = run
    }

    /// Reads the `run` value of a saved Mac chat item, already parsed. Nil when it is not an object.
    public init?(object: Any?) {
        guard let object = object as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object),
              let run = try? JSONDecoder().decode(ToolRun.self, from: data) else { return nil }
        self = run
    }

    /// The node that ran the call when it is not the device that runs the session (`owner`, nil for a session with no owner on record).
    /// Nil when the call ran on the session's own device or when the row does not say.
    public func remoteNode(sessionOwner owner: String?) -> String? {
        guard let ranNode, ranNode != owner else { return nil }
        return ranNode
    }
}

/// The names a session view needs to say where a tool row ran: the node that runs the session and every device's name by node id.
/// Nil where a view has no session to compare with, so a direct chat with a Mac shows no label.
public struct RanOnLabels: Equatable, Sendable {
    public var sessionOwner: String?
    public var names: [String: String]
    /// What a node with no name here is called.
    public var unknownName: String

    public init(sessionOwner: String?, names: [String: String], unknownName: String = "Another device") {
        self.sessionOwner = sessionOwner; self.names = names; self.unknownName = unknownName
    }

    /// "Ran on <device name>" for a row that ran on a device other than the session's own. Nil for any other row.
    public func label(_ run: ToolRun?) -> String? {
        guard let node = run?.remoteNode(sessionOwner: sessionOwner) else { return nil }
        return "Ran on \(names[node] ?? run?.ranName.flatMap { $0.isEmpty ? nil : $0 } ?? unknownName)"
    }
}

/// The view of a widget on a chat message. The script and its data stay on the Mac: a click sends the handler id and the revision
/// back, and the Mac runs the script.
public struct RemoteChatWidget: Codable, Equatable, Hashable, Sendable {
    public var tree: DashboardNode
    public var title: String?
    /// Goes up by one each time a click changes the widget. A click names the revision it saw.
    public var revision: Int

    public init(tree: DashboardNode, title: String? = nil, revision: Int = 0) {
        self.tree = tree; self.title = title; self.revision = revision
    }
}

/// The body of `POST /v1/chat/threads/:id/items/:item/widget/click`.
public struct ChatWidgetClickRequest: Codable, Equatable, Sendable {
    /// The handler id a node named in `action` or `submit`.
    public var handler: String
    /// The text of an input, or `true` or `false` for a toggle, as the dashboards send it. Nil for a click.
    public var value: String?
    /// The widget's revision the client drew.
    public var revision: Int

    public init(handler: String, value: String? = nil, revision: Int) {
        self.handler = handler; self.value = value; self.revision = revision
    }
}

/// What a widget click did. `widget` is the widget as it is now, which the client draws in place of its own. A prompt is already sent
/// by the Mac. `effects` lists what the client does itself, such as `open` with a link. `problem` says why the click did nothing, or
/// what failed, in words to show.
public struct RemoteChatWidgetClick: Codable, Equatable, Sendable {
    public var widget: RemoteChatWidget
    public var effects: [RemoteDashboardEffect]
    public var problem: String?

    public init(widget: RemoteChatWidget, effects: [RemoteDashboardEffect] = [], problem: String? = nil) {
        self.widget = widget; self.effects = effects; self.problem = problem
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        widget = try c.decode(RemoteChatWidget.self, forKey: .widget)
        effects = (try? c.decodeIfPresent([RemoteDashboardEffect].self, forKey: .effects)) ?? []
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
    }

    enum CodingKeys: String, CodingKey { case widget, effects, problem }
}

public struct RemoteChatItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    /// `user`, `assistant`, `tool`, `error`, `screenshot` or `form` today. The Mac may add more.
    public var kind: String
    public var date: Date?
    /// The order the Mac created the message in, finer than `date`. Nil from an older Mac and for old messages.
    public var order: Int64?
    /// The client a user message came from: `ios`, `telegram`, `voice`... Nil for the Mac.
    public var origin: String?
    /// The paired device that sent a user message, with its kind and name. Nil for a message typed on the Mac and from an older Mac.
    public var sender: RemoteChatSender?
    public var reply: RemoteChatReply?
    /// The selection from another app that went with this message. Nil on older Macs.
    public var selection: RemoteChatSelection?
    public var text: String?
    public var ok: Bool?
    public var fileName: String?
    public var isImage: Bool?
    public var skipped: Bool?
    public var lines: [RemoteFormLine]?
    /// The tool, asking node and agent, and running node of a tool row. Nil from an older Mac and for old rows.
    public var run: ToolRun?
    /// The widget an `assistant` message carries: the view to draw under its text. `text` is the version for a client that does not draw
    /// widgets. Nil from an older Mac, for a message without one and when the value cannot be read.
    public var widget: RemoteChatWidget?

    enum CodingKeys: String, CodingKey {
        case id, kind, date, order, origin, sender, reply, selection, text, ok, skipped, lines, run, widget
        case fileName = "file_name"
        case isImage = "is_image"
    }

    public init(id: String, kind: String, date: Date? = nil, order: Int64? = nil, origin: String? = nil, reply: RemoteChatReply? = nil, selection: RemoteChatSelection? = nil, text: String? = nil,
                ok: Bool? = nil, fileName: String? = nil, isImage: Bool? = nil, skipped: Bool? = nil, lines: [RemoteFormLine]? = nil,
                sender: RemoteChatSender? = nil, run: ToolRun? = nil, widget: RemoteChatWidget? = nil) {
        self.sender = sender; self.run = run; self.widget = widget
        self.id = id; self.kind = kind; self.date = date; self.order = order; self.origin = origin; self.reply = reply; self.selection = selection; self.text = text; self.ok = ok
        self.fileName = fileName; self.isImage = isImage; self.skipped = skipped; self.lines = lines
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        // A date this app cannot read must not hide the message.
        date = try? c.decodeIfPresent(Date.self, forKey: .date)
        order = try? c.decodeIfPresent(Int64.self, forKey: .order)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        sender = try? c.decodeIfPresent(RemoteChatSender.self, forKey: .sender)
        reply = try? c.decodeIfPresent(RemoteChatReply.self, forKey: .reply)
        selection = try? c.decodeIfPresent(RemoteChatSelection.self, forKey: .selection)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok)
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName)
        isImage = try c.decodeIfPresent(Bool.self, forKey: .isImage)
        skipped = try c.decodeIfPresent(Bool.self, forKey: .skipped)
        lines = try? c.decodeIfPresent([RemoteFormLine].self, forKey: .lines)
        run = try? c.decodeIfPresent(ToolRun.self, forKey: .run)
        // A widget this app cannot read leaves the message with its text.
        widget = try? c.decodeIfPresent(RemoteChatWidget.self, forKey: .widget)
    }

    public var row: RemoteChatRow {
        switch kind {
        case "user": return .user(text ?? "")
        case "assistant": return .assistant(text ?? "")
        case "tool": return .tool(text ?? "", ok: ok)
        case "error": return .error(text ?? "")
        case "screenshot": return .attachment(fileName: fileName ?? "file", isImage: isImage ?? true)
        case "form": return .form(message: text ?? "", skipped: skipped ?? false, lines: lines ?? [])
        case "notice": return .notice(text ?? "")
        default: return .unsupported(text ?? "")
        }
    }

    /// True for a message the user can reply to: what a person or the agent wrote.
    public var canReply: Bool { kind == "user" || kind == "assistant" }
}

public struct RemoteApproval: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    /// The agent that is asking, and its name. Nil from a Mac from before several agents, and for a request that belongs to no chat.
    public var agentId: String?
    public var agentName: String?
    /// The device that runs the tool, for a call to a tool of another device. Nil for a tool of the device that asks.
    public var runsOn: String?
    /// True when the card offers "Always allow" for this request. Only the phone's own agent sets it; a Mac never does.
    public var canAlwaysAllow: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, detail
        case agentId = "agent_id"
        case agentName = "agent_name"
        case runsOn = "runs_on"
        case canAlwaysAllow = "can_always_allow"
    }

    public init(id: String, title: String, detail: String = "", agentId: String? = nil, agentName: String? = nil, runsOn: String? = nil, canAlwaysAllow: Bool? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.agentId = agentId; self.agentName = agentName; self.runsOn = runsOn
        self.canAlwaysAllow = canAlwaysAllow
    }
}

public struct RemoteFormOption: Codable, Equatable, Hashable, Sendable {
    public var value: String
    public var title: String
    public var detail: String
    public init(value: String, title: String, detail: String = "") { self.value = value; self.title = title; self.detail = detail }
}

public struct RemoteFormField: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    public var required: Bool
    /// `single`, `multi`, `text`, `number` or `boolean`.
    public var type: String
    public var integer: Bool?
    public var options: [RemoteFormOption]?

    public init(id: String, title: String = "", detail: String = "", required: Bool = false, type: String, integer: Bool? = nil, options: [RemoteFormOption]? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.required = required; self.type = type; self.integer = integer; self.options = options
    }
}

/// What has been entered for a field: a string (a choice, text or a number), a list of choices or a yes or no.
public enum RemoteFormAnswer: Codable, Equatable, Hashable, Sendable {
    case text(String)
    case list([String])
    case flag(Bool)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let flag = try? c.decode(Bool.self) { self = .flag(flag) }
        else if let list = try? c.decode([String].self) { self = .list(list) }
        else { self = .text(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .text(let text): try c.encode(text)
        case .list(let list): try c.encode(list)
        case .flag(let flag): try c.encode(flag)
        }
    }
}

public struct RemoteForm: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var message: String
    public var fields: [RemoteFormField]
    public var answers: [String: RemoteFormAnswer]
    public var canSubmit: Bool
    /// The agent that is asking, and its name. Nil from a Mac from before several agents.
    public var agentId: String?
    public var agentName: String?

    enum CodingKeys: String, CodingKey {
        case id, message, fields, answers
        case canSubmit = "can_submit"
        case agentId = "agent_id"
        case agentName = "agent_name"
    }

    public init(id: String, message: String, fields: [RemoteFormField], answers: [String: RemoteFormAnswer] = [:], canSubmit: Bool = false,
                agentId: String? = nil, agentName: String? = nil) {
        self.id = id; self.message = message; self.fields = fields; self.answers = answers; self.canSubmit = canSubmit
        self.agentId = agentId; self.agentName = agentName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        fields = try c.decodeIfPresent([RemoteFormField].self, forKey: .fields) ?? []
        answers = try c.decodeIfPresent([String: RemoteFormAnswer].self, forKey: .answers) ?? [:]
        canSubmit = try c.decodeIfPresent(Bool.self, forKey: .canSubmit) ?? false
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId)
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName)
    }

    /// The fields grouped into pages, one page per question, the same way the Mac groups them.
    public var pages: [[RemoteFormField]] {
        ElicitationPaging.pages(ids: fields.map(\.id)).map { $0.map { fields[$0] } }
    }

    /// The first page with a required field that has no answer, or nil when every required field is answered.
    /// `typed` holds text that was entered but not sent yet and wins over `answers`.
    public func firstIncompletePage(typed: [String: String] = [:]) -> Int? {
        pages.firstIndex { page in
            page.contains { field in
                guard field.required else { return false }
                if let text = typed[field.id] { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                switch answers[field.id] {
                case .text(let text)?: return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case .list(let list)?: return list.isEmpty
                case .flag?: return false
                case nil: return true
                }
            }
        }
    }
}

/// A message waiting for the agent to finish its turn.
public struct RemoteQueued: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var text: String
    public var fileCount: Int
    public var fromMac: Bool

    enum CodingKeys: String, CodingKey {
        case id, text
        case fileCount = "file_count"
        case fromMac = "from_mac"
    }

    public init(id: String, text: String, fileCount: Int = 0, fromMac: Bool = false) {
        self.id = id; self.text = text; self.fileCount = fileCount; self.fromMac = fromMac
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        fileCount = try c.decodeIfPresent(Int.self, forKey: .fileCount) ?? 0
        fromMac = try c.decodeIfPresent(Bool.self, forKey: .fromMac) ?? false
    }
}

public struct RemoteChatAgent: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// What the chat settings offer, and what is chosen now.
public struct RemoteChatOptions: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Hashable, Identifiable, Sendable {
        public var id: String
        public var name: String
        /// What the choice does, for a mode. Nil for an agent, model or folder.
        public var detail: String?
        public init(id: String, name: String, detail: String? = nil) { self.id = id; self.name = name; self.detail = detail }
    }

    public var agents: [Choice]
    public var models: [Choice]
    /// The Mac's recent folders. An id is the path the Mac takes back.
    public var folders: [Choice]
    /// The folder the chat works in, or nil for no project.
    public var folder: String?
    /// The permission modes the agent advertises, in the agent's order. Empty when the agent has none, or no session has started.
    public var modes: [Choice]
    /// The id of the mode in force, one of `modes`.
    public var mode: String?

    enum CodingKeys: String, CodingKey { case agents, models, folders, folder, modes, mode }

    public init(agents: [Choice] = [], models: [Choice] = [], folders: [Choice] = [], folder: String? = nil, modes: [Choice] = [], mode: String? = nil) {
        self.agents = agents; self.models = models; self.folders = folders; self.folder = folder; self.modes = modes; self.mode = mode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agents = try c.decodeIfPresent(Lossy<Choice>.self, forKey: .agents)?.elements ?? []
        models = try c.decodeIfPresent(Lossy<Choice>.self, forKey: .models)?.elements ?? []
        folders = try c.decodeIfPresent(Lossy<Choice>.self, forKey: .folders)?.elements ?? []
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        modes = try c.decodeIfPresent(Lossy<Choice>.self, forKey: .modes)?.elements ?? []
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
    }
}

/// One change to the chat settings. Leave a field out to keep it.
public struct RemoteChatOptionsChange: Equatable, Sendable {
    public var agent: String?
    /// `.some(nil)` returns to the agent's default model.
    public var model: String??
    public var folder: String?
    public var noProject = false
    /// The id of one of the agent's modes.
    public var mode: String?

    public init(agent: String? = nil, model: String?? = nil, folder: String? = nil, noProject: Bool = false, mode: String? = nil) {
        self.agent = agent; self.model = model; self.folder = folder; self.noProject = noProject; self.mode = mode
    }

    var json: [String: Any] {
        var body: [String: Any] = [:]
        if let agent { body["agent"] = agent }
        if let model { body["model"] = model ?? NSNull() }
        if let folder { body["folder"] = folder }
        if noProject { body["no_project"] = true }
        if let mode { body["mode"] = mode }
        return body
    }
}

/// A list that skips an element that cannot be decoded instead of failing the whole list.
struct Lossy<Element: Decodable>: Decodable {
    var elements: [Element]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) { result.append(element) } else { _ = try? container.decode(DiscardedValue.self) }
        }
        elements = result
    }

    private struct DiscardedValue: Decodable {}
}

/// The answer to a read that sent the ETag of the chat the phone saved: the Mac's `304` (nothing changed), or the chat and its new ETag.
public enum ChatRead: Equatable, Sendable {
    case notModified
    case snapshot(RemoteChatSnapshot, etag: String?)
}

/// `GET /v1/chat/current`.
public struct RemoteChatSnapshot: Codable, Equatable, Sendable {
    public var threadID: String?
    public var title: String
    /// `idle`, `running`, `done` or `failed`.
    public var state: String
    public var running: Bool
    public var activity: String?
    /// When the running turn started, so the phone shows the same elapsed time the Mac does.
    public var runStarted: Date?
    public var folderLabel: String
    public var agent: RemoteChatAgent
    public var model: String?
    /// Something only the Mac can do, such as choosing a folder or signing in.
    public var notice: String?
    public var items: [RemoteChatItem]
    /// Whether older messages exist before `items`. Set only for a paged read; nil from a Mac that sends the whole thread.
    public var hasMore: Bool?
    /// Where this answer stands in the Mac's event stream: the launch (`epoch`) and the last event (`seq`). A later read sends them as
    /// `epoch` and `after` and gets only what changed. Nil from a Mac that does not send them.
    public var epoch: String?
    public var seq: Int?
    /// True when `items` holds only the messages that changed after the cursor sent, not a page of the thread.
    public var delta: Bool?
    /// True when the Mac could not honour the cursor and `items` is the newest page, as for a read with no cursor.
    public var reset: Bool?
    public var approvals: [RemoteApproval]
    public var forms: [RemoteForm]
    public var queue: [RemoteQueued]
    /// The Mac's background work list. Empty from a Mac that does not send it.
    public var background: [RemoteBackgroundItem]
    public var options: RemoteChatOptions

    enum CodingKeys: String, CodingKey {
        case title, state, running, activity, agent, model, notice, items, approvals, forms, queue, background, options, epoch, seq, delta, reset
        case runStarted = "run_started"
        case threadID = "thread_id"
        case folderLabel = "folder_label"
        case hasMore = "has_more"
    }

    public init(threadID: String? = nil, title: String = "New chat", state: String = "idle", running: Bool = false, activity: String? = nil,
                folderLabel: String = "demo-app", agent: RemoteChatAgent = RemoteChatAgent(id: "claude", name: "Claude Code"), model: String? = nil,
                runStarted: Date? = nil, notice: String? = nil, items: [RemoteChatItem] = [], approvals: [RemoteApproval] = [], forms: [RemoteForm] = [], queue: [RemoteQueued] = [], background: [RemoteBackgroundItem] = [],
                options: RemoteChatOptions = RemoteChatOptions()) {
        self.options = options
        self.threadID = threadID; self.title = title; self.state = state; self.running = running; self.activity = activity
        self.runStarted = runStarted
        self.folderLabel = folderLabel; self.agent = agent; self.model = model; self.notice = notice; self.items = items
        self.approvals = approvals; self.forms = forms; self.queue = queue; self.background = background
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadID = try c.decodeIfPresent(String.self, forKey: .threadID)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "New chat"
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "idle"
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        activity = try c.decodeIfPresent(String.self, forKey: .activity)
        runStarted = try? c.decodeIfPresent(Date.self, forKey: .runStarted)
        folderLabel = try c.decodeIfPresent(String.self, forKey: .folderLabel) ?? ""
        agent = try c.decodeIfPresent(RemoteChatAgent.self, forKey: .agent) ?? RemoteChatAgent(id: "", name: "Agent")
        model = try c.decodeIfPresent(String.self, forKey: .model)
        notice = try c.decodeIfPresent(String.self, forKey: .notice)
        items = try c.decodeIfPresent(Lossy<RemoteChatItem>.self, forKey: .items)?.elements ?? []
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore)
        epoch = try c.decodeIfPresent(String.self, forKey: .epoch)
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        delta = try c.decodeIfPresent(Bool.self, forKey: .delta)
        reset = try c.decodeIfPresent(Bool.self, forKey: .reset)
        approvals = try c.decodeIfPresent(Lossy<RemoteApproval>.self, forKey: .approvals)?.elements ?? []
        forms = try c.decodeIfPresent(Lossy<RemoteForm>.self, forKey: .forms)?.elements ?? []
        queue = try c.decodeIfPresent(Lossy<RemoteQueued>.self, forKey: .queue)?.elements ?? []
        background = try c.decodeIfPresent(Lossy<RemoteBackgroundItem>.self, forKey: .background)?.elements ?? []
        options = (try? c.decodeIfPresent(RemoteChatOptions.self, forKey: .options)) ?? RemoteChatOptions()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(threadID, forKey: .threadID)
        try c.encode(title, forKey: .title)
        try c.encode(state, forKey: .state)
        try c.encode(running, forKey: .running)
        try c.encodeIfPresent(activity, forKey: .activity)
        try c.encodeIfPresent(runStarted, forKey: .runStarted)
        try c.encode(folderLabel, forKey: .folderLabel)
        try c.encode(agent, forKey: .agent)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(notice, forKey: .notice)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(hasMore, forKey: .hasMore)
        try c.encodeIfPresent(epoch, forKey: .epoch)
        try c.encodeIfPresent(seq, forKey: .seq)
        try c.encodeIfPresent(delta, forKey: .delta)
        try c.encodeIfPresent(reset, forKey: .reset)
        try c.encode(approvals, forKey: .approvals)
        try c.encode(forms, forKey: .forms)
        try c.encode(queue, forKey: .queue)
        if !background.isEmpty { try c.encode(background, forKey: .background) }
        try c.encode(options, forKey: .options)
    }
}

/// A device as a session list labels it: its name and an SF Symbol for its kind (sync step 4).
public struct RemoteDeviceLabel: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var symbol: String

    public init(name: String, symbol: String) { self.name = name; self.symbol = symbol }
}

/// The device that runs a thread synced to the Mac from another device. Its name and symbol are missing from a Mac that does not
/// know the device.
public struct RemoteThreadOwner: Codable, Equatable, Hashable, Sendable {
    public var node: String
    public var name: String?
    public var symbol: String?

    public init(node: String, name: String? = nil, symbol: String? = nil) { self.node = node; self.name = name; self.symbol = symbol }
}

/// A saved thread in the list.
public struct RemoteChatThread: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var folderLabel: String
    public var updated: Date
    public var agent: String
    public var automationName: String?
    public var voice: Bool?
    /// The device whose open chat this thread is, for the label in the list. Nil for any other thread and from a Mac before sync step 4.
    public var device: RemoteDeviceLabel?
    /// The device that runs the thread when it is not the Mac's own. The phone only reads such a thread from the Mac's thread list (decision 7).
    public var owner: RemoteThreadOwner?

    /// The Mac runs this thread, so the phone can open it there and chat in it.
    public var isMacOwn: Bool { owner == nil }

    enum CodingKeys: String, CodingKey {
        case id, title, updated, agent, voice, device, owner
        case folderLabel = "folder_label"
        case automationName = "automation_name"
    }

    public init(id: String, title: String, folderLabel: String = "", updated: Date = Date(timeIntervalSince1970: 1_700_000_000), agent: String = "claude",
                automationName: String? = nil, voice: Bool? = nil, device: RemoteDeviceLabel? = nil, owner: RemoteThreadOwner? = nil) {
        self.id = id; self.title = title; self.folderLabel = folderLabel; self.updated = updated; self.agent = agent
        self.automationName = automationName; self.voice = voice; self.device = device; self.owner = owner
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Chat"
        folderLabel = try c.decodeIfPresent(String.self, forKey: .folderLabel) ?? ""
        updated = try c.decode(Date.self, forKey: .updated)
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? ""
        automationName = try c.decodeIfPresent(String.self, forKey: .automationName)
        voice = try c.decodeIfPresent(Bool.self, forKey: .voice)
        device = try? c.decodeIfPresent(RemoteDeviceLabel.self, forKey: .device)
        owner = try? c.decodeIfPresent(RemoteThreadOwner.self, forKey: .owner)
    }
}

public struct ChatThreadListResponse: Codable, Equatable, Sendable {
    public var threads: [RemoteChatThread]
    public init(threads: [RemoteChatThread]) { self.threads = threads }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threads = try c.decodeIfPresent(Lossy<RemoteChatThread>.self, forKey: .threads)?.elements ?? []
    }

    enum CodingKeys: String, CodingKey { case threads }
}

/// `GET /v1/chat/threads/:id`: a thread with its items, to read.
public struct RemoteChatThreadDetail: Codable, Equatable, Sendable {
    public var thread: RemoteChatThread
    public var items: [RemoteChatItem]
    /// True when older messages exist than the page holds. Nil from a Mac that does not page, which sent the whole thread.
    public var hasMore: Bool?

    public init(thread: RemoteChatThread, items: [RemoteChatItem], hasMore: Bool? = nil) { self.thread = thread; self.items = items; self.hasMore = hasMore }

    public init(from decoder: Decoder) throws {
        thread = try RemoteChatThread(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent(Lossy<RemoteChatItem>.self, forKey: .items)?.elements ?? []
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore)
    }

    public func encode(to encoder: Encoder) throws {
        try thread.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(hasMore, forKey: .hasMore)
    }

    enum CodingKeys: String, CodingKey { case items; case hasMore = "has_more" }
}

/// What a message went into: `sent` started a turn, `queued` waits for the running one, `to_job` went to a background job.
public struct RemoteSendResult: Codable, Equatable, Sendable {
    public var outcome: String
    /// The session the message went into, for a send by session id.
    public var threadID: String?
    /// The user message the send made, when it started a turn. Only a send with a client id by session id names it.
    public var itemID: String?

    enum CodingKeys: String, CodingKey {
        case outcome
        case threadID = "thread_id"
        case itemID = "item_id"
    }

    public init(outcome: String, threadID: String? = nil, itemID: String? = nil) {
        self.outcome = outcome; self.threadID = threadID; self.itemID = itemID
    }
}

public struct RemoteUpload: Codable, Equatable, Sendable {
    public var id: String
    public var fileName: String
    /// The name the file has on the Mac, which a `screenshot` item shows as its `file_name`. It lets the phone match its own photo.
    public var storedName: String?
    public var bytes: Int

    enum CodingKeys: String, CodingKey {
        case id, bytes
        case fileName = "file_name"
        case storedName = "stored_name"
    }

    public init(id: String, fileName: String, storedName: String? = nil, bytes: Int) {
        self.id = id; self.fileName = fileName; self.storedName = storedName; self.bytes = bytes
    }
}

/// The quote a message carries: the item it answers, and the part the user selected when they did not mean all of it.
public struct RemoteReplyRef: Equatable, Hashable, Sendable {
    public var itemID: String
    public var selectionText: String?
    public init(itemID: String, selectionText: String? = nil) { self.itemID = itemID; self.selectionText = selectionText }
}
