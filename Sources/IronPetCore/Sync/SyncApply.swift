import Foundation
import IronPetKit

/// Applies changes from another node to the Mac: `SyncLog.merge` decides which win and writes the log, and the tables below take the
/// merged values. A record is written from its merged fields in `sync_versions`, so the result is the same whatever order the changes
/// came in. Entries (inbox sources and notes, notification links) are written from the appends that won. The triggers mark what this
/// writes in `sync_dirty`, and those marks are dropped at the end, so nothing applied here is logged again as a local change.
///
/// Only the inbox, notifications, the agents list and memory are written here. Automations and dashboards are files: an apply marks
/// them in `sync_files_pending`, and their stores write the merged values into the files once the transaction is done
/// (`AutomationStore.applySynced`, `DashboardStore.applySynced`). Chat threads are marked the same way and written by
/// `ThreadStore.applySynced`. Meetings and screen text are merged into the log only: their files are written by a later step of sync.
extension SyncLog {
    /// Applies a batch of changes from other nodes. Call it in a `Database.write` of its own. Returns what the merge did, or nil when
    /// the database has no change log. The stores read their tables again afterwards. `replay` is `merge`'s.
    @discardableResult
    package static func apply(_ db: Database.Connection, _ batch: [Change], now: Date = Date(), replay: Bool = false) throws -> SyncMerge.Outcome? {
        try applyTracked(db, batch, now: now, replay: replay)?.outcome
    }

    /// As `apply`, with the agents and automations the duplicate merge resolved, for the pairing summary.
    package static func applyTracked(_ db: Database.Connection, _ batch: [Change], now: Date = Date(),
                                     replay: Bool = false) throws -> (outcome: SyncMerge.Outcome, duplicates: SyncSummary.Merged)? {
        let marked = try marks(db)
        guard var outcome = try merge(db, batch, now: now, replay: replay), let node = NodeIdentity.nodeID(db) else { return nil }
        if !replay { try traceLostEdits(db, &outcome, now: now) }
        var tables = SyncTables(db: db, node: node, outcome: outcome, now: now)
        try tables.write()
        try SyncFiles.mark(db, outcome.records)
        // A dashboard field keeps only its newest change; the replaced ones are history no peer needs.
        try SyncLog.pruneReplacedDashboards(db, in: outcome.records)
        for mark in try marks(db) where !marked.contains(mark) {
            try db.execute("DELETE FROM sync_dirty WHERE record_type = ? AND record_id = ?", [mark.type, mark.id])
        }
        let duplicates = replay ? SyncSummary.Merged() : try mergeDuplicates(db, outcome, node: node, now: now)
        return (outcome, duplicates)
    }

    private static func marks(_ db: Database.Connection) throws -> Set<SyncMerge.Record> {
        Set(try db.rows("SELECT record_type, record_id FROM sync_dirty").compactMap { row in
            guard let type = row[0] as? String, let id = row[1] as? String else { return nil }
            return SyncMerge.Record(type, id)
        })
    }

    /// A link's id is `<from>|<type>|<to>`. A page id may hold a `|`, so the id is split where both ends are page ids
    /// (`<entity type>:…`) and the type is not.
    static func linkParts(_ key: String) -> (String, String, String)? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 3 { return (parts[0], parts[1], parts[2]) }
        guard parts.count > 3 else { return nil }
        let types = Set(EntityType.allCases.map(\.rawValue))
        func page(_ text: String) -> Bool { text.split(separator: ":", maxSplits: 1).first.map { types.contains(String($0)) } ?? false }
        for i in 1..<(parts.count - 1) {
            let from = parts[..<i].joined(separator: "|"), type = parts[i], to = parts[(i + 1)...].joined(separator: "|")
            if page(from), page(to), !type.contains(":") { return (from, type, to) }
        }
        return nil
    }

    /// The id a row uses for an agent the log names: agent 1 of this node is `agent_default`, every other one keeps the log's id
    /// (another node's agent 1 is `<node>/agent_default`).
    static func localAgentID(_ logID: String, node: String) -> String {
        logID == "\(node)/\(AgentID.default.rawValue)" ? AgentID.default.rawValue : logID
    }
}

/// One apply: writes each record the merge touched into its table.
private struct SyncTables {
    let db: Database.Connection
    let node: String
    let outcome: SyncMerge.Outcome
    let at: Double

    init(db: Database.Connection, node: String, outcome: SyncMerge.Outcome, now: Date) {
        self.db = db
        self.node = node
        self.outcome = outcome
        at = now.timeIntervalSince1970
    }

    /// Pages before the claims on them, and items before nothing else, as the log orders them. A deleted page comes after the claims,
    /// so a claim that moved off it (a page merge) is moved before the delete invalidates what is left on the page.
    private static let order = [SyncLog.agent, SyncLog.pet, SyncLog.inboxItem, SyncLog.notification, SyncLog.memoryEntity, SyncLog.memoryClaim, SyncLog.memoryLink]

    mutating func write() throws {
        let rank = Dictionary(uniqueKeysWithValues: Self.order.enumerated().map { ($1, $0) })
        var records = outcome.records.filter { rank[$0.type] != nil }.sorted { rank[$0.type]! < rank[$1.type]! }
        let deletedPages = try records.filter { try $0.type == SyncLog.memoryEntity && tombstoned(SyncLog.memoryEntity, $0.id) }
        records = records.filter { !deletedPages.contains($0) } + deletedPages
        for record in records {
            switch record.type {
            case SyncLog.inboxItem: try inboxItem(record.id)
            case SyncLog.notification: try notification(record.id)
            case SyncLog.agent: try agent(record.id)
            case SyncLog.pet: try pet()
            case SyncLog.memoryEntity:
                try memoryEntity(record.id)
                try indexClaims(where: "entity", record.id)
            case SyncLog.memoryClaim:
                try memoryClaim(record.id)
                try indexClaims(where: "ref", record.id)
            case SyncLog.memoryLink: try memoryLink(record.id)
            default: break
            }
        }
        try automationAppends()
    }

    // MARK: Automation runs and logs

    /// Runs and log lines other nodes appended to an automation. A run keeps its `run_` ref, which maps to the new row, and a log line
    /// keeps its entry id, so a change applied twice adds one row. The rows carry the node that ran them.
    private func automationAppends() throws {
        let added = outcome.applied.filter {
            $0.op == .append && $0.recordType == SyncLog.automation && $0.nodeID != node && $0.entry != nil && ["runs", "logs"].contains($0.field)
        }
        guard !added.isEmpty else { return }
        var touched: Set<[String]> = []
        for change in added {
            guard let entry = change.entry else { continue }
            let object = SyncLog.object(change.value)
            guard let when = (object["at"] as? NSNumber)?.doubleValue else { continue }
            if change.field == "runs" {
                guard RecordID.parse(entry)?.kind == .run, try !exists("record_refs", "ref", entry),
                      let outcome = object["outcome"] as? String else { continue }
                try db.execute("INSERT INTO automation_runs(automation, at, outcome, output, node_id, agent_id) VALUES(?, ?, ?, ?, ?, ?)",
                               [change.recordID, when, outcome, object["output"] as? String ?? "", change.nodeID,
                                change.agentID.map { SyncLog.localAgentID($0, node: node) }])
                if let rowID = try db.rows("SELECT last_insert_rowid()").first?.first as? Int64 {
                    try db.execute("INSERT OR IGNORE INTO record_refs(ref, kind, key) VALUES(?, ?, ?)", [entry, RecordKind.run.rawValue, String(rowID)])
                }
                touched.insert(["automation_runs", change.recordID])
            } else {
                guard try !exists("automation_logs", "sync_entry", entry), let outcome = object["outcome"] as? String else { continue }
                try db.execute("""
                    INSERT INTO automation_logs(automation, at, duration, outcome, summary, detail, node_id, sync_entry) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                    """, [change.recordID, when, (object["duration"] as? NSNumber)?.doubleValue ?? 0, outcome,
                          object["summary"] as? String ?? "", object["detail"] as? String ?? "", change.nodeID, entry])
                touched.insert(["automation_logs", change.recordID])
            }
        }
        for pair in touched {
            let table = pair[0], automation = pair[1]
            let limit = table == "automation_runs" ? AutomationState.historyLimit : AutomationState.logsPerAutomation
            try db.execute("""
                DELETE FROM \(table) WHERE automation = ?1
                  AND id <= COALESCE((SELECT id FROM \(table) WHERE automation = ?1 ORDER BY id DESC LIMIT 1 OFFSET ?2), 0)
                """, [automation, Int64(limit)])
        }
    }

    // MARK: Merged values

    /// The merged fields of a record in `sync_versions`: their column values and versions, and its tombstone.
    private struct Merged {
        var values: [String: Database.Value] = [:]
        var versions: [String: FieldVersion] = [:]
        var tombstone: FieldVersion?
    }

    private func merged(_ type: String, _ id: String) throws -> Merged {
        var record = Merged()
        for row in try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) {
            guard let field = row[0] as? String, let value = row[1] as? String, let version = (row[2] as? String).flatMap(FieldVersion.init) else { continue }
            if field.isEmpty { record.tombstone = version } else { record.values[field] = SyncLog.value(value); record.versions[field] = version }
        }
        return record
    }

    /// The merged fields of a record as column values, and whether it is deleted (`SyncLog.deleted`).
    private func fields(_ type: String, _ id: String) throws -> (values: [String: Database.Value], deleted: Bool) {
        let record = try merged(type, id)
        return (record.values, SyncLog.deleted(type, tombstone: record.tombstone) { record.versions[$0] })
    }

    /// Whether a record is deleted: it has a tombstone, and is not a memory record a full re-create brought back.
    private func tombstoned(_ type: String, _ id: String) throws -> Bool { try fields(type, id).deleted }

    /// Whether a page hides a fact or link whose fields were last written at `version`: the page is deleted, or it was deleted and
    /// made again after that write. The write then went to the deleted page from a node that had not seen the delete, and the node
    /// that made the page again never shows it, so no node does, whichever order the changes arrive in.
    private func hides(page id: String, _ version: FieldVersion?) throws -> Bool {
        let page = try merged(SyncLog.memoryEntity, id)
        guard let tombstone = page.tombstone else { return false }
        if SyncLog.deleted(SyncLog.memoryEntity, tombstone: tombstone, field: { page.versions[$0] }) { return true }
        guard let version, let madeAgain = (SyncLog.revivable[SyncLog.memoryEntity] ?? []).compactMap({ page.versions[$0] }).min() else { return false }
        return version < madeAgain
    }

    /// The version of a record's latest field write.
    private func latest(_ type: String, _ id: String) throws -> FieldVersion? { try merged(type, id).versions.values.max() }

    /// The appends that won for a record's list field.
    private func appends(_ type: String, _ id: String, _ field: String) -> [Change] {
        outcome.applied.filter { $0.op == .append && $0.recordType == type && $0.recordID == id && $0.field == field && $0.entry != nil }
    }

    /// The node and agent a new row is stamped with: the first change of the record that won.
    private func provenance(_ type: String, _ id: String) -> [Database.Value] {
        let first = outcome.applied.filter { $0.recordType == type && $0.recordID == id }.min { $0.version < $1.version }
        return [first?.nodeID, first?.agentID.map { SyncLog.localAgentID($0, node: node) }]
    }

    private func exists(_ table: String, _ column: String, _ id: String) throws -> Bool {
        try !db.rows("SELECT 1 FROM \(table) WHERE \(column) = ? LIMIT 1", [id]).isEmpty
    }

    /// Updates the columns that have a merged value. A field no node logged keeps what the row has.
    private func update(_ table: String, key: String, _ id: String, _ columns: [String], _ values: [String: Database.Value]) throws {
        let present = columns.filter { values.keys.contains($0) }
        guard !present.isEmpty else { return }
        try db.execute("UPDATE \(table) SET \(present.map { "\($0) = ?" }.joined(separator: ", ")) WHERE \(key) = ?",
                       present.map { values[$0] ?? nil } + [id])
    }

    private static func text(_ value: Database.Value) -> String? { value as? String }

    private static func real(_ value: Database.Value) -> Double? {
        switch value {
        case let v as Double: return v
        case let v as Int64: return Double(v)
        default: return nil
        }
    }

    // MARK: Inbox

    private static let inboxColumns = ["title", "due", "notes", "url", "meeting", "automation", "automation_name", "created", "waiting_on", "source_ref"]

    /// An item needs a title. One from a node that logs no origin (the phone) is filed as an agent's, the way `inbox_add` files one.
    private func inboxItem(_ id: String) throws {
        let (values, deleted) = try fields(SyncLog.inboxItem, id)
        if deleted {
            try db.execute("DELETE FROM task_suggestions WHERE id = ?", [id])
            try db.execute("DELETE FROM task_suggestion_sources WHERE suggestion = ?", [id])
            try db.execute("DELETE FROM task_suggestion_notes WHERE item = ?", [id])
            try db.execute("UPDATE task_suggestion_keys SET item = NULL WHERE item = ?", [id])
            return
        }
        if try exists("task_suggestions", "id", id) {
            // A required column never becomes null, and the origin changes only to one the row can hold: a meeting or an automation.
            let origin = ["meeting", "automation", "automation_name"]
            try update("task_suggestions", key: "id", id, Self.inboxColumns.filter { !origin.contains($0) },
                       values.filter { $0.value != nil || !["title", "notes", "created"].contains($0.key) })
            let meeting = Self.text(values["meeting"] ?? nil), automation = Self.text(values["automation"] ?? nil)
            if (meeting == nil) != (automation == nil) {
                try db.execute("UPDATE task_suggestions SET meeting = ?, automation = ?, automation_name = ? WHERE id = ?",
                               [meeting, automation, automation == nil ? nil : values["automation_name"] ?? nil, id])
            }
        } else if let title = Self.text(values["title"] ?? nil) {
            let meeting = Self.text(values["meeting"] ?? nil)
            var automation = Self.text(values["automation"] ?? nil)
            var name = Self.text(values["automation_name"] ?? nil)
            if meeting != nil {
                (automation, name) = (nil, nil)
            } else if automation == nil {
                (automation, name) = ("agent:\(TaskSource.agent.rawValue)", "\(TaskSource.agent.rawValue) agent")
            }
            let created = Self.real(values["created"] ?? nil) ?? at
            let args: [Database.Value] = [id, title, values["due"] ?? nil, Self.text(values["notes"] ?? nil) ?? "", values["url"] ?? nil, meeting, automation, name,
                      created, values["waiting_on"] ?? nil, values["source_ref"] ?? nil]
            try db.execute("""
                INSERT INTO task_suggestions(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref, node_id, agent_id, filed)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, (SELECT COALESCE(MAX(filed), 0) + 1 FROM task_suggestions))
                """, args + provenance(SyncLog.inboxItem, id))
        }
        // The labels column comes from migration 635, after the replay of 614 and the backfill of 609 ran, so it may not exist yet.
        if values.keys.contains("labels"), try TaskStore.columns(db, "task_suggestions").contains("labels"), try exists("task_suggestions", "id", id) {
            try update("task_suggestions", key: "id", id, ["labels"], values)
        }
        for change in appends(SyncLog.inboxItem, id, "sources") {
            let object = SyncLog.object(change.value)
            guard let entry = change.entry, let kind = object["kind"] as? String, let ref = object["ref"] as? String else { continue }
            let url = object["url"] as? String, label = object["label"] as? String
            if let position = try db.rows("SELECT position FROM task_suggestion_sources WHERE suggestion = ? AND entry = ?", [id, entry]).first?.first as? Int64 {
                try db.execute("UPDATE task_suggestion_sources SET kind = ?, ref = ?, url = ?, label = ? WHERE suggestion = ? AND position = ?",
                               [kind, ref, url, label, id, position])
            } else {
                try db.execute("""
                    INSERT INTO task_suggestion_sources(suggestion, position, kind, ref, url, label, entry)
                    VALUES(?, (SELECT COALESCE(MAX(position) + 1, 0) FROM task_suggestion_sources WHERE suggestion = ?), ?, ?, ?, ?, ?)
                    """, [id, id, kind, ref, url, label, entry])
            }
        }
        for change in appends(SyncLog.inboxItem, id, "added_notes") {
            let object = SyncLog.object(change.value)
            guard let entry = change.entry, let text = object["text"] as? String else { continue }
            let at = (object["at"] as? NSNumber)?.doubleValue ?? Double(change.version.wallMs) / 1000
            let by = object["by"] as? String ?? ""
            if try !db.rows("SELECT 1 FROM task_suggestion_notes WHERE item = ? AND entry = ?", [id, entry]).isEmpty {
                try db.execute("UPDATE task_suggestion_notes SET at = ?, by = ?, text = ? WHERE item = ? AND entry = ?", [at, by, text, id, entry])
            } else {
                try db.execute("INSERT INTO task_suggestion_notes(item, at, by, text, node_id, agent_id, entry) VALUES(?, ?, ?, ?, ?, ?, ?)",
                               [id, at, by, text, change.nodeID, change.agentID.map { SyncLog.localAgentID($0, node: node) }, entry])
            }
        }
    }

    // MARK: Notifications

    private static let notificationColumns = ["created", "source", "type", "title", "summary", "description", "read"]

    private func notification(_ id: String) throws {
        let (values, deleted) = try fields(SyncLog.notification, id)
        if deleted {
            try db.execute("DELETE FROM notification_links WHERE notification = ?", [id])
            try db.execute("DELETE FROM notification_items WHERE id = ?", [id])
            return
        }
        if try exists("notification_items", "id", id) {
            try update("notification_items", key: "id", id, Self.notificationColumns,
                       values.filter { $0.value != nil || $0.key == "read" })
        } else if let title = Self.text(values["title"] ?? nil) {
            let args: [Database.Value] = [id, Self.real(values["created"] ?? nil) ?? at, Self.text(values["source"] ?? nil) ?? NotificationItem.systemSource,
                      Self.text(values["type"] ?? nil) ?? NotificationType.other.rawValue, title, Self.text(values["summary"] ?? nil) ?? "",
                      Self.text(values["description"] ?? nil) ?? "", Self.real(values["read"] ?? nil)]
            try db.execute("""
                INSERT INTO notification_items(id, created, source, type, title, summary, description, read, node_id, agent_id)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, args + provenance(SyncLog.notification, id))
        }
        for change in appends(SyncLog.notification, id, "links") {
            let object = SyncLog.object(change.value)
            guard let entry = change.entry, let position = entry.split(separator: "/").last.flatMap({ Int64($0) }),
                  let kind = object["kind"] as? String, let ref = object["ref"] as? String else { continue }
            try db.execute("INSERT OR REPLACE INTO notification_links(notification, position, kind, ref, label) VALUES(?, ?, ?, ?, ?)",
                           [id, position, kind, ref, object["label"] as? String])
        }
    }

    // MARK: Agents

    private static let agentColumns = ["name", "pet", "agent_cli", "model", "cli_models", "instructions", "permissions", "enabled", "device_id",
                                       "voice_model", "created", "updated"]

    /// Agent numbers are counted on each node, so two nodes can give the same number to different agents. An agent from another node
    /// keeps its number when this node has never given it out, and takes the next free one otherwise. A row that exists keeps its
    /// number: the other node logs the number it gave the agent there, and taking it would renumber this node's agent, agent 1
    /// included. Agent 1 of this node is never deleted, disabled, renamed or given another pet from another node.
    private func agent(_ record: String) throws {
        let id = SyncLog.localAgentID(record, node: node)
        let (values, deleted) = try fields(SyncLog.agent, record)
        if deleted {
            guard id != AgentID.default.rawValue else { return }
            try db.execute("DELETE FROM agents WHERE id = ?", [id])
            return
        }
        if try exists("agents", "id", id) {
            // This node's agent 1 takes its name and pet from `config.pet` (`AgentRecordsAPI.mirror`), and is never disabled.
            let columns = id == AgentID.default.rawValue ? Self.agentColumns.filter { !["enabled", "name", "pet"].contains($0) } : Self.agentColumns
            try update("agents", key: "id", id, columns,
                       values.filter { $0.value != nil || ["pet", "model", "device_id", "voice_model"].contains($0.key) })
        } else if let name = Self.text(values["name"] ?? nil), let cli = Self.text(values["agent_cli"] ?? nil) {
            let counter = (try db.rows("SELECT MAX(value) FROM agent_counter").first?.first as? Int64) ?? 0
            let highest = (try db.rows("SELECT MAX(number) FROM agents").first?.first as? Int64) ?? 0
            // A number at or below the counter was given out here once, and numbers are never reused, even after a delete.
            let wanted = (values["number"] as? Int64).flatMap { $0 > max(counter, highest) ? $0 : nil }
            let number = wanted ?? max(counter, highest) + 1
            let created = Self.real(values["created"] ?? nil) ?? at
            let args: [Database.Value] = [id, number, name, values["pet"] ?? nil, cli, values["model"] ?? nil, Self.text(values["cli_models"] ?? nil) ?? "{}",
                      Self.text(values["instructions"] ?? nil) ?? "", Self.text(values["permissions"] ?? nil) ?? "{}",
                      values["enabled"] as? Int64 ?? 1, values["device_id"] ?? nil, values["voice_model"] ?? nil, created,
                      Self.real(values["updated"] ?? nil) ?? created]
            try db.execute("""
                INSERT INTO agents(id, number, name, pet, agent_cli, model, cli_models, instructions, permissions, enabled, device_id, voice_model, created, updated)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, args)
            try bumpCounter(number)
        }
    }

    /// The pet record, written onto this node's agent 1. The app copies agent 1 to `config.json` once the apply is done
    /// (`IronPetAPI.syncedChanges`). The pet is never deleted.
    private func pet() throws {
        let (values, _) = try fields(SyncLog.pet, SyncLog.pet)
        var set: [String: Database.Value] = [:]
        if let name = Self.text(values["name"] ?? nil), !name.isEmpty { set["name"] = name }
        // A null sprite is the bundled Ghost, so the key stays with a nil value.
        if values.keys.contains("sprite") { set.updateValue(Self.text(values["sprite"] ?? nil), forKey: "pet") }
        try update("agents", key: "id", AgentID.default.rawValue, ["name", "pet"], set)
    }

    /// Keeps the counter at or above every number in use, so an agent made here later does not take a synced agent's number.
    private func bumpCounter(_ number: Int64) throws {
        try db.execute("UPDATE agent_counter SET value = ? WHERE value < ?", [number, number])
    }

    // MARK: Memory

    private static let entityColumns = ["type", "name", "aliases", "identifiers", "mentions", "sources"]

    /// Brings the search documents of the claims that match `condition` in line with their rows, as the store's own writes do.
    private func indexClaims(where condition: String, _ value: String) throws {
        let ids = try db.rows("SELECT id FROM memory_claims WHERE \(condition) = ?", [value]).compactMap { $0[0] as? Int64 }
        try EntityMemoryStore.syncIndex(db, claims: ids, now: Date(timeIntervalSince1970: at))
    }

    /// A deleted page forgets its facts and links, and goes when no fact in its history refers to it, as `deletePage` does. Its
    /// facts' search documents follow: dropped when it goes, retitled when it is renamed.
    private func memoryEntity(_ id: String) throws {
        var (values, deleted) = try fields(SyncLog.memoryEntity, id)
        for field in ["aliases", "identifiers", "name"] where values.keys.contains(field) {
            values[field] = try SyncLog.combined(db, SyncLog.memoryEntity, id, field, winner: values[field] ?? nil)
        }
        // A ref another page has here stays with that page.
        let ref = try Self.text(values["ref"] ?? nil).flatMap { ref in
            try db.rows("SELECT 1 FROM memory_entities WHERE ref = ? AND id <> ?", [ref, id]).isEmpty ? ref : nil
        }
        try unpinned(id)
        if deleted {
            try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE entity = ? AND invalid_at IS NULL", [at, id])
            try db.execute("DELETE FROM memory_links WHERE from_entity = ? OR to_entity = ?", [id, id])
            if try db.rows("SELECT 1 FROM memory_claims WHERE entity = ? LIMIT 1", [id]).isEmpty {
                try db.execute("DELETE FROM memory_entities WHERE id = ?", [id])
            } else {
                // The page stays for its facts' history. A fact a node added before it saw the delete can arrive after the page went
                // here, so the row comes back, and it takes the merged fields, so it ends the same whatever order the edits came in.
                try writeEntity(id, values, ref: ref)
            }
            return
        }
        // A page made again: its logged facts and its links show again or stay hidden by when they were written (`hides`). A fact
        // with no log rows (one already invalid before sync) stays as it is.
        if try merged(SyncLog.memoryEntity, id).tombstone != nil {
            let claims = try db.rows("""
                SELECT c.ref FROM memory_claims c
                WHERE c.entity = ? AND EXISTS (SELECT 1 FROM sync_versions v WHERE v.record_type = ? AND v.record_id = c.ref)
                """, [id, SyncLog.memoryClaim])
            for row in claims {
                if let ref = row[0] as? String { try memoryClaim(ref) }
            }
            let links = try db.rows("""
                SELECT DISTINCT record_id FROM sync_versions
                WHERE record_type = ?1 AND (substr(record_id, 1, length(?2)) = ?2 OR substr(record_id, length(record_id) - length(?3) + 1) = ?3)
                """, [SyncLog.memoryLink, "\(id)|", "|\(id)"])
            for row in links {
                guard let key = row[0] as? String, let (from, _, to) = SyncLog.linkParts(key), from == id || to == id else { continue }
                try memoryLink(key)
            }
        }
        try writeEntity(id, values, ref: ref)
    }

    /// The facts the user unpinned on a page, from its `unpinned` entries, so this node's scan does not pin them again. A page that
    /// is deleted keeps none, and a page made again (Forget Everything makes `me` again) keeps only those added after the delete.
    private func unpinned(_ id: String) throws {
        for change in appends(SyncLog.memoryEntity, id, "unpinned") {
            let object = SyncLog.object(change.value)
            guard let text = object["text"] as? String, case let key = MemoryNote.normalized(text), !key.isEmpty else { continue }
            try db.execute("INSERT OR IGNORE INTO memory_unpinned(entity, key, text, at) VALUES(?, ?, ?, ?)",
                           [id, key, text, object["at"] as? Double ?? at])
        }
        guard let tombstone = try merged(SyncLog.memoryEntity, id).tombstone else { return }
        for row in try db.rows("SELECT key FROM memory_unpinned WHERE entity = ?", [id]) {
            guard let key = row[0] as? String else { continue }
            let version = (try db.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'entry'",
                                       ["\(SyncLog.memoryEntity).unpinned", SyncLog.unpinnedEntry(id, key)]).first?.first as? String)
                .flatMap(FieldVersion.init)
            if version.map({ $0 < tombstone }) ?? true {
                try db.execute("DELETE FROM memory_unpinned WHERE entity = ? AND key = ?", [id, key])
            }
        }
    }

    /// Writes a page row from its merged fields: updates the columns that have a value, or inserts the row.
    private func writeEntity(_ id: String, _ values: [String: Database.Value], ref: String?) throws {
        if try exists("memory_entities", "id", id) {
            var present = values.filter { $0.value != nil }
            present["ref"] = ref
            try update("memory_entities", key: "id", id, Self.entityColumns + (ref == nil ? [] : ["ref"]), present)
        } else {
            try insertEntity(id, values, ref: ref)
        }
    }

    /// Inserts a page row from its merged fields. A page needs a type and a name.
    private func insertEntity(_ id: String, _ values: [String: Database.Value], ref: String?) throws {
        guard let type = Self.text(values["type"] ?? nil), let name = Self.text(values["name"] ?? nil) else { return }
        let args: [Database.Value] = [id, type, name, Self.text(values["aliases"] ?? nil) ?? "", Self.text(values["identifiers"] ?? nil) ?? "",
                  values["mentions"] as? Int64 ?? 0, ref, Self.text(values["sources"] ?? nil) ?? ""]
        try db.execute("""
            INSERT INTO memory_entities(id, type, name, aliases, identifiers, mentions, ref, sources) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            """, args)
    }

    /// A claim takes its text from the append that added it and its other fields from its own record. A deleted claim is invalidated,
    /// as forgetting it here does, so it stays in its page's history.
    private func memoryClaim(_ ref: String) throws {
        let (merged, deleted) = try fields(SyncLog.memoryClaim, ref)
        if deleted {
            try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE ref = ? AND invalid_at IS NULL", [at, ref])
            return
        }
        let appended = (try db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'entry'",
                                    ["\(SyncLog.memoryEntity).claims", ref]).first?.first as? String).map(SyncLog.object) ?? [:]
        var values = merged.filter { $0.value != nil }
        if let text = appended["text"] as? String { values["text"] = text }
        if let old = try db.rows("SELECT entity FROM memory_claims WHERE ref = ?", [ref]).first?.first as? String {
            try update("memory_claims", key: "ref", ref, ["entity", "text", "date", "sources", "pinned", "work"], values)
            // A claim with no tombstone is valid on the node that wrote it. A page delete here may have invalidated it before the move
            // off that page arrived, so it is made valid again. A claim on a deleted page is invalid, as the page delete leaves it, also
            // when it moved there on another node that had not seen the delete yet.
            let entity = Self.text(values["entity"] ?? nil) ?? old
            if try hides(page: entity, latest(SyncLog.memoryClaim, ref)) {
                try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE ref = ? AND invalid_at IS NULL", [at, ref])
            } else {
                try db.execute("UPDATE memory_claims SET invalid_at = NULL WHERE ref = ? AND invalid_at IS NOT NULL", [ref])
            }
            // The page it left goes once it is deleted and no fact refers to it, as a page delete does.
            if entity != old, try tombstoned(SyncLog.memoryEntity, old),
               try db.rows("SELECT 1 FROM memory_claims WHERE entity = ? LIMIT 1", [old]).isEmpty {
                try db.execute("DELETE FROM memory_entities WHERE id = ?", [old])
            }
        } else if let entity = Self.text(values["entity"] ?? nil), let text = Self.text(values["text"] ?? nil) {
            let first = outcome.applied.first { $0.op == .append && $0.entry == ref }
            let args: [Database.Value] = [entity, text, Self.text(values["date"] ?? nil) ?? "", Self.text(values["sources"] ?? nil) ?? "",
                      values["pinned"] as? Int64 ?? 0, values["work"] as? Int64 ?? 0, ref, first?.nodeID, first?.agentID.map { SyncLog.localAgentID($0, node: node) },
                      try hides(page: entity, latest(SyncLog.memoryClaim, ref)) ? at : nil]
            try db.execute("""
                INSERT INTO memory_claims(entity, text, date, sources, pinned, work, ref, node_id, agent_id, invalid_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, args)
        }
        // A claim that lands on a deleted page whose row went here brings the row back for its history, also when this batch does not
        // touch the page itself.
        if let entity = try db.rows("SELECT entity FROM memory_claims WHERE ref = ?", [ref]).first?.first as? String,
           try tombstoned(SyncLog.memoryEntity, entity), try !exists("memory_entities", "id", entity) {
            try memoryEntity(entity)
            try indexClaims(where: "entity", entity)
        }
    }

    private func memoryLink(_ key: String) throws {
        guard let (from, type, to) = SyncLog.linkParts(key) else { return }
        let (values, deleted) = try fields(SyncLog.memoryLink, key)
        // A link to a deleted page goes with the page, as a page delete removes it, also when another node linked it before it saw the delete.
        let version = try latest(SyncLog.memoryLink, key)
        if try deleted || hides(page: from, version) || hides(page: to, version) {
            try db.execute("DELETE FROM memory_links WHERE from_entity = ? AND type = ? AND to_entity = ?", [from, type, to])
            return
        }
        if try !db.rows("SELECT 1 FROM memory_links WHERE from_entity = ? AND type = ? AND to_entity = ?", [from, type, to]).isEmpty {
            // Only the fields with a value: a column of a link is never null, and a forgotten value is logged as `null`.
            let present = ["first_seen", "last_seen", "count", "sources"].filter { (values[$0] ?? nil) != nil }
            guard !present.isEmpty else { return }
            try db.execute("UPDATE memory_links SET \(present.map { "\($0) = ?" }.joined(separator: ", ")) WHERE from_entity = ? AND type = ? AND to_entity = ?",
                           present.map { values[$0] ?? nil } + [from, type, to])
        } else {
            let first = Self.real(values["first_seen"] ?? nil) ?? at
            let args: [Database.Value] = [from, to, type, first, Self.real(values["last_seen"] ?? nil) ?? first, values["count"] as? Int64 ?? 1,
                      Self.text(values["sources"] ?? nil) ?? ""]
            try db.execute("""
                INSERT INTO memory_links(from_entity, to_entity, type, first_seen, last_seen, count, sources) VALUES(?, ?, ?, ?, ?, ?, ?)
                """, args)
        }
    }
}
