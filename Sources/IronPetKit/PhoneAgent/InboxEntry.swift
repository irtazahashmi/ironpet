import Foundation

/// An inbox item as the phone's Inbox shows it. `LocalInboxRemote.entries()` fills every field.
public struct InboxEntry: Equatable, Sendable {
    public var id: String
    public var title: String
    public var due: String?
    public var notes: String
    public var labels: [String]
    /// When the item was filed, on the device that filed it. Nil when the phone does not know.
    public var created: Date?
    public var url: String?
    /// Every place the item came from. Empty for an item with no log of them: the origin then says where it came from.
    public var sources: [RemoteSource]
    /// The origin the Mac's item has: a meeting folder, or an automation id and name. Both nil is an item the user filed on the phone.
    public var meeting: String?
    public var automation: String?
    public var automationName: String?
    public var waitingOn: String?
    public var sourceRef: String?
    /// When the phone marked the item done. Nil for an open item and for one that went through sync.
    public var doneAt: Date?

    public init(id: String, title: String, due: String? = nil, notes: String = "", labels: [String] = [], created: Date? = nil, url: String? = nil,
                sources: [RemoteSource] = [], meeting: String? = nil, automation: String? = nil, automationName: String? = nil,
                waitingOn: String? = nil, sourceRef: String? = nil, doneAt: Date? = nil) {
        self.id = id; self.title = title; self.due = due; self.notes = notes; self.labels = labels; self.created = created; self.url = url
        self.sources = sources; self.meeting = meeting; self.automation = automation; self.automationName = automationName
        self.waitingOn = waitingOn; self.sourceRef = sourceRef; self.doneAt = doneAt
    }
}

/// An item the phone marked done today, for Resolved today.
public struct InboxResolvedEntry: Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var resolved: Date

    public init(id: String, title: String, resolved: Date) { self.id = id; self.title = title; self.resolved = resolved }
}

/// An inbox item as `InboxRemote.deliver` takes it. `id` is made once, so delivering the same item again adds it once.
public struct QueuedInboxItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var notes: String
    public var due: String?
    public var url: String?
    public var queuedAt: Date
    /// Set when the Mac refused the item (for example a title it cannot store), so it stops waiting and the user can see why.
    public var failure: String?

    public init(id: String = "phone-" + UUID().uuidString.lowercased(), title: String, notes: String = "", due: String? = nil, url: String? = nil,
                queuedAt: Date = Date(), failure: String? = nil) {
        self.id = id; self.title = title; self.notes = notes; self.due = due; self.url = url; self.queuedAt = queuedAt; self.failure = failure
    }
}

/// What the phone's inbox needs from its store. `LocalInboxRemote` implements it over the phone's database.
public protocol InboxRemote: Sendable {
    func items() async throws -> [InboxEntry]
    /// The items with everything the Inbox screen shows. A remote that has no more than `items()` gives that.
    func entries() async throws -> [InboxEntry]
    /// Sends one queued item. Sending the same `id` again is safe: the Mac ignores an id it has seen.
    func deliver(_ item: QueuedInboxItem) async throws
    func markDone(id: String) async throws
    func remove(id: String, note: String?) async throws
}

extension InboxRemote {
    public func entries() async throws -> [InboxEntry] { try await items() }
}
