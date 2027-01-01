import Foundation

/// The sources of a phone inbox item, as the `sources` column keeps them: the text of a JSON array of
/// `{kind, ref, url, label, entry}`. `entry` is the id the change log knows the source by, so a reopened item can derive its own.
enum InboxSources {
    static func decode(_ text: String?) -> [(source: RemoteSource, entry: String?)] {
        guard let text, let data = text.data(using: .utf8), let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return array.compactMap { object in
            guard let kind = object["kind"] as? String, let ref = object["ref"] as? String else { return nil }
            return (RemoteSource(kind: kind, ref: ref, url: object["url"] as? String, label: object["label"] as? String), object["entry"] as? String)
        }
    }

    static func encode(_ sources: [(source: RemoteSource, entry: String?)]) -> String {
        let array = sources.map { item -> [String: Any] in
            var object: [String: Any] = ["kind": item.source.kind, "ref": item.source.ref]
            if let url = item.source.url { object["url"] = url }
            if let label = item.source.label { object["label"] = label }
            if let entry = item.entry { object["entry"] = entry }
            return object
        }
        return (try? JSONSerialization.data(withJSONObject: array, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// The change log's text of one source: the object the Mac appends.
    static func json(_ source: RemoteSource) -> String {
        SyncLog.json(["kind": source.kind, "ref": source.ref, "url": source.url, "label": source.label])
    }

    /// The one source an item has when the log lists none, as the Mac makes it from the origin (`TaskSuggestion.firstSource`). An item with
    /// no origin is the user's own.
    static func fallback(_ entry: InboxEntry) -> [RemoteSource] {
        if let meeting = entry.meeting { return [RemoteSource(kind: "meeting", ref: meeting, url: entry.url, label: "Meeting")] }
        if let automation = entry.automation {
            let kind = automation.hasPrefix("agent:") ? String(automation.dropFirst("agent:".count)) : "automation"
            return [RemoteSource(kind: kind, ref: automation, url: entry.url, label: entry.automationName)]
        }
        return [RemoteSource(kind: "user", ref: "inbox")]
    }
}
