import Foundation

/// The Today screen of a Mac (the brief and the recap) as the phone draws it. A Mac logs one `today` record for each kind under
/// `<node>/<kind>` and replaces its fields when the lists change. Nothing deletes a record, so the log holds two records per Mac, and
/// keeps only the latest change of each field.
///
/// The phone cannot build Today itself: the recap reads the Mac's activity log (finished turns, resolved alerts), which no record
/// carries, and `BriefBuilder` is not part of the iOS app. The fields are what the rows draw, each text cut to a length, and a list
/// has at most `maxTodayItems` rows. The log never holds a transcript, an alert's detail or terminal output.
extension SyncLog {
    package static let today = "today"

    /// The two screens of Today, as `GET /v1/today?kind=` names them.
    package static let todayKinds = ["brief", "recap"]

    /// `title` is the heading, `lines` the bubble text as a JSON array, `sections` the rows as JSON (`TodaySection`).
    package static let todayFields = ["title", "lines", "sections"]

    /// The most rows one kind logs, over all its sections, in the order the screen shows them.
    package static let maxTodayItems = 100

    private static let todayTextLimit = 200

    /// The record id of one kind of the Mac `node`.
    package static func todayID(node: String, kind: String) -> String { "\(node)/\(kind)" }

    /// A Today list as the fields of its record: what the screen draws, cut to a length and to `maxTodayItems` rows.
    package static func todayFields(_ today: RemoteToday) -> [(String, Database.Value)] {
        func cut(_ text: String) -> String { String(text.prefix(todayTextLimit)) }
        var room = maxTodayItems
        let sections = today.sections.map { section -> TodaySection in
            let items = section.items.prefix(room).map { item in
                TodayItem(id: cut(item.id), symbol: String(item.symbol.prefix(100)), title: cut(item.title), subtitle: item.subtitle.map(cut),
                          target: TodayTarget(type: item.target.type, id: cut(item.target.id), url: item.target.url.map { String($0.prefix(500)) }))
            }
            room -= items.count
            return TodaySection(id: cut(section.id), title: cut(section.title), items: Array(items))
        }
        return [("title", cut(today.title)), ("lines", encodeJSON(today.lines.prefix(4).map(cut))), ("sections", encodeJSON(sections))]
    }

    /// The fields as text, for a writer to tell whether a list changed since it logged it.
    package static func todayContent(_ today: RemoteToday) -> String {
        todayFields(today).map { "\($0.0)=\(json($0.1))" }.joined(separator: "\n")
    }

    /// Logs one kind of this node. The log writes only the fields whose value differs. Does nothing when the database has no change log.
    package static func logToday(_ db: Database.Connection, _ list: RemoteToday, node: String, now: Date = Date()) throws {
        let id = todayID(node: node, kind: list.kind)
        try log(db, Snapshot(type: today, id: id, fields: todayFields(list)), agent: nil, now: now)
        // A field's older values are of no use to a node that has not synced: the latest one replaces them. Without this, every
        // rebuild would keep tens of KB of superseded `sections` for good.
        try db.execute("""
            DELETE FROM sync_changes WHERE record_type = ? AND record_id = ? AND NOT EXISTS (
                SELECT 1 FROM sync_versions v WHERE v.record_type = sync_changes.record_type AND v.record_id = sync_changes.record_id
                AND v.field = sync_changes.field AND v.version = sync_changes.version)
            """, [today, id])
    }

    /// One kind of the Mac `node` as that Mac logged it. Nil before the Mac logged it, and for a record
    /// with a field another node changed or one this version cannot read.
    package static func todayList(_ db: Database.Connection, node: String, kind: String) throws -> RemoteToday? {
        let id = todayID(node: node, kind: kind)
        guard let record = try syncedRecords(db, type: today, node: node, prefix: id).first(where: { $0.key == id })?.value, !record.deleted,
              let title = record.text("title"), let lines = record.text("lines"), let sections = record.text("sections"),
              let decodedLines = try? JSONDecoder().decode([String].self, from: Data(lines.utf8)),
              let decodedSections = try? JSONDecoder().decode([TodaySection].self, from: Data(sections.utf8)) else { return nil }
        return RemoteToday(kind: kind, title: title, lines: decodedLines, sections: decodedSections)
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}
