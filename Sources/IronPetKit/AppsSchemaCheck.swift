import Foundation

/// A small JSON Schema check for the arguments of `apps_call`, on the Mac and on the iPhone: `type`, `required`, `enum`, nested `properties` and array `items`.
/// It catches what a model gets wrong most often (a missing field, a number sent as text) before a server sees the call. Anything the
/// schema says that this check does not know is left to the server.
public enum SchemaCheck {
    /// The problems with `value` against `schema`, one line each: "<field>: expected <type>", "<field> is required" or
    /// "<field>: expected one of a, b". An empty list means the arguments pass.
    public static func problems(_ value: Any?, schema: [String: Any], path: String = "") -> [String] {
        var found: [String] = []
        check(value, schema, path, &found)
        return found
    }

    /// The type to show for a schema, such as `string`, `integer` or `string or null`. `any` when the schema names none.
    public static func typeName(_ schema: [String: Any]) -> String {
        if let type = schema["type"] as? String {
            if type == "array", let items = schema["items"] as? [String: Any], let inner = items["type"] as? String { return "array of \(inner)" }
            return type
        }
        if let types = schema["type"] as? [String], !types.isEmpty { return types.joined(separator: " or ") }
        if schema["enum"] != nil { return "one of the listed values" }
        for key in ["anyOf", "oneOf"] {
            if let options = schema[key] as? [[String: Any]], !options.isEmpty { return options.map(typeName).joined(separator: " or ") }
        }
        return "any"
    }

    private static func check(_ value: Any?, _ schema: [String: Any], _ path: String, _ found: inout [String]) {
        let label = path.isEmpty ? "arguments" : path
        let types: [String] = (schema["type"] as? String).map { [$0] } ?? (schema["type"] as? [String]) ?? []
        if let value, !(value is NSNull) || types.contains("null") {
            if !types.isEmpty, !types.contains(where: { matches(value, $0) }) {
                found.append("\(label): expected \(typeName(schema))")
                return
            }
            if let allowed = schema["enum"] as? [Any], !allowed.contains(where: { same($0, value) }) {
                found.append("\(label): expected one of \(allowed.map { "\($0)" }.joined(separator: ", "))")
                return
            }
        } else if value is NSNull, !types.isEmpty {
            found.append("\(label): expected \(typeName(schema))")
            return
        }
        if let object = value as? [String: Any] {
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for name in (schema["required"] as? [String] ?? []) where object[name] == nil {
                found.append("\(join(path, name)) is required")
            }
            for (name, inner) in object.sorted(by: { $0.key < $1.key }) {
                if let inner = properties[name] as? [String: Any] { check(object[name], inner, join(path, name), &found) }
            }
        } else if let list = value as? [Any], let items = schema["items"] as? [String: Any] {
            for (index, element) in list.enumerated() { check(element, items, "\(path)[\(index)]", &found) }
        }
    }

    private static func join(_ path: String, _ name: String) -> String { path.isEmpty ? name : "\(path).\(name)" }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return String(cString: number.objCType) == "c"
    }

    private static func matches(_ value: Any, _ type: String) -> Bool {
        switch type {
        case "string": return value is String
        case "boolean": return isBool(value)
        case "integer":
            guard let number = value as? NSNumber, !isBool(value) else { return false }
            return number.doubleValue == number.doubleValue.rounded()
        case "number": return value is NSNumber && !isBool(value)
        case "object": return value is [String: Any]
        case "array": return value is [Any]
        case "null": return value is NSNull
        default: return true
        }
    }

    private static func same(_ a: Any, _ b: Any) -> Bool {
        if let a = a as? String, let b = b as? String { return a == b }
        if let a = a as? NSNumber, let b = b as? NSNumber { return a == b }
        return false
    }
}
