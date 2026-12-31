import Foundation

extension StandaloneDatabase {
    /// Applies a batch of changes from another device with the Mac's merge engine (`SyncLog.merge`): the log takes every new change and
    /// the winning versions, and the phone's tables take the merged values of the inbox, memory pages and facts, automations, dashboards, and the
    /// chat sessions and meetings of other devices. Nothing written here is logged again as a change of the phone. Screen text is
    /// merged into the log only, and so are the record types the phone does not keep (notifications, agents, memory links)
    /// and the current sessions, which `LocalChatStore.currentSessions` reads from the log. Voices and word list terms are skipped.
    ///
    /// Applying the same batch twice changes nothing. Returns how many changes won. Throws when the database runs on memory only, so the
    /// caller keeps its place in the other device's log and sends the batch again at the next launch.
    @discardableResult
    public func apply(_ batch: [Change], now: Date = Date()) throws -> Int { try applyTracked(batch, now: now).won }

    /// As `apply`, and says which records were new here and which both devices had. An automation both had counts as merged: the
    /// phone keeps the newest definition of each field, as the Mac does for the fields of a record it did not make twice.
    package func applyTracked(_ batch: [Change], now: Date = Date()) throws -> SyncApplied {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
        // The phone keeps no voices and no word list. Their changes are skipped, not merged: sealing them needs a voice key the phone no longer has.
        let batch = batch.filter { $0.recordType != SyncLog.voice && $0.recordType != SyncLog.wordTerm }
        return try database.write { db in
            guard var outcome = try SyncLog.merge(db, batch, now: now), let node = NodeIdentity.nodeID(db) else { return SyncApplied() }
            try SyncLog.traceLostEdits(db, &outcome, now: now)
            var tables = StandaloneTables(db: db, node: node, outcome: outcome, at: now.timeIntervalSince1970)
            try tables.write()
            // A session that ended on the Mac keeps only its delete, so a day of sessions does not stay in the log.
            if outcome.records.contains(where: { $0.type == SyncLog.codingSession }) { try SyncLog.pruneEndedCodingSessions(db) }
            // The same for an alert the Mac closed or the phone dismissed.
            if outcome.records.contains(where: { $0.type == SyncLog.alert }) { try SyncLog.pruneEnded(db, SyncLog.alert) }
            // A dashboard field keeps only its newest change; the replaced ones are history no peer needs.
            try SyncLog.pruneReplacedDashboards(db, in: outcome.records)
            var applied = SyncApplied(won: outcome.applied.count, created: outcome.created, joined: outcome.joined)
            applied.merged.automations = outcome.joined.filter { $0.type == SyncLog.automation }.count
            return applied
        }
    }
}

extension StandaloneDatabase {
    /// Fills the sources, link, created time and origin of every inbox item from the merged fields in the log. Migration 661 runs it.
    static func backfillInbox(_ db: Database.Connection) throws {
        guard let node = NodeIdentity.nodeID(db) else { return }
        let tables = StandaloneTables(db: db, node: node, outcome: SyncMerge.Outcome(clock: HybridClock(node: node)), at: Date().timeIntervalSince1970)
        for row in try db.rows("SELECT id FROM standalone_inbox WHERE done = 0") {
            guard let id = row[0] as? String else { continue }
            try tables.inboxDetails(id, try tables.fields(SyncLog.inboxItem, id).values)
        }
    }
}

/// One apply: writes each record the merge touched into the phone's tables, from its merged fields in `sync_versions`, so the result
/// is the same whatever order the changes came in. It mirrors the Mac's `SyncTables` for the record types the phone keeps.
private struct StandaloneTables {
    let db: Database.Connection
    let node: String
    let outcome: SyncMerge.Outcome
    let at: Double

    /// Pages before the facts on them. A deleted page comes after the facts, so a fact that moved off it is moved before the delete
    /// forgets what is left on the page.
    private static let order = [SyncLog.inboxItem, SyncLog.memoryEntity, SyncLog.memoryClaim, SyncLog.automation, SyncLog.dashboard, SyncLog.chatThread, SyncLog.meeting]

    mutating func write() throws {
        let rank = Dictionary(uniqueKeysWithValues: Self.order.enumerated().map { ($1, $0) })
        var records = outcome.records.filter { rank[$0.type] != nil }.sorted { rank[$0.type]! < rank[$1.type]! }
        let deletedPages = try records.filter { try $0.type == SyncLog.memoryEntity && fields(SyncLog.memoryEntity, $0.id).deleted }
        records = records.filter { !deletedPages.contains($0) } + deletedPages
        for record in records {
            switch record.type {
            case SyncLog.inboxItem: try inboxItem(record.id)
            case SyncLog.memoryEntity: try memoryEntity(record.id)
            case SyncLog.memoryClaim: try memoryClaim(record.id)
            case SyncLog.automation: try automation(record.id)
            case SyncLog.dashboard: try dashboard(record.id)
            case SyncLog.chatThread: try chat(record.id)
            case SyncLog.meeting: try meeting(record.id)
            default: break
            }
        }
    }

    // MARK: Merged values

    private struct Merged {
        var values: [String: Database.Value] = [:]
        /// The stored JSON text of each field.
        var json: [String: String] = [:]
        var versions: [String: FieldVersion] = [:]
        var tombstone: FieldVersion?
    }

    private func merged(_ type: String, _ id: String) throws -> Merged {
        var record = Merged()
        for row in try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) {
            guard let field = row[0] as? String, let value = row[1] as? String, let version = (row[2] as? String).flatMap(FieldVersion.init) else { continue }
            if field.isEmpty {
                record.tombstone = version
            } else {
                record.values[field] = SyncLog.value(value)
                record.json[field] = value
                record.versions[field] = version
            }
        }
        return record
    }

    /// The merged fields of a record as column values, and whether it is deleted (`SyncLog.deleted`).
    fileprivate func fields(_ type: String, _ id: String) throws -> (values: [String: Database.Value], deleted: Bool) {
        let record = try merged(type, id)
        return (record.values, SyncLog.deleted(type, tombstone: record.tombstone) { record.versions[$0] })
    }

    fileprivate func exists(_ table: String, _ column: String, _ id: String) throws -> Bool {
        try !db.rows("SELECT 1 FROM \(table) WHERE \(column) = ? LIMIT 1", [id]).isEmpty
    }

    private static func text(_ value: Database.Value) -> String? { value as? String }

    private static func real(_ value: Database.Value) -> Double? {
        switch value {
        case let v as Double: return v
        case let v as Int64: return Double(v)
        default: return nil
        }
    }

    private static func integer(_ value: Database.Value) -> Int64? {
        switch value {
        case let v as Int64: return v
        case let v as Double: return Int64(v)
        default: return nil
        }
    }

    // MARK: Inbox

    /// The phone keeps an item's title, due date, notes and labels. A deleted item stays as a done row, so the agent's id for it is still
    /// ignored if it is delivered again.
    private func inboxItem(_ id: String) throws {
        let (values, deleted) = try fields(SyncLog.inboxItem, id)
        if deleted {
            try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done) VALUES(?, '', '', NULL, 1) ON CONFLICT(id) DO UPDATE SET done = 1", [id])
            return
        }
        if try exists("standalone_inbox", "id", id) {
            var sets: [String] = [], args: [Database.Value] = []
            if let title = Self.text(values["title"] ?? nil) { sets.append("title = ?"); args.append(title) }
            if values.keys.contains("notes") { sets.append("notes = ?"); args.append(Self.text(values["notes"] ?? nil) ?? "") }
            if values.keys.contains("due") { sets.append("due = ?"); args.append(Self.text(values["due"] ?? nil)) }
            if let labels = Self.labels(values) { sets.append("labels = ?"); args.append(labels) }
            if !sets.isEmpty { try db.execute("UPDATE standalone_inbox SET \(sets.joined(separator: ", ")) WHERE id = ?", args + [id]) }
        } else if let title = Self.text(values["title"] ?? nil) {
            try db.execute("INSERT INTO standalone_inbox(id, title, notes, due, done, labels) VALUES(?, ?, ?, ?, 0, ?)",
                           [id, title, Self.text(values["notes"] ?? nil) ?? "", Self.text(values["due"] ?? nil), Self.labels(values)])
        }
        try inboxDetails(id, values)
    }

    private static let inboxDetailFields = [("url", "url"), ("meeting", "meeting"), ("automation", "automation"), ("automation_name", "automation_name"),
                                            ("waiting_on", "waiting_on"), ("source_ref", "source_ref")]

    /// The columns an item keeps besides its text, from the merged fields and the sources the log lists (as the Mac's `SyncApply.inboxItem`
    /// reads them). A field no device logged keeps what the row has. The sources are every `sources` entry of the log at its newest
    /// version, in the order the log first had them.
    func inboxDetails(_ id: String, _ values: [String: Database.Value]) throws {
        guard try exists("standalone_inbox", "id", id) else { return }
        var sets: [String] = [], args: [Database.Value] = []
        if values.keys.contains("created"), let created = Self.real(values["created"] ?? nil) { sets.append("created = ?"); args.append(created) }
        for (field, column) in Self.inboxDetailFields where values.keys.contains(field) {
            sets.append("\(column) = ?"); args.append(Self.text(values[field] ?? nil))
        }
        var order: [String] = [], newest: [String: (version: String, value: String)] = [:]
        for row in try db.rows("""
            SELECT entry, value, version FROM sync_changes
            WHERE record_type = ? AND record_id = ? AND field = 'sources' AND op = 'append' ORDER BY version
            """, [SyncLog.inboxItem, id]) {
            guard let entry = row[0] as? String, let value = row[1] as? String, let version = row[2] as? String else { continue }
            if newest[entry] == nil { order.append(entry) }
            newest[entry] = (version, value)
        }
        let sources: [(source: RemoteSource, entry: String?)] = order.compactMap { entry in
            let object = SyncLog.object(newest[entry]?.value ?? "{}")
            guard let kind = object["kind"] as? String, let ref = object["ref"] as? String else { return nil }
            return (RemoteSource(kind: kind, ref: ref, url: object["url"] as? String, label: object["label"] as? String), entry)
        }
        if !sources.isEmpty { sets.append("sources = ?"); args.append(InboxSources.encode(sources)) }
        guard !sets.isEmpty else { return }
        try db.execute("UPDATE standalone_inbox SET \(sets.joined(separator: ", ")) WHERE id = ?", args + [id])
    }

    /// The labels column for a merged `labels` field: the cleaned JSON array text, or nil when no device has logged the field. A Mac that
    /// does not know labels never logs it, and then the column stays as it is.
    private static func labels(_ values: [String: Database.Value]) -> String? {
        guard values.keys.contains("labels") else { return nil }
        return InboxLabels.encode(InboxLabels.parse(text(values["labels"] ?? nil)))
    }

    // MARK: Memory

    private static let entityColumns = ["type", "name", "aliases", "identifiers", "mentions", "sources"]

    /// A deleted page goes, and its facts are forgotten. A page made again after a delete shows its facts again, or keeps them hidden,
    /// by when they were written (`hides`).
    private func memoryEntity(_ id: String) throws {
        let record = try merged(SyncLog.memoryEntity, id)
        let deleted = SyncLog.deleted(SyncLog.memoryEntity, tombstone: record.tombstone) { record.versions[$0] }
        if deleted {
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE entity = ? AND invalid_at IS NULL", [at, id])
            try db.execute("DELETE FROM standalone_memory_entities WHERE id = ?", [id])
            return
        }
        var values = record.values
        for field in ["aliases", "identifiers", "name"] where values.keys.contains(field) {
            values[field] = try SyncLog.combined(db, SyncLog.memoryEntity, id, field, winner: values[field] ?? nil)
        }
        // A ref another page has here stays with that page.
        let ref = try Self.text(values["ref"] ?? nil).flatMap { ref in
            try db.rows("SELECT 1 FROM standalone_memory_entities WHERE ref = ? AND id <> ?", [ref, id]).isEmpty ? ref : nil
        }
        if try exists("standalone_memory_entities", "id", id) {
            var present = Self.entityColumns.filter { (values[$0] ?? nil) != nil }
            var args = present.map { values[$0] ?? nil }
            if let ref { present.append("ref"); args.append(ref) }
            if !present.isEmpty {
                try db.execute("UPDATE standalone_memory_entities SET \(present.map { "\($0) = ?" }.joined(separator: ", ")) WHERE id = ?", args + [id])
            }
        } else if let type = Self.text(values["type"] ?? nil), let name = Self.text(values["name"] ?? nil) {
            try db.execute("""
                INSERT INTO standalone_memory_entities(id, type, name, aliases, identifiers, mentions, ref, sources) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                """, [id, type, name, Self.text(values["aliases"] ?? nil) ?? "", Self.text(values["identifiers"] ?? nil) ?? "",
                      Self.integer(values["mentions"] ?? nil) ?? 0, ref, Self.text(values["sources"] ?? nil) ?? ""])
        }
        if record.tombstone != nil {
            let claims = try db.rows("""
                SELECT c.ref FROM standalone_memory_claims c
                WHERE c.entity = ? AND EXISTS (SELECT 1 FROM sync_versions v WHERE v.record_type = ? AND v.record_id = c.ref)
                """, [id, SyncLog.memoryClaim])
            for row in claims {
                if let ref = row[0] as? String { try memoryClaim(ref) }
            }
        }
    }

    /// Whether a page hides a fact last written at `version`: the page is deleted, or it was deleted and made again after that write.
    /// The write then went to the deleted page from a device that had not seen the delete, so it is dropped, as on the Mac.
    private func hides(page id: String, _ version: FieldVersion?) throws -> Bool {
        let page = try merged(SyncLog.memoryEntity, id)
        guard let tombstone = page.tombstone else { return false }
        if SyncLog.deleted(SyncLog.memoryEntity, tombstone: tombstone, field: { page.versions[$0] }) { return true }
        guard let version, let madeAgain = (SyncLog.revivable[SyncLog.memoryEntity] ?? []).compactMap({ page.versions[$0] }).min() else { return false }
        return version < madeAgain
    }

    /// A fact takes its text from the append that added it and its other fields from its own record. A deleted fact is forgotten.
    private func memoryClaim(_ ref: String) throws {
        let record = try merged(SyncLog.memoryClaim, ref)
        if SyncLog.deleted(SyncLog.memoryClaim, tombstone: record.tombstone, field: { record.versions[$0] }) {
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ? AND invalid_at IS NULL", [at, ref])
            return
        }
        let appended = (try db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'entry'",
                                    ["\(SyncLog.memoryEntity).claims", ref]).first?.first as? String).map(SyncLog.object) ?? [:]
        var values = record.values.filter { $0.value != nil }
        if let text = appended["text"] as? String { values["text"] = text }
        let latest = record.versions.values.max()
        if let old = try db.rows("SELECT entity FROM standalone_memory_claims WHERE ref = ?", [ref]).first?.first as? String {
            let columns = ["entity", "text", "date", "sources", "pinned"].filter { values.keys.contains($0) }
            if !columns.isEmpty {
                try db.execute("UPDATE standalone_memory_claims SET \(columns.map { "\($0) = ?" }.joined(separator: ", ")) WHERE ref = ?",
                               columns.map { values[$0] ?? nil } + [ref])
            }
            let entity = Self.text(values["entity"] ?? nil) ?? old
            let hidden = try hides(page: entity, latest)
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = \(hidden ? "COALESCE(invalid_at, ?)" : "NULL") WHERE ref = ?",
                           hidden ? [at, ref] : [ref])
        } else if let entity = Self.text(values["entity"] ?? nil), let text = Self.text(values["text"] ?? nil) {
            let first = outcome.applied.first { $0.op == .append && $0.entry == ref }
            try db.execute("""
                INSERT INTO standalone_memory_claims(ref, entity, text, date, sources, pinned, node_id, agent_id, invalid_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [ref, entity, text, Self.text(values["date"] ?? nil) ?? "", Self.text(values["sources"] ?? nil) ?? "",
                      Self.integer(values["pinned"] ?? nil) ?? 0, first?.nodeID, first?.agentID, try hides(page: entity, latest) ? at : nil])
        }
    }

    // MARK: Automations

    /// Fields of an automation that are a device's own decisions (decision 5). The Mac never logs them; one that arrives anyway is not
    /// kept, so no device's approval reaches the phone.
    static let ownDecisions: Set<String> = ["capabilities", "approvals", "createdBy"]

    /// The phone keeps a synced automation to show it, with its host: the device that runs it. That is its `host` field, or the device
    /// that logged it first when no device logged a host. The phone runs no automation hosted elsewhere (`LocalAutomation.runsHere`).
    private func automation(_ id: String) throws {
        let record = try merged(SyncLog.automation, id)
        if record.tombstone != nil {
            try db.execute("DELETE FROM standalone_automations WHERE id = ?", [id])
            return
        }
        let stored = try db.rows("SELECT name, host FROM standalone_automations WHERE id = ?", [id]).first
        guard let name = Self.text(record.values["name"] ?? nil) ?? (stored?[0] as? String) else { return }
        let first = try db.rows("SELECT node_id FROM sync_changes WHERE record_type = ? AND record_id = ? ORDER BY version LIMIT 1",
                                [SyncLog.automation, id]).first?.first as? String
        let host = Self.text(record.values["host"] ?? nil) ?? (stored?[1] as? String) ?? first
        let enabled: Int64 = (Self.integer(record.values["enabled"] ?? nil) ?? 1) == 0 ? 0 : 1
        let definition = "{" + record.json.filter { !Self.ownDecisions.contains($0.key) }.sorted { $0.key < $1.key }
            .map { SyncLog.json($0.key) + ":" + $0.value }.joined(separator: ",") + "}"
        try db.execute("""
            INSERT INTO standalone_automations(id, name, enabled, host, definition) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, enabled = excluded.enabled, host = excluded.host, definition = excluded.definition
            """, [id, name, enabled, host, definition])
    }
}

// MARK: Meetings

extension StandaloneTables {
    /// A meeting another device recorded is stored with the transcript that device logged and no lines or speakers, and nothing is
    /// processed for it: no recording of it exists here. A meeting this phone recorded keeps its own lines and takes only a title and notes from
    /// the log. A deleted meeting goes, whichever device recorded it. The merge makes a delete final, so a rename logged before it
    /// does not bring the meeting back.
    fileprivate func meeting(_ ref: String) throws {
        let record = try merged(SyncLog.meeting, ref)
        if SyncLog.deleted(SyncLog.meeting, tombstone: record.tombstone, field: { record.versions[$0] }) {
            try db.execute("DELETE FROM standalone_meetings WHERE ref = ?", [ref])
            return
        }
        let values = record.values
        if let stored = try db.rows("SELECT recorder FROM standalone_meetings WHERE ref = ?", [ref]).first {
            // A meeting this phone recorded takes the transcript and summary of the device that processed it (`MeetingProcessing`), and
            // only when that is another device. One this phone processed keeps its own lines.
            let processedElsewhere = Self.text(values[MeetingProcessing.processedByField] ?? nil).map { $0 != node } ?? false
            let columns = (stored[0] as? String) == node
                ? (processedElsewhere ? ["title", "notes", "transcript", "summary"] : ["title", "notes"])
                : ["recorder", "started_at", "duration", "title", "notes", "transcript", "summary"]
            let present = columns.filter { values.keys.contains($0) && (($0 != "started_at" && $0 != "duration") || Self.number(values[$0] ?? nil) != nil) }
            guard !present.isEmpty else { return }
            try db.execute("UPDATE standalone_meetings SET \(present.map { "\($0) = ?" }.joined(separator: ", ")) WHERE ref = ?",
                           present.map { Self.meetingValue($0, values[$0] ?? nil) } + [ref])
        } else if let started = Self.number(values["started_at"] ?? nil), let recorder = Self.text(values["recorder"] ?? nil) {
            try db.execute("""
                INSERT INTO standalone_meetings(id, ref, started_at, duration, lines, speakers, summary, recorder, title, transcript, notes) VALUES(?, ?, ?, ?, '[]', '[]', ?, ?, ?, ?, ?)
                """, [ref, ref, started, Self.number(values["duration"] ?? nil) ?? 0, Self.text(values["summary"] ?? nil), recorder,
                      Self.text(values["title"] ?? nil), Self.text(values["transcript"] ?? nil), Self.text(values["notes"] ?? nil)])
        }
    }

    private static func number(_ value: Database.Value) -> Double? {
        switch value {
        case let v as Double: return v
        case let v as Int64: return Double(v)
        default: return nil
        }
    }

    private static func meetingValue(_ field: String, _ value: Database.Value) -> Database.Value {
        field == "started_at" || field == "duration" ? number(value) : text(value)
    }
}

// MARK: Chats

extension StandaloneTables {
    /// A session of another device is stored as a conversation owned by that device, with all its messages as the log holds them now.
    /// The phone's own sessions are written by `LocalChatStore` and stay as they are, except a delete by their owner. The merge keeps
    /// only a delete that the session's owner made (`SyncMerge`), so a delete from another device never removes one. Synced sessions do not count against the 50-conversation cap.
    fileprivate func chat(_ id: String) throws {
        guard let chat = try SyncLog.chat(db, id) else { return }
        if chat.deleted {
            try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [id])
            try db.execute("DELETE FROM standalone_conversations WHERE id = ?", [id])
            return
        }
        guard let owner = chat.owner, owner != node else { return }
        let stored = try db.rows("SELECT saved FROM standalone_conversations WHERE id = ?", [id]).first?.first as? Int64
        let next = try db.rows("SELECT COALESCE(MAX(saved), 0) + 1 FROM standalone_conversations").first?.first as? Int64
        let saved = stored ?? next ?? 1
        try db.execute("""
            INSERT INTO standalone_conversations(id, updated, saved, owner, title) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET updated = excluded.updated, owner = excluded.owner, title = excluded.title
            """, [id, chat.updated.timeIntervalSince1970, saved, owner, chat.text("title")])
        try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [id])
        var position: Int64 = 0
        for (entry, value) in chat.items {
            guard let message = Self.message(entry: entry, value, owner: owner, session: id) else { continue }
            try db.execute("INSERT INTO standalone_messages(conversation, position, id, role, text, image, run) VALUES(?, ?, ?, ?, ?, ?, ?)",
                           [id, position, message.id, message.role.rawValue, message.text, message.image?.reference, message.run?.json])
            position += 1
        }
    }

    /// A Mac chat item (`{"id": …, "kind": {"<kind>": {"_0": …}}}`) as a line the phone can show. Kinds the phone has no line for
    /// become readable `tool` lines: a tool step its summary, a form its question and answers, a notice its first line, and a
    /// screenshot a line that holds a `SyncedImage` placeholder. Nil for an item that shows nothing: an empty reply or notice, or a
    /// kind this build does not know.
    static func message(entry: String, _ value: String, owner: String, session: String) -> StoredChatMessage? {
        let object = SyncLog.object(value)
        guard let kind = object["kind"] as? [String: Any], let (name, payload) = kind.first else { return nil }
        let fields = payload as? [String: Any] ?? [:]
        let text = fields["_0"] as? String
        let id = object["id"] as? String ?? entry
        switch name {
        case "user": return text.map { StoredChatMessage(id: id, role: .user, text: $0) }
        case "assistant":
            guard let text, !text.isEmpty else { return nil }
            return StoredChatMessage(id: id, role: .assistant, text: text)
        case "error": return text.map { StoredChatMessage(id: id, role: .error, text: $0) }
        case "tool": return text.map { StoredChatMessage(id: id, role: .tool, text: $0, run: ToolRun(object: object["run"])) }
        case "screenshot":
            return StoredChatMessage(id: id, role: .tool, text: "Image", image: SyncedImage(node: owner, session: session, item: id))
        case "form":
            let form = fields["_0"] as? [String: Any] ?? [:]
            var lines = [form["message"] as? String ?? "Form"]
            if form["skipped"] as? Bool == true {
                lines.append("Skipped")
            } else {
                for line in form["lines"] as? [[String: Any]] ?? [] {
                    lines.append("\(line["question"] as? String ?? ""): \(line["answer"] as? String ?? "")")
                }
            }
            return StoredChatMessage(id: id, role: .tool, text: lines.joined(separator: "\n"))
        case "notice":
            guard let label = text?.split(separator: "\n", maxSplits: 1).first.map(String.init), !label.isEmpty else { return nil }
            return StoredChatMessage(id: id, role: .tool, text: label)
        default: return nil
        }
    }
}

/// An automation another device synced to the phone.
public struct LocalAutomation: Equatable, Sendable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// The node id of the device that runs it. Nil when no device said.
    public var host: String?
    /// The name of the device that runs it, from that device's own `device` record or the names the caller knows. Nil when no name is
    /// known, which the phone shows as "Another device".
    public var hostName: String?
    /// Its fields as the devices logged them, a JSON object, without any device's approvals.
    public var definition: String
    /// Whether this phone runs it: only when the phone is its host. The phone never runs one hosted elsewhere.
    public var runsHere: Bool
}

/// The automations synced to a standalone phone, to show them. The phone has no automation runner, and `runsHere` is false for every
/// automation hosted on another device, so a synced automation never runs on two devices.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalAutomations: @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    /// `names` are device names by node id that the caller knows better than the synced `device` records, such as a paired Mac's.
    public func list(names: [String: String] = [:]) throws -> [LocalAutomation] {
        try database.read { db in
            let node = NodeIdentity.nodeID(db)
            var known = Dictionary((try SyncLog.devices(db)).map { ($0.node, $0.name) }, uniquingKeysWith: { first, _ in first })
            known.merge(names) { _, new in new }
            return try db.rows("SELECT id, name, enabled, host, definition FROM standalone_automations ORDER BY rowid").compactMap { row in
                guard let id = row[0] as? String, let name = row[1] as? String, let definition = row[4] as? String else { return nil }
                let host = row[3] as? String
                return LocalAutomation(id: id, name: name, enabled: (row[2] as? Int64 ?? 0) != 0, host: host, hostName: host.flatMap { known[$0] },
                                       definition: definition,
                                       runsHere: host != nil && host == node)
            }
        }
    }
}

// MARK: Dashboards

extension StandaloneTables {
    /// A dashboard another device logged is stored with the fields its list row shows and the last view a Mac rendered. Its script and
    /// storage stay in the log: the phone never runs a dashboard. A field no device has logged keeps what the row has. A deleted
    /// dashboard goes.
    fileprivate func dashboard(_ id: String) throws {
        let record = try merged(SyncLog.dashboard, id)
        if SyncLog.deleted(SyncLog.dashboard, tombstone: record.tombstone, field: { record.versions[$0] }) {
            try db.execute("DELETE FROM standalone_dashboards WHERE id = ?", [id])
            return
        }
        let values = record.values
        let known = try exists("standalone_dashboards", "id", id)
        if !known {
            // A dashboard whose manifest has not arrived yet is stored when it does.
            guard let title = Self.text(values["title"] ?? nil) else { return }
            let next = try db.rows("SELECT COALESCE(MAX(ordinal), 0) + 1 FROM standalone_dashboards").first?.first as? Int64
            try db.execute("INSERT INTO standalone_dashboards(id, title, icon, color, count_flag, ordinal) VALUES(?, ?, 'square.grid.2x2', 'blue', 0, ?)",
                           [id, title, next ?? 1])
        }
        var sets: [String] = [], args: [Database.Value] = []
        for column in ["title", "icon", "color", "view", "viewed_at", "host"] where values.keys.contains(column) {
            let text = Self.text(values[column] ?? nil)
            // The row's text columns are not null. Only the view, its time and the host are cleared by a null.
            if text == nil, !["view", "viewed_at", "host"].contains(column) { continue }
            sets.append("\(column) = ?"); args.append(text)
        }
        if values.keys.contains("count") {
            let raw = values["count"] ?? nil
            var on = false
            if let flag = raw as? Bool { on = flag } else if let number = Self.integer(raw) { on = number != 0 }
            sets.append("count_flag = ?"); args.append(Int64(on ? 1 : 0))
        }
        guard !sets.isEmpty else { return }
        try db.execute("UPDATE standalone_dashboards SET \(sets.joined(separator: ", ")) WHERE id = ?", args + [id])
    }
}

/// A dashboard the phone synced: its list row and the last view a Mac rendered. The phone never runs the script, so a view here is
/// what the Mac last drew, and nothing newer.
public final class LocalDashboards: @unchecked Sendable {
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    /// The dashboards in the order they arrived. `approval` is "approved": what a dashboard asks for is decided on the Mac, and the
    /// phone offers no decision for a copy.
    public func list() throws -> [RemoteDashboard] {
        try database.read { db in
            let names = Dictionary((try SyncLog.devices(db)).map { ($0.node, $0.name) }, uniquingKeysWith: { first, _ in first })
            return try db.rows("SELECT id, title, icon, color, count_flag, host FROM standalone_dashboards ORDER BY ordinal").compactMap { row in
                guard let id = row[0] as? String, let title = row[1] as? String, let icon = row[2] as? String, let color = row[3] as? String else { return nil }
                let host = row[5] as? String
                return RemoteDashboard(id: id, title: title, icon: icon, color: color, showsCount: (row[4] as? Int64 ?? 0) != 0,
                                       host: host, hostName: host.flatMap { names[$0] })
            }
        }
    }

    /// The last rendered view of a dashboard, with `updated` the time the Mac rendered it. Nil when the phone has no such dashboard.
    /// `root` is nil, and `error` says why, when no view was synced or the stored one cannot be read.
    public func view(_ id: String) throws -> RemoteDashboardView? {
        try database.read { db in
            guard let row = try db.rows("SELECT id, title, icon, color, count_flag, view, viewed_at, host FROM standalone_dashboards WHERE id = ?", [id]).first,
                  let title = row[1] as? String, let icon = row[2] as? String, let color = row[3] as? String else { return nil }
            let host = row[7] as? String
            let names = Dictionary((try SyncLog.devices(db)).map { ($0.node, $0.name) }, uniquingKeysWith: { first, _ in first })
            let summary = RemoteDashboard(id: id, title: title, icon: icon, color: color, showsCount: (row[4] as? Int64 ?? 0) != 0,
                                          host: host, hostName: host.flatMap { names[$0] })
            let root = (row[5] as? String).flatMap { try? JSONDecoder().decode(DashboardNode.self, from: Data($0.utf8)) }
            let updated = (row[6] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            guard let root else { return RemoteDashboardView(dashboard: summary, error: Self.noView, updated: nil) }
            return RemoteDashboardView(dashboard: summary, root: root, updated: updated)
        }
    }

    public static let noView = "No saved view is available. Open this dashboard on your Mac to sync one."
}

// MARK: Putting rows back

extension StandaloneDatabase {
    /// Reads rows back from the change log, which holds what the server last said: an edit the server refused leaves the cache row
    /// different from the log, and a pull brings nothing for a record the server did not change. A row the log has no field of was made
    /// by the phone, and goes.
    static func restoreRows(_ db: Database.Connection, inbox: [String], claims: [String], pages: [String]) throws {
        guard let node = NodeIdentity.nodeID(db) else { return }
        let tables = StandaloneTables(db: db, node: node, outcome: SyncMerge.Outcome(clock: HybridClock(node: node)), at: Date().timeIntervalSince1970)
        func logged(_ type: String, _ id: String) throws -> Bool {
            try !db.rows("SELECT 1 FROM sync_versions WHERE record_type = ? AND record_id = ? LIMIT 1", [type, id]).isEmpty
        }
        for id in inbox {
            if try logged(SyncLog.inboxItem, id) {
                try db.execute("UPDATE standalone_inbox SET done = 0, done_at = NULL WHERE id = ?", [id])
                try tables.restoreInbox(id)
            } else {
                try db.execute("DELETE FROM standalone_inbox WHERE id = ?", [id])
            }
        }
        for ref in claims {
            if try logged(SyncLog.memoryClaim, ref) {
                try db.execute("UPDATE standalone_memory_claims SET invalid_at = NULL WHERE ref = ?", [ref])
                try tables.restoreClaim(ref)
            } else {
                try db.execute("DELETE FROM standalone_memory_claims WHERE ref = ?", [ref])
            }
        }
        for key in pages {
            let id = try db.rows("SELECT id FROM standalone_memory_entities WHERE id = ?1 OR ref = ?1", [key]).first?.first as? String
                ?? db.rows("SELECT record_id FROM sync_versions WHERE record_type = ? AND field = 'ref' AND value = ?", [SyncLog.memoryEntity, SyncLog.json(key)]).first?.first as? String
                ?? key
            try tables.restorePage(id)
        }
    }
}

extension StandaloneTables {
    fileprivate func restoreInbox(_ id: String) throws { try inboxItem(id) }
    fileprivate func restoreClaim(_ ref: String) throws { try memoryClaim(ref) }

    /// A page and the facts it held, which a forget of the page marked as gone.
    fileprivate func restorePage(_ id: String) throws {
        try memoryEntity(id)
        for row in try db.rows("SELECT ref FROM standalone_memory_claims WHERE entity = ?", [id]) {
            guard let ref = row[0] as? String else { continue }
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = NULL WHERE ref = ?", [ref])
            try memoryClaim(ref)
        }
    }
}
