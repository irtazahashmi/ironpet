import Foundation

/// The parts of an `apps_search`, `apps_describe` and `apps_call` answer that the Mac and the iPhone shape the same way: the summary of a
/// tool, its required arguments, the field filter and the JSON text.
public enum AppsAnswer {
    /// The first two sentences of `description`, at most 240 characters.
    public static func summary(of description: String?) -> String {
        let flat = (description ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        var sentences: [String] = []
        var current = ""
        let characters = Array(flat)
        for (index, character) in characters.enumerated() {
            current.append(character)
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            if ".!?".contains(character), next == " " {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                if sentences.count == 2 { break }
            }
        }
        if sentences.count < 2, !current.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(current.trimmingCharacters(in: .whitespaces)) }
        let joined = sentences.joined(separator: " ")
        return joined.count > 240 ? String(joined.prefix(237)) + "..." : joined
    }

    /// The required arguments of an input schema with their types.
    public static func required(in schema: [String: Any]?) -> [(name: String, type: String)] {
        guard let schema else { return [] }
        let properties = schema["properties"] as? [String: Any] ?? [:]
        return (schema["required"] as? [String] ?? []).map { name in
            (name, SchemaCheck.typeName(properties[name] as? [String: Any] ?? [:]))
        }
    }

    /// Keeps only `fields` of a JSON result. A result that is not JSON, or no fields, passes unchanged.
    public static func keep(_ fields: [String], in text: String) -> String {
        guard !fields.isEmpty, let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return text }
        let wanted = Set(fields)
        func project(_ value: Any) -> Any? {
            if let list = value as? [Any] {
                let kept = list.compactMap(project)
                return kept.isEmpty ? nil : kept
            }
            guard let object = value as? [String: Any] else { return nil }
            if object.keys.contains(where: wanted.contains) { return object.filter { wanted.contains($0.key) } }
            // A wrapper such as `{"data": {"items": [...]}}`: look inside it.
            let inner = object.compactMapValues(project)
            return inner.isEmpty ? nil : inner
        }
        guard let kept = project(value) else { return "[]" }
        return compact(kept)
    }

    public static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// Pretty JSON with sorted keys, as the tools answer.
    public static func text(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    public static func compact(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
