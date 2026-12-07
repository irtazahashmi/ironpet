import Foundation

/// The labels of an inbox item. They are free text, kept with the case the user typed and compared without it, so "Car" and "car" are
/// one label. An item stores them as the `labels` field of its `inbox_item` record: the text of a JSON array of strings, such as
/// `["car","home"]`. A node that does not know the field ignores it, and one that clears the labels writes `[]`.
public enum InboxLabels {
    public static let maxLabels = 10
    public static let maxLength = 40

    /// The labels on one line each, trimmed and clamped, without empty ones or ones that repeat an earlier label in another case.
    public static func clean(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in labels {
            let label = line(raw)
            guard !label.isEmpty, seen.insert(key(label)).inserted else { continue }
            result.append(label)
            if result.count == maxLabels { break }
        }
        return result
    }

    /// The labels in a stored field value. Nil, an empty string and text that is not a JSON array of strings have none.
    public static func parse(_ text: String?) -> [String] {
        guard let text, let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return clean(array.compactMap { $0 as? String })
    }

    /// The stored field value for `labels`: cleaned, as a JSON array without spaces, so the same labels always give the same text.
    public static func encode(_ labels: [String]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: clean(labels), options: [.withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    /// Whether `labels` has `label`, in any case.
    public static func contains(_ labels: [String], _ label: String) -> Bool {
        let wanted = key(line(label))
        return labels.contains { key($0) == wanted }
    }

    /// Every label in use across `lists`, once each in its first spelling, sorted without regard to case.
    public static func inUse(_ lists: [[String]]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for label in lists.joined() where seen.insert(key(label)).inserted { result.append(label) }
        return result.sorted { key($0) < key($1) }
    }

    /// The labels in `used` that start with `typed` and are not in `chosen` yet. With nothing typed, every unchosen label.
    public static func suggestions(typed: String, used: [String], chosen: [String]) -> [String] {
        let prefix = key(line(typed))
        return used.filter { label in
            !contains(chosen, label) && (prefix.isEmpty || key(label).hasPrefix(prefix))
        }
    }

    private static func key(_ label: String) -> String { label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    private static func line(_ text: String) -> String {
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            scalar.properties.generalCategory == .control ? " " : scalar
        }))
        let folded = cleaned.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return folded.count > maxLength ? String(folded.prefix(maxLength)).trimmingCharacters(in: .whitespaces) : folded
    }
}
