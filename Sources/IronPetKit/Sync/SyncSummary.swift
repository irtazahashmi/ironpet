import Foundation

/// What a first sync brought from the other device and what it merged, for the summary the user sees once per peer (#796).
///
/// `added` counts the records that were new here, by what the user calls them. `merged` counts what both devices had and the merge
/// rules made into one: the pet, memory pages, agents and automations. Both come from the merge itself (`SyncLog.merge`), so a Mac and
/// a phone count the same way.
public struct SyncSummary: Codable, Equatable, Sendable {
    /// What the user sees counted. The raw value is the key in `added`.
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case inbox, notifications, agents, pages, facts, chats, meetings, automations, dashboards

        /// The label for `count` of them.
        public func label(_ count: Int) -> String {
            let one: String, many: String
            switch self {
            case .inbox: (one, many) = ("inbox item", "inbox items")
            case .notifications: (one, many) = ("notification", "notifications")
            case .agents: (one, many) = ("agent", "agents")
            case .pages: (one, many) = ("memory page", "memory pages")
            case .facts: (one, many) = ("memory fact", "memory facts")
            case .chats: (one, many) = ("chat", "chats")
            case .meetings: (one, many) = ("meeting", "meetings")
            case .automations: (one, many) = ("automation", "automations")
            case .dashboards: (one, many) = ("dashboard", "dashboards")
            }
            return count == 1 ? one : many
        }

        /// The kind of a record type in the change log. Nil for a type the user does not count (voices, the pet, screen text).
        static func of(_ type: String, id: String) -> Kind? {
            switch type {
            case SyncLog.inboxItem: return .inbox
            case SyncLog.notification: return .notifications
            // Another Mac's agent 1 stays in the data and is never listed (#792), so it is not counted.
            case SyncLog.agent: return id.hasSuffix("/agent_default") ? nil : .agents
            case SyncLog.memoryEntity: return .pages
            case SyncLog.memoryClaim: return .facts
            case SyncLog.chatThread: return .chats
            case SyncLog.meeting: return .meetings
            case SyncLog.automation: return .automations
            case SyncLog.dashboard: return .dashboards
            default: return nil
            }
        }
    }

    /// What both devices had and the merge made one.
    public struct Merged: Codable, Equatable, Sendable {
        /// Both devices had a pet record, and the newest change of each field won.
        public var pet = false
        /// Pages with the same id on both devices, whose aliases and facts were joined.
        public var pages = 0
        /// Agents with the same name and setup that became one.
        public var agents = 0
        /// Automations both devices made under the same id, resolved to one definition.
        public var automations = 0

        public init(pet: Bool = false, pages: Int = 0, agents: Int = 0, automations: Int = 0) {
            self.pet = pet
            self.pages = pages
            self.agents = agents
            self.automations = automations
        }

        public var isEmpty: Bool { !pet && pages == 0 && agents == 0 && automations == 0 }
    }

    /// New records by `Kind.rawValue`. Only kinds with a count above 0 are present.
    public var added: [String: Int] = [:]
    public var merged = Merged()

    public init(added: [String: Int] = [:], merged: Merged = Merged()) {
        self.added = added
        self.merged = merged
    }

    public var isEmpty: Bool { added.values.allSatisfy { $0 == 0 } && merged.isEmpty }

    /// Adds what another batch brought.
    public mutating func add(_ other: SyncSummary) {
        for (kind, count) in other.added where count > 0 { added[kind, default: 0] += count }
        merged.pet = merged.pet || other.merged.pet
        merged.pages += other.merged.pages
        merged.agents += other.merged.agents
        merged.automations += other.merged.automations
    }

    /// The counts of what came from the other device, in the order of `Kind`, as "12 inbox items".
    public var addedLines: [String] {
        Kind.allCases.compactMap { kind in
            guard let count = added[kind.rawValue], count > 0 else { return nil }
            return "\(count) \(kind.label(count))"
        }
    }

    /// What was merged, as "the pet" or "3 memory pages".
    public var mergedLines: [String] {
        var lines: [String] = []
        if merged.pet { lines.append("the pet") }
        if merged.pages > 0 { lines.append("\(merged.pages) memory \(merged.pages == 1 ? "page" : "pages")") }
        if merged.agents > 0 { lines.append("\(merged.agents) \(merged.agents == 1 ? "agent" : "agents")") }
        if merged.automations > 0 { lines.append("\(merged.automations) \(merged.automations == 1 ? "automation" : "automations")") }
        return lines
    }

    /// The two lines the Mac's row and the phone's sheet show for a peer called `peer`: what came from it, and what was merged. A line
    /// with nothing in it is left out.
    public func sentences(peer: String) -> [String] {
        var lines: [String] = []
        if !addedLines.isEmpty { lines.append("From \(peer): \(addedLines.joined(separator: ", "))") }
        if !mergedLines.isEmpty { lines.append("Merged: \(mergedLines.joined(separator: ", "))") }
        return lines
    }

    /// Takes the agents the merge made one out of the count of agents added: the loser of a merge was new here, then gone.
    package mutating func settle() {
        guard merged.agents > 0 else { return }
        let key = Kind.agents.rawValue
        let left = (added[key] ?? 0) - merged.agents
        added[key] = left > 0 ? left : nil
    }

    /// What a merge did: the records it created here and the ones both devices had.
    package init(created: [SyncMerge.Record], joined: [SyncMerge.Record]) {
        for record in created {
            if let kind = Kind.of(record.type, id: record.id) { added[kind.rawValue, default: 0] += 1 }
        }
        for record in joined {
            switch record.type {
            case SyncLog.pet: merged.pet = true
            case SyncLog.memoryEntity: merged.pages += 1
            default: break
            }
        }
    }
}

// MARK: Store

/// A peer's summary as `sync_pairing_summaries` keeps it.
public struct PairingSummary: Equatable, Sendable {
    public var nodeID: String
    public var summary: SyncSummary
    public var opened: Date
    /// When the user saw it. Nil until then.
    public var seen: Date?
}

extension SyncPeerStore {
    /// How long after the first contact a push or pull still adds to a peer's summary. The first sync of a long history is a few
    /// requests, so a minute is more than it needs; a later change never joins it.
    public static let summaryWindow: TimeInterval = 300

    /// After 642, the highest of the Mac and the phone when it was written.
    package static let summaryMigrations: [Database.Migration] = [
        .init(643, "sync: what the first sync with a peer brought and merged, shown once", sql: """
            CREATE TABLE sync_pairing_summaries(node_id TEXT PRIMARY KEY, summary TEXT NOT NULL, opened REAL NOT NULL, seen REAL) WITHOUT ROWID;
            """),
    ]

    /// Starts the summary of the first sync with `nodeID`, unless the peer has one already. Later `addToSummary` calls fill it.
    public func openSummary(nodeID: String, at: Date = Date()) {
        try? database.write { db in
            try Self.open(db, nodeID, at: at)
        }
    }

    /// Adds `summary` to the one `openSummary` started, if it is still within `summaryWindow` and the user has not seen it.
    public func addToSummary(_ summary: SyncSummary, nodeID: String, at: Date = Date()) {
        guard !summary.isEmpty else { return }
        try? database.write { try Self.addToSummary($0, summary, nodeID: nodeID, at: at) }
    }

    /// `addToSummary` inside a transaction the caller runs, for a write that does not run on the main thread.
    package static func addToSummary(_ db: Database.Connection, _ summary: SyncSummary, nodeID: String, at: Date) throws {
        guard !summary.isEmpty,
              let row = try read(db, nodeID), row.seen == nil, at.timeIntervalSince(row.opened) <= summaryWindow else { return }
        var total = row.summary
        total.add(summary)
        try db.execute("UPDATE sync_pairing_summaries SET summary = ? WHERE node_id = ?", [encode(total), nodeID])
    }

    /// The summaries the user has not seen and that have something in them, oldest first.
    public func unseenSummaries() -> [PairingSummary] {
        let rows = (try? database.read { try $0.rows("SELECT node_id, summary, opened, seen FROM sync_pairing_summaries WHERE seen IS NULL ORDER BY opened, node_id") }) ?? []
        return rows.compactMap(Self.summary).filter { !$0.summary.isEmpty }
    }

    /// The user saw the summary of `nodeID`: it is not shown again.
    public func markSummarySeen(nodeID: String, at: Date = Date()) {
        try? database.write { try $0.execute("UPDATE sync_pairing_summaries SET seen = ? WHERE node_id = ? AND seen IS NULL", [at.timeIntervalSince1970, nodeID]) }
    }

    package static func open(_ db: Database.Connection, _ node: String, at: Date) throws {
        try db.execute("INSERT OR IGNORE INTO sync_pairing_summaries(node_id, summary, opened) VALUES(?, ?, ?)",
                       [node, encode(SyncSummary()), at.timeIntervalSince1970])
    }

    private static func read(_ db: Database.Connection, _ node: String) throws -> PairingSummary? {
        try db.rows("SELECT node_id, summary, opened, seen FROM sync_pairing_summaries WHERE node_id = ?", [node]).first.flatMap(summary)
    }

    private static func summary(_ row: [Database.Value]) -> PairingSummary? {
        guard let node = row[0] as? String, let text = row[1] as? String, let opened = row[2] as? Double,
              let summary = try? JSONDecoder().decode(SyncSummary.self, from: Data(text.utf8)) else { return nil }
        return PairingSummary(nodeID: node, summary: summary, opened: Date(timeIntervalSince1970: opened),
                              seen: (row[3] as? Double).map { Date(timeIntervalSince1970: $0) })
    }

    private static func encode(_ summary: SyncSummary) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(summary)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
