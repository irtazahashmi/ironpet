import Foundation

// User-defined dashboards on the wire. The Mac runs a dashboard's script and sends the phone the finished view, a tree of these
// nodes, so the phone draws it with native components and never runs the script. Keys are the snake_case ones `RemoteWire` writes.

/// One element of a dashboard's view. `type` is one of `column`, `row`, `card`, `text`, `stat`, `list`, `item`, `table`,
/// `chart`, `button`, `divider`, `markdown`, `web`, `terminal`, `textfield`, `search`, `securefield`, `sheet`, `image`, `progress`, `toggle`, `picker`, `datepicker`, `stepper`, `slider`, `tabs`, `more`, `range`. A client draws the types it knows and skips the rest, so a newer Mac can add one.
public struct DashboardNode: Codable, Equatable, Hashable, Sendable {
    public var type: String
    /// The identity of this node among its siblings, set by the script's `key` option. A client keeps a node's state with its key when siblings are inserted or removed before it. Nil means the position is the identity. An older client ignores the key.
    public var key: String?
    /// The content of a `text`, the title of `tabs`, the label of a `range`, the markdown source of a `markdown`, or the title of a `card`, `chart`, `item` or `sheet`.
    public var text: String?
    /// `title`, `heading`, `caption` or `code` for a `text`. `scroll` for a `row` that scrolls sideways at the natural width of its children.
    public var style: String?
    /// The label of a `stat` or a `button`.
    public var label: String?
    /// The number or short value of a `stat`.
    public var value: String?
    public var caption: String?
    /// `good`, `warn`, `bad` or `info`. Nil is the neutral colour.
    public var tone: String?
    /// A short tag on an `item`, such as "Draft" or "#376".
    public var badge: String?
    /// An SF Symbol name on a `button` or an `item`.
    public var symbol: String?
    /// Table column headings.
    public var columns: [String]?
    public var rows: [[String]]?
    /// The values of a `chart`, drawn in order, and the label under each one. For a `range`: the low and high end of the filled part, with `min` and `max` the ends of the track and `text` its label.
    public var points: [Double]?
    public var labels: [String]?
    /// `line` or `bar`.
    public var chart: String?
    /// The id of the handler a click runs, or for a `textfield` or `search` the one that runs on each change. A client sends it back to `dashboards.click`. Nil means the element does nothing. On a `sheet` it is the handler that runs when the person dismisses it; a `sheet` node exists only while the sheet is open.
    /// The `value` of a `textfield` or `search` is the text it shows.
    public var action: String?
    public var children: [DashboardNode]?
    /// The grey text of an empty `textfield` or `search`.
    public var placeholder: String?
    /// The id of the handler that runs when the person submits a `textfield` or `search`. `action` is the one that runs on each change. A client sends the text next to the id.
    public var submit: String?
    /// True takes an equal share of the leftover main-axis space (CSS `flex: 1`) in a `row` or `column`. Nil means natural size, except a `stat` in a `row`, which grows unless this is false.
    public var grow: Bool?
    /// The HTML a `web` node shows.
    public var html: String?
    /// The height in points of a `web` node. Nil sizes it to its content, up to `DashboardWeb.maxHeight`.
    public var height: Double?
    /// The argv a `terminal` node runs in a pseudo-terminal. No shell is involved.
    public var command: [String]?
    /// Whether the user approved this `terminal` node's command. Nil on other nodes. A node that is not approved never starts a process.
    public var approved: Bool?
    /// The address of an `image`. The Mac sets it only for a host in the dashboard's `network` capability, so a client loads it as it is.
    public var url: String?
    /// A file of an `image` inside the dashboard's own folder, relative to it. Only the Mac reads it. The `text` of the node is the alt text a client shows when it cannot draw the image.
    public var path: String?
    /// How far a `progress` is, from 0 to 1. Nil is the indeterminate form.
    public var fraction: Double?
    /// The actions of an `item`: a swipe on the iPhone, the right-click menu on the Mac. Nil or empty means none. An older client ignores the key.
    public var actions: [DashboardItemAction]?
    /// The check circle of an `item`, drawn before its symbol and title as its own tap target. Nil means none. An older client ignores the key.
    public var check: DashboardItemCheck?
    /// The choices of a `picker`. Its `style` is `menu` or `segmented`. The options of `tabs`, one child each.
    public var options: [String]?
    /// The limits of a `stepper` or `slider`, and the size of one step. Nil means no limit, or, for `step`, a continuous `slider`.
    /// The `value` of a `toggle` is `true` or `false`, of a `stepper` or `slider` a number, and of a `datepicker` an ISO date (`2026-12-24`).
    /// A client sends the new value as a string to the id in `action`.
    public var min: Double?
    public var max: Double?
    public var step: Double?
    /// What shows when the pointer rests on the node (a long press on the iPhone). Allowed on `stat`, `button`, `text`, `image` and `item`. The Mac keeps only `column`, `row`, `text`, `markdown`, `image`, `stat`, `button`, `divider` and `spacer` inside it. An older client ignores the key.
    public var tooltip: DashboardNodeBox?
    /// One tooltip per `chart` point or `table` row, in order, with nil where an entry has none. An older client ignores the key.
    public var tooltips: [DashboardNode?]?
    /// For a `more`: how many children show before the "Show more" button. For a `textfield`: the number of lines it shows when empty, from 1 to 20. Nil is a one-line field. Return submits, Option-Return inserts a newline on the Mac.
    public var lines: Int?
    /// For a `sheet`: nodes pinned below the scrolling `children`, at the bottom right, usually buttons. Nil means no footer.
    public var footer: [DashboardNode]?
    /// The widest this `column` or `row` gets, in points (CSS `max-width`). Ignored unless above 0. An older client ignores the key.
    public var maxWidth: Double?
    /// `center` centers the element in a column parent or on the page (CSS `align-self`). Anything else is the leading edge. An older client ignores the key.
    public var alignSelf: String?

    /// `maxWidth` when it is a finite number above 0, else nil. A value from another Mac may be 0 or negative.
    public var layoutMaxWidth: Double? {
        guard let maxWidth, maxWidth.isFinite, maxWidth > 0 else { return nil }
        return maxWidth
    }

    /// True when `alignSelf` is `center`.
    public var centersSelf: Bool { alignSelf == "center" }

    public init(type: String, text: String? = nil, style: String? = nil, label: String? = nil, value: String? = nil, caption: String? = nil,
                tone: String? = nil, badge: String? = nil, symbol: String? = nil, columns: [String]? = nil, rows: [[String]]? = nil,
                points: [Double]? = nil, labels: [String]? = nil, chart: String? = nil, action: String? = nil, children: [DashboardNode]? = nil, placeholder: String? = nil, submit: String? = nil, grow: Bool? = nil, html: String? = nil, height: Double? = nil,
                command: [String]? = nil, approved: Bool? = nil,
                url: String? = nil, path: String? = nil, fraction: Double? = nil,
                actions: [DashboardItemAction]? = nil, options: [String]? = nil, min: Double? = nil, max: Double? = nil, step: Double? = nil,
                tooltip: DashboardNode? = nil, tooltips: [DashboardNode?]? = nil, lines: Int? = nil, footer: [DashboardNode]? = nil,
                check: DashboardItemCheck? = nil, key: String? = nil, maxWidth: Double? = nil, alignSelf: String? = nil) {
        self.maxWidth = maxWidth; self.alignSelf = alignSelf
        self.key = key
        self.lines = lines; self.footer = footer
        self.check = check
        self.tooltip = tooltip.map(DashboardNodeBox.init); self.tooltips = tooltips
        self.actions = actions
        self.options = options; self.min = min; self.max = max; self.step = step
        self.type = type; self.text = text; self.style = style; self.label = label; self.value = value; self.caption = caption
        self.tone = tone; self.badge = badge; self.symbol = symbol; self.columns = columns; self.rows = rows; self.points = points
        self.labels = labels; self.chart = chart; self.action = action; self.children = children; self.placeholder = placeholder; self.submit = submit; self.grow = grow
        self.html = html; self.height = height; self.command = command; self.approved = approved
        self.url = url; self.path = path; self.fraction = fraction
    }
}

/// A node held by another node. `DashboardNode` is a struct and cannot contain itself, so a tooltip sits in this box. It encodes as
/// the plain node object, so the wire key `tooltip` holds `{...}`.
public final class DashboardNodeBox: Codable, Equatable, Hashable, Sendable {
    public let node: DashboardNode

    public init(_ node: DashboardNode) { self.node = node }

    public convenience init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(DashboardNode.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(node)
    }

    public static func == (lhs: DashboardNodeBox, rhs: DashboardNodeBox) -> Bool { lhs.node == rhs.node }
    public func hash(into hasher: inout Hasher) { hasher.combine(node) }
}

/// One action of an `item`. `action` is the id of the handler a client sends to `dashboards.click`.
public struct DashboardItemAction: Codable, Equatable, Hashable, Sendable {
    public var label: String
    /// `good`, `warn`, `bad` or `info`. `bad` is destructive red.
    public var tone: String?
    /// An SF Symbol name.
    public var symbol: String?
    public var action: String?

    public init(label: String, tone: String? = nil, symbol: String? = nil, action: String? = nil) {
        self.label = label; self.tone = tone; self.symbol = symbol; self.action = action
    }
}

/// The check circle of an `item`. `action` is the id of the handler a client sends to `dashboards.click` when the circle is tapped.
public struct DashboardItemCheck: Codable, Equatable, Hashable, Sendable {
    public var checked: Bool
    public var action: String?

    public init(checked: Bool, action: String? = nil) {
        self.checked = checked; self.action = action
    }
}

/// One thing a dashboard asks to do, as the approval sheet lists it.
public struct RemoteDashboardCapability: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// `run`, `network`, `read`, `write` or `prompt`.
    public var kind: String
    public var title: String
    public var detail: String
    /// Not approved yet. The sheet marks these "New" when the dashboard was approved before.
    public var isNew: Bool

    public var id: String { kind }

    enum CodingKeys: String, CodingKey {
        case kind, title, detail
        case isNew = "is_new"
    }

    public init(kind: String, title: String, detail: String, isNew: Bool = false) {
        self.kind = kind; self.title = title; self.detail = detail; self.isNew = isNew
    }
}

/// The words of the decision on a pending dashboard, shared by the Mac's "Add dashboard" sheet and the phone's card so both ask the same thing.
/// An edit is a dashboard the user decided on before that now asks for something new.
public struct DashboardApprovalCopy: Equatable, Sendable {
    public let isEdit: Bool
    public let title: String
    public let intro: String
    public let denyLine: String

    public init(_ dashboard: RemoteDashboard, decidedBefore: Bool) {
        isEdit = decidedBefore && dashboard.capabilities.contains(where: \.isNew)
        title = isEdit ? "Allow more for \"\(dashboard.title)\"?" : "Add dashboard \"\(dashboard.title)\"?"
        intro = isEdit ? "This dashboard's code changed and it now asks for more. The other capabilities were approved before."
            : "The pet made this dashboard. It runs only what you allow here. Until you approve, none of it runs."
        denyLine = isEdit ? "Deny keeps what you approved before. The new capabilities stay off." : "Deny adds the dashboard with none of these."
    }
}

/// The words of the Capabilities sheet of a dashboard nothing waits on: what it may do and whether that is allowed. The desktop app
/// uses the same words.
public struct DashboardCapabilitiesCopy: Equatable, Sendable {
    public let title: String
    public let status: String

    public init(_ dashboard: RemoteDashboard) {
        title = "What \"\(dashboard.title)\" may do"
        if dashboard.capabilities.isEmpty {
            status = "It asks for nothing."
        } else if dashboard.hasDenied {
            status = "You refused some of this. The rest is allowed. Ask again to decide once more."
        } else {
            status = "All of this is allowed. Ask again to decide once more."
        }
    }
}

/// A dashboard in the list: what the sidebar row or the More tab shows.
public struct RemoteDashboard: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    /// An SF Symbol name.
    public var icon: String
    /// A system colour name: `blue`, `indigo`, `purple`, `pink`, `red`, `orange`, `yellow`, `green`, `teal` or `gray`.
    public var color: String
    public var showsCount: Bool
    /// The number on the icon. Nil when the dashboard shows none or has none yet.
    public var count: Int?
    /// `approved`, or `pending` while something it declares waits for the user.
    public var approval: String
    public var capabilities: [RemoteDashboardCapability]
    /// What waits for a decision, one token per permission (`run:herdr-app do agent.focus`), sorted. A phone sends this list back with
    /// Approve or Deny, and the Mac refuses it when the list is no longer the pending one.
    public var pendingTokens: [String]
    /// False until the user was asked once: the request is to add the dashboard. True: an edit asks for more.
    public var decided: Bool
    /// The node (`node_...`) of the Mac that runs the dashboard: its script, timers and storage. Nil from a Mac older than the host
    /// field, and for a dashboard whose host is not set yet, which runs where it is.
    public var host: String?
    /// The host's name for a viewer's notice. Nil when this Mac is the host or does not know the name.
    public var hostName: String?
    /// The user refused at least one capability this dashboard declares. Absent from a Mac older than the field.
    public var hasDenied: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, icon, color, count, approval, capabilities, decided, host
        case hasDenied = "has_denied"
        case showsCount = "shows_count"
        case pendingTokens = "pending_tokens"
        case hostName = "host_name"
    }

    public init(id: String, title: String, icon: String, color: String = "blue", showsCount: Bool = false, count: Int? = nil,
                approval: String = "approved", capabilities: [RemoteDashboardCapability] = [], pendingTokens: [String] = [], decided: Bool = true,
                host: String? = nil, hostName: String? = nil, hasDenied: Bool = false) {
        self.hasDenied = hasDenied
        self.id = id; self.title = title; self.icon = icon; self.color = color; self.showsCount = showsCount; self.count = count
        self.approval = approval; self.capabilities = capabilities; self.pendingTokens = pendingTokens; self.decided = decided
        self.host = host; self.hostName = hostName
    }

    /// A Mac older than this phone sends neither field. Its list is then not decidable here.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        icon = try c.decode(String.self, forKey: .icon)
        color = try c.decode(String.self, forKey: .color)
        showsCount = try c.decode(Bool.self, forKey: .showsCount)
        count = try c.decodeIfPresent(Int.self, forKey: .count)
        approval = try c.decode(String.self, forKey: .approval)
        capabilities = try c.decode([RemoteDashboardCapability].self, forKey: .capabilities)
        pendingTokens = try c.decodeIfPresent([String].self, forKey: .pendingTokens) ?? []
        decided = try c.decodeIfPresent(Bool.self, forKey: .decided) ?? true
        host = try c.decodeIfPresent(String.self, forKey: .host)
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName)
        hasDenied = try c.decodeIfPresent(Bool.self, forKey: .hasDenied) ?? false
    }

    /// The phone may offer Approve and Deny: something is pending and the Mac sent the list to decide on.
    public var canDecide: Bool { approval == "pending" && !pendingTokens.isEmpty }
}

public struct DashboardListResponse: Codable, Equatable, Sendable {
    public var dashboards: [RemoteDashboard]
    public init(dashboards: [RemoteDashboard]) { self.dashboards = dashboards }
}

/// A question the script asked with `await ironpet.confirm(text)`. The script waits until a client answers it with `dashboards.answer`.
public struct DashboardConfirm: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var text: String
    public init(id: String, text: String) { self.id = id; self.text = text }
}

/// What a dashboard looks like now: the tree its script built from its data, or the reason it could not.
public struct RemoteDashboardView: Codable, Equatable, Sendable {
    public var dashboard: RemoteDashboard
    public var root: DashboardNode?
    /// Why the script failed, in words for the person. Nil when `root` is set.
    public var error: String?
    public var updated: Date?
    /// Set while the script waits for a yes or no. A client shows a confirmation dialog and sends the answer back. An older client
    /// ignores the field, and the question then resolves false when the dashboard closes.
    public var confirm: DashboardConfirm?
    /// True while a class dashboard's `canGoBack()` says it is in a detail state. A client then sends `dashboards.back` for its back
    /// gesture instead of leaving the dashboard. Nil from an older Mac and for a dashboard that cannot go back.
    public var canGoBack: Bool?
    /// Set when the dashboard runs on another Mac that cannot be reached: `root` is the last view that Mac logged, taps do nothing, and
    /// the text is "Runs on <name>, not reachable". Nil for a live view.
    public var notice: String?

    enum CodingKeys: String, CodingKey {
        case dashboard, root, error, updated, confirm, notice
        case canGoBack = "can_go_back"
    }

    public init(dashboard: RemoteDashboard, root: DashboardNode? = nil, error: String? = nil, updated: Date? = nil, confirm: DashboardConfirm? = nil,
                canGoBack: Bool? = nil, notice: String? = nil) {
        self.dashboard = dashboard; self.root = root; self.error = error; self.updated = updated; self.confirm = confirm; self.canGoBack = canGoBack
        self.notice = notice
    }

    /// "Runs on <name>, not reachable". Every client words it the same.
    public static func notReachable(_ hostName: String) -> String { "Runs on \(hostName), not reachable" }
}

/// What a click did. The Mac already carried out a prompt and a data change. A client carries out the rest it can.
public struct RemoteDashboardClick: Codable, Equatable, Sendable {
    /// `open` (a link), `file` (a path on the Mac), `chat` (show the chat), each with `value`.
    public var effects: [RemoteDashboardEffect]
    public var error: String?
    public init(effects: [RemoteDashboardEffect] = [], error: String? = nil) { self.effects = effects; self.error = error }
}

public struct RemoteDashboardEffect: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var value: String?
    public init(kind: String, value: String? = nil) { self.kind = kind; self.value = value }
}

/// The colours a dashboard can pick, in the order the picker lists them.
public enum DashboardColors {
    public static let names = ["blue", "indigo", "purple", "pink", "red", "orange", "yellow", "green", "teal", "gray"]
}

/// The rule for a dashboard's name, shared by the server, the Mac and the phone.
public enum DashboardTitle {
    public static let maxLength = 60

    /// The name without surrounding whitespace and newlines, or nil when it is empty or longer than `maxLength`.
    public static func cleaned(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.count > maxLength ? nil : trimmed
    }
}

/// The state of the "Edit dashboard" popup on the Mac and the sheet on the phone. Nothing is written until Done, so Cancel only drops
/// the form.
public struct DashboardEditForm: Equatable, Sendable {
    public struct Change: Equatable, Sendable {
        public var title: String?
        public var icon: String?
        public var color: String?
    }

    public let original: (title: String, icon: String, color: String)
    public var title: String
    public var icon: String
    public var color: String

    public init(title: String, icon: String, color: String) {
        original = (title, icon, color)
        self.title = title
        self.icon = icon
        self.color = color
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.original == b.original && a.title == b.title && a.icon == b.icon && a.color == b.color
    }

    /// Done is off while the name is empty or too long.
    public var canSave: Bool { DashboardTitle.cleaned(title) != nil }

    /// Only the fields that differ from the original, or nil when nothing changed or the name is not valid.
    public var change: Change? {
        guard let cleaned = DashboardTitle.cleaned(title) else { return nil }
        let change = Change(title: cleaned == original.title ? nil : cleaned,
                            icon: icon == original.icon ? nil : icon,
                            color: color == original.color ? nil : color)
        return change.title == nil && change.icon == nil && change.color == nil ? nil : change
    }
}
