import Foundation

/// The coding-agent sessions of a Mac (Claude Code, Codex and the others it watches) as the phone's Agents tab draws them. A Mac logs
/// each session that is not idle as a `coding_session` record under `<node>/<session id>`, and logs a delete when the session leaves its
/// list. This is a different record from `agent`, which is an agent of ironpet itself.
///
/// Only the Mac that owns a session logs it, so the phone reads a Mac's sessions from the records under that Mac's node id and from the
/// changes that node made. The log never holds terminal output: the fields are the ones a row of the Agents tab draws, each cut to a length.
extension SyncLog {
    package static let codingSession = "coding_session"

    /// Every field of a record. A session that comes back after its delete sets all of them again (`revivable`), so a field the session
    /// does not have is logged as `null` and never left out.
    package static let codingSessionFields = ["source", "source_name", "status", "status_label", "workspace", "prompt", "detail", "summary", "updated"]

    /// The most sessions a Mac logs at once, the most urgent first. The Mac's own list has no cap, and a screen of a hundred rows is
    /// already more than anyone reads.
    package static let maxCodingSessions = 100

    private static let textLimit = 500

    /// The record id of a session of the Mac `node`.
    package static func codingSessionID(node: String, session: String) -> String { "\(node)/\(session)" }

    /// A session as the fields of its record: what a row of the Agents tab draws, and nothing else. `detail` is only the question a
    /// session waits on (`needs_input`). For a failed session it holds the error text of a tool, which can be terminal output, so it is
    /// not logged. The last reply and the edited files are not logged either: the row shows `summary`, a line made from them.
    package static func codingSessionFields(_ agent: RemoteAgent) -> [(String, Database.Value)] {
        func cut(_ text: String?) -> String? { text.map { String($0.prefix(textLimit)) } }
        return [
            ("source", agent.source), ("source_name", agent.sourceName), ("status", agent.status.rawValue), ("status_label", agent.statusLabel),
            ("workspace", String(agent.workspace.prefix(200))), ("prompt", cut(agent.prompt)),
            ("detail", agent.status == .needsInput ? cut(agent.detail) : nil), ("summary", cut(agent.summary)),
            ("updated", agent.updated.timeIntervalSince1970),
        ]
    }

    /// The fields of a session without `updated`, as JSON text, for a writer to tell whether the session changed since it logged it.
    package static func codingSessionContent(_ agent: RemoteAgent) -> String {
        codingSessionFields(agent).filter { $0.0 != "updated" }.map { "\($0.0)=\(json($0.1))" }.joined(separator: "\n")
    }

    /// Logs a session of this node. Does nothing when the database has no change log.
    package static func logCodingSession(_ db: Database.Connection, _ agent: RemoteAgent, node: String, now: Date = Date()) throws {
        try log(db, Snapshot(type: codingSession, id: codingSessionID(node: node, session: agent.id), fields: codingSessionFields(agent)),
                agent: nil, now: now)
    }

    /// The ids of the sessions this node has logged and not deleted, for a writer to delete the ones that left its list.
    package static func loggedCodingSessions(_ db: Database.Connection, node: String) throws -> [String] {
        let prefix = codingSessionID(node: node, session: "")
        return try syncedRecords(db, node: node, prefix: prefix).filter { !$0.value.deleted }.keys.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    /// The sessions of the Mac `node` as that Mac logged them, the most recently updated first. A record with a field another node
    /// changed, or one that lacks a field this version needs, is left out.
    package static func codingSessions(_ db: Database.Connection, node: String) throws -> [RemoteAgent] {
        let prefix = codingSessionID(node: node, session: "")
        return try syncedRecords(db, node: node, prefix: prefix).compactMap { id, record -> RemoteAgent? in
            let text = record.text
            guard !record.deleted, let source = text("source"), let status = text("status").flatMap(AgentStatusName.init(rawValue:)),
                  let workspace = text("workspace"), let updated = record.number("updated") else { return nil }
            return RemoteAgent(id: String(id.dropFirst(prefix.count)), source: source, sourceName: text("source_name") ?? source, status: status,
                               statusLabel: text("status_label") ?? status.rawValue, workspace: workspace, prompt: text("prompt"),
                               detail: text("detail"), summary: text("summary"),
                               updated: Date(timeIntervalSince1970: updated))
        }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }

    /// Removes the changes and field versions of the sessions that are deleted, and keeps each tombstone, so a node that has not seen
    /// the delete still gets it and a vector still counts it. Without this, a Mac that runs sessions all day would log every state of
    /// every session for good. Returns how many records it cleared. A session that came back after its delete is not deleted, and stays.
    @discardableResult
    package static func pruneEndedCodingSessions(_ db: Database.Connection) throws -> Int { try pruneEnded(db, codingSession) }

    /// `pruneEndedCodingSessions` for any revivable record type whose history is only worth keeping while it is live (the alerts too).
    @discardableResult
    package static func pruneEnded(_ db: Database.Connection, _ type: String) throws -> Int {
        var cleared = 0
        let tombstones = try db.rows("SELECT record_id FROM sync_versions WHERE record_type = ? AND field = ''", [type]).compactMap { $0[0] as? String }
        for id in tombstones {
            var versions: [String: FieldVersion] = [:]
            for row in try db.rows("SELECT field, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) {
                if let field = row[0] as? String, let version = (row[1] as? String).flatMap(FieldVersion.init) { versions[field] = version }
            }
            guard versions.count > 1, deleted(type, tombstone: versions[""], field: { versions[$0] }) else { continue }
            try db.execute("DELETE FROM sync_changes WHERE record_type = ? AND record_id = ? AND field <> ''", [type, id])
            try db.execute("DELETE FROM sync_versions WHERE record_type = ? AND record_id = ? AND field <> ''", [type, id])
            cleared += 1
        }
        return cleared
    }

    // MARK: Reading

    package struct SyncedRecord {
        var fields: [String: String] = [:]
        var deleted = false
        /// The version of the delete, and so the node that made it.
        var tombstone: FieldVersion?

        package func text(_ field: String) -> String? { fields[field].map(SyncLog.value) as? String }

        package func number(_ field: String) -> Double? {
            switch fields[field].map(SyncLog.value) {
            case let v as Double: return v
            case let v as Int64: return Double(v)
            default: return nil
            }
        }
    }

    /// The records under `prefix` whose every stored field was logged by `node`: another node cannot make a Mac show a session it did
    /// not run, by logging a record under that Mac's prefix.
    /// `anyNodeDeletes` lets a delete of another node count, for a record the phone may dismiss (alerts).
    package static func syncedRecords(_ db: Database.Connection, type: String = codingSession, node: String, prefix: String,
                                      anyNodeDeletes: Bool = false) throws -> [String: SyncedRecord] {
        let rows = try db.rows("""
            SELECT v.record_id, v.field, v.value, v.version FROM sync_versions v
            WHERE v.record_type = ? AND substr(v.record_id, 1, ?) = ? AND (\(anyNodeDeletes ? "v.field = '' OR" : "") EXISTS (
                SELECT 1 FROM sync_changes c WHERE c.record_type = v.record_type AND c.record_id = v.record_id AND c.field = v.field
                AND c.version = v.version AND c.node_id = ?))
            """, [type, Int64(prefix.count), prefix, node])
        var versions: [String: [String: FieldVersion]] = [:]
        var result: [String: SyncedRecord] = [:]
        for row in rows {
            guard let id = row[0] as? String, let field = row[1] as? String, let text = row[2] as? String,
                  let version = (row[3] as? String).flatMap(FieldVersion.init) else { continue }
            versions[id, default: [:]][field] = version
            if !field.isEmpty { result[id, default: SyncedRecord()].fields[field] = text }
        }
        for (id, stored) in versions {
            result[id, default: SyncedRecord()].tombstone = stored[""]
            result[id, default: SyncedRecord()].deleted = deleted(type, tombstone: stored[""]) { stored[$0] }
        }
        return result
    }
}
