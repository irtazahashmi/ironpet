import Foundation
import IronPetKit

/// Things that two devices made separately and that must exist once after they pair (#705). `SyncLog.apply` runs this after the
/// merge wrote its tables, so each device decides from the same log and arrives at the same result. Every decision is a function of
/// the records alone (a lower id, a later change time, a lower node id on a tie), so running it again on any device changes nothing.
///
/// Agents 2 and up with the same name and setup merge into one. The lowest id survives, as with speaker voices (`SyncVoices`): the
/// other rows are deleted, and the delete is logged as this device's change. Threads and automations that name a deleted agent are
/// logged as moved to the survivor, and marked so their files take it.
///
/// An automation id that both devices created on their own would otherwise take each field from whichever device changed it last,
/// which can mix two definitions and two hosts. The definition whose latest change is the newest wins as a whole, and its values are
/// logged as this device's changes, above the other definition's versions. A `merge` field on the record names the creators the
/// decision covered, so a device that receives it later does not decide again.
extension SyncLog {
    /// The log field that records a resolved automation. It is not an automation setting, so no file holds it.
    static let automationMergeField = "merge"

    /// Returns how many agents became one and how many automations were resolved, for the pairing summary.
    @discardableResult
    static func mergeDuplicates(_ db: Database.Connection, _ outcome: SyncMerge.Outcome, node: String, now: Date) throws -> SyncSummary.Merged {
        var merged = SyncSummary.Merged()
        merged.agents = try mergeAgents(db, now: now)
        for record in outcome.records where record.type == automation {
            if try mergeAutomation(db, record.id, now: now) { merged.automations += 1 }
        }
        return merged
    }

    // MARK: Agents

    private static func mergeAgents(_ db: Database.Connection, now: Date) throws -> Int {
        var groups: [String: [String]] = [:]
        let rows = try db.rows("""
            SELECT id, name, agent_cli, model, cli_models, instructions, permissions, voice_model, device_id FROM agents ORDER BY id
            """)
        for row in rows {
            guard let id = row[0] as? String, id != AgentID.default.rawValue, !id.hasSuffix("/" + AgentID.default.rawValue) else { continue }
            let key = row[1...].map { value -> String in
                switch value {
                case let text as String: return "s" + text
                default: return "n"
                }
            }.joined(separator: "\u{1}")
            groups[key, default: []].append(id)
        }
        var moved: [String: String] = [:]
        for ids in groups.values where ids.count > 1 {
            let survivor = ids.min()!
            for id in ids where id != survivor {
                try db.execute("DELETE FROM agents WHERE id = ?", [id])
                try logDelete(db, agent, id, agent: .default, now: now)
                try db.execute("DELETE FROM sync_dirty WHERE record_type = ? AND record_id = ?", [agent, id])
                moved[id] = survivor
            }
        }
        guard !moved.isEmpty else { return 0 }
        for (type, field) in [(automation, "agentId"), (chatThread, "agent_id")] {
            var records: [SyncMerge.Record] = []
            for (loser, survivor) in moved.sorted(by: { $0.key < $1.key }) {
                let named = try db.rows("SELECT record_id FROM sync_versions WHERE record_type = ? AND field = ? AND value = ?",
                                        [type, field, json(loser)]).compactMap { $0[0] as? String }
                for id in named where try version(db, type, id, "") == nil {
                    try log(db, Snapshot(type: type, id: id, fields: [(field, survivor)]), agent: .default, now: now)
                    records.append(SyncMerge.Record(type, id))
                }
            }
            try SyncFiles.mark(db, records)
        }
        return moved.count
    }

    // MARK: Automations

    private struct Logged {
        var node: String, sequence: Int64, field: String, version: FieldVersion, value: String, at: Double
    }

    private static func mergeAutomation(_ db: Database.Connection, _ id: String, now: Date) throws -> Bool {
        guard try version(db, automation, id, "") == nil else { return false }
        let all = try db.rows("""
            SELECT node_id, sequence, field, version, value, at FROM sync_changes WHERE record_type = ? AND record_id = ? AND op = 'set'
            ORDER BY node_id, sequence
            """, [automation, id]).compactMap { row -> Logged? in
            guard let node = row[0] as? String, let sequence = row[1] as? Int64, let field = row[2] as? String,
                  let version = (row[3] as? String).flatMap(FieldVersion.init), let value = row[4] as? String, let at = row[5] as? Double
            else { return nil }
            return Logged(node: node, sequence: sequence, field: field, version: version, value: value, at: at)
        }
        let byNode = Dictionary(grouping: all, by: \.node)
        // What each node logged before it resolved the record: its own definition.
        var originals: [String: [Logged]] = [:]
        var covered = Set<String>()
        for (node, changes) in byNode {
            let marker = changes.filter { $0.field == automationMergeField }
            for change in marker { covered.formUnion((SyncLog.value(change.value) as? String ?? "").split(separator: ",").map(String.init)) }
            let limit = marker.map(\.sequence).min() ?? Int64.max
            originals[node] = changes.filter { $0.sequence < limit && $0.field != automationMergeField }
        }
        // A node made the automation when its first logged run holds the fields every automation has. One that received it logs
        // the fields it edited, which is not a definition.
        let required: Set<String> = ["name", "trigger", "action"]
        let creators = originals.filter { _, changes in
            guard let first = changes.min(by: { $0.sequence < $1.sequence }) else { return false }
            return required.isSubset(of: Set(changes.filter { $0.at == first.at }.map(\.field)))
        }.keys.sorted()
        guard creators.count > 1, !Set(creators).isSubset(of: covered) else { return false }
        func latest(_ node: String) -> Double { originals[node]?.map(\.at).max() ?? 0 }
        let winner = creators.sorted { latest($0) != latest($1) ? latest($0) > latest($1) : $0 < $1 }[0]
        var fields: [(String, Database.Value)] = [(automationMergeField, creators.joined(separator: ","))]
        for field in SyncFiles.automationFields {
            let value = originals[winner]?.filter { $0.field == field }.max { $0.version < $1.version }?.value ?? "null"
            fields.append((field, JSONText(value)))
        }
        try log(db, Snapshot(type: automation, id: id, fields: fields), agent: .default, now: now)
        try SyncFiles.mark(db, [SyncMerge.Record(automation, id)])
        return true
    }
}
