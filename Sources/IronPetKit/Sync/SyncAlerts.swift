import Foundation

/// The open alerts of a Mac (`SignalStore`) as the phone's Alerts screen draws them. A Mac logs each open alert as an `alert` record under
/// `<node>/<alert id>`, and logs a delete when the alert closes. The phone dismisses an alert by logging a delete of the same record
/// from its own node, and the Mac closes the alert when it applies that delete (`AlertLog.applyDismissals`).
///
/// The log never holds the alert's full text, its links or its prompt: the fields are the ones a row of the Alerts screen draws, each cut
/// to a length, and `can_ask` says whether the row shows Ask Ghost.
extension SyncLog {
    package static let alert = "alert"

    /// Every field of a record. An alert id comes back when an automation raises it again after it was dismissed, so the record is
    /// revivable and a field the alert does not have is logged as `null`, never left out.
    package static let alertFields = ["title", "subtitle", "label", "symbol", "mood", "date", "can_ask", "url"]

    /// The most alerts a Mac logs at once. `SignalStore` keeps 50.
    package static let maxAlerts = 50

    private static let alertTextLimit = 500

    /// The record id of an alert of the Mac `node`.
    package static func alertID(node: String, alert: String) -> String { "\(node)/\(alert)" }

    /// An alert as the fields of its record: what a row of the Alerts screen draws, and nothing else.
    package static func alertFields(_ alert: RemoteAlert) -> [(String, Database.Value)] {
        func cut(_ text: String) -> String { String(text.prefix(alertTextLimit)) }
        return [
            ("title", cut(alert.title)), ("subtitle", cut(alert.subtitle)), ("label", String(alert.label.prefix(200))), ("symbol", String(alert.symbol.prefix(100))),
            ("mood", alert.mood), ("date", alert.date.timeIntervalSince1970), ("can_ask", alert.canAsk ? Int64(1) : Int64(0)),
            ("url", alert.url.map(cut)),
        ]
    }

    /// The fields of an alert without `date`, as text, for a writer to tell whether the alert changed since it logged it.
    package static func alertContent(_ alert: RemoteAlert) -> String {
        alertFields(alert).filter { $0.0 != "date" }.map { "\($0.0)=\(json($0.1))" }.joined(separator: "\n")
    }

    /// Logs an alert of this node. Does nothing when the database has no change log.
    package static func logAlert(_ db: Database.Connection, _ alert: RemoteAlert, node: String, now: Date = Date()) throws {
        try log(db, Snapshot(type: self.alert, id: alertID(node: node, alert: alert.id), fields: alertFields(alert)), agent: nil, now: now)
    }

    /// The ids of the alerts this node has logged and not deleted.
    package static func loggedAlerts(_ db: Database.Connection, node: String) throws -> [String] {
        let prefix = alertID(node: node, alert: "")
        return try syncedRecords(db, type: alert, node: node, prefix: prefix).filter { !$0.value.deleted }.keys.map { String($0.dropFirst(prefix.count)) }.sorted()
    }

    /// The alerts of the Mac `node` as that Mac logged them, newest first, without the ones deleted here or there. A record with a field
    /// another node changed, or one that lacks a field this version needs, is left out.
    package static func alerts(_ db: Database.Connection, node: String) throws -> [RemoteAlert] {
        let prefix = alertID(node: node, alert: "")
        return try syncedRecords(db, type: alert, node: node, prefix: prefix, anyNodeDeletes: true).compactMap { id, record -> RemoteAlert? in
            let text = record.text
            guard !record.deleted, let title = text("title"), let date = record.number("date") else { return nil }
            return RemoteAlert(id: String(id.dropFirst(prefix.count)), title: title, subtitle: text("subtitle") ?? "", label: text("label") ?? "",
                               symbol: text("symbol") ?? "exclamationmark.triangle.fill", mood: text("mood") ?? "needsInput",
                               date: Date(timeIntervalSince1970: date), canAsk: (record.number("can_ask") ?? 0) != 0, url: text("url"))
        }.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    /// The ids of the alerts of the Mac `node` that another node deleted and nothing raised again since: what a phone dismissed.
    package static func dismissedAlerts(_ db: Database.Connection, node: String) throws -> [String] {
        let prefix = alertID(node: node, alert: "")
        return try syncedRecords(db, type: alert, node: node, prefix: prefix, anyNodeDeletes: true)
            .filter { $0.value.deleted && ($0.value.tombstone.map { $0.node != node } ?? false) }
            .map { String($0.key.dropFirst(prefix.count)) }.sorted()
    }

    /// The phone dismisses an alert of the Mac `node`: a delete from this node. Nothing happens for an alert this phone never received.
    package static func dismissAlert(_ db: Database.Connection, _ id: String, node: String) throws {
        try logDelete(db, alert, alertID(node: node, alert: id), agent: nil)
    }
}
