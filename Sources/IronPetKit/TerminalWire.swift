import Foundation

/// The terminal socket, `GET /v1/terminal`. One socket carries one pseudo-terminal, so a view that opens twice opens two sockets.
///
/// Text frames are JSON control messages. Binary frames are the terminal's bytes: from the phone, what the person typed, and from
/// the Mac, what the process wrote. Bytes sent before `terminal.opened` are dropped.
public enum TerminalWire {
    /// Largest and smallest terminal the Mac makes. A size outside it is clamped, so a bad value cannot allocate a huge screen.
    public static let sizeRange = 1...500

    /// The largest binary frame either side sends. The Mac cuts output into frames of at most this size.
    public static let maxFrame = 16 << 10

    public static func clamp(_ value: Int) -> Int { min(max(value, sizeRange.lowerBound), sizeRange.upperBound) }

    static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
}

/// Text messages the phone sends.
public enum TerminalClientMessage: Equatable, Sendable {
    /// Starts the process. `dashboard` is the dashboard whose approved prefixes the command must match.
    case open(dashboard: String, command: [String], cols: Int, rows: Int)
    case resize(cols: Int, rows: Int)
    /// The card or the dashboard went away. The Mac hangs the process up.
    case close

    public var json: String {
        switch self {
        case .open(let dashboard, let command, let cols, let rows):
            return TerminalWire.encode(["type": "terminal.open", "dashboard": dashboard, "command": command, "cols": cols, "rows": rows])
        case .resize(let cols, let rows): return TerminalWire.encode(["type": "terminal.resize", "cols": cols, "rows": rows])
        case .close: return TerminalWire.encode(["type": "terminal.close"])
        }
    }

    /// Nil for text that is not a message of the terminal protocol. Sizes are clamped to `TerminalWire.sizeRange`.
    public static func parse(_ text: String) -> TerminalClientMessage? {
        guard let object = TerminalWire.decode(text), let type = object["type"] as? String else { return nil }
        let size = { (key: String) -> Int? in (object[key] as? Int).map(TerminalWire.clamp) }
        switch type {
        case "terminal.open":
            guard let dashboard = object["dashboard"] as? String, !dashboard.isEmpty,
                  let command = object["command"] as? [String], let cols = size("cols"), let rows = size("rows") else { return nil }
            return .open(dashboard: dashboard, command: command, cols: cols, rows: rows)
        case "terminal.resize":
            guard let cols = size("cols"), let rows = size("rows") else { return nil }
            return .resize(cols: cols, rows: rows)
        case "terminal.close": return .close
        default: return nil
        }
    }
}

/// Text messages the Mac sends.
public enum TerminalServerMessage: Equatable, Sendable {
    /// The process runs. Output follows as binary frames.
    case opened
    /// No process started. `needs_approval`: the dashboard has not approved this command. `invalid`: the request was malformed or a
    /// terminal is open on this socket already. `unavailable`: the Mac could not start the process.
    case refused(reason: String)
    /// The process ended. `status` is its exit status, or nil when a signal ended it.
    case exited(status: Int?)

    public static let needsApproval = "needs_approval"
    public static let invalid = "invalid"
    public static let unavailable = "unavailable"

    public var json: String {
        switch self {
        case .opened: return TerminalWire.encode(["type": "terminal.opened"])
        case .refused(let reason): return TerminalWire.encode(["type": "terminal.refused", "reason": reason])
        case .exited(let status):
            var object: [String: Any] = ["type": "terminal.exit"]
            if let status { object["status"] = status }
            return TerminalWire.encode(object)
        }
    }

    public static func parse(_ text: String) -> TerminalServerMessage? {
        guard let object = TerminalWire.decode(text), let type = object["type"] as? String else { return nil }
        switch type {
        case "terminal.opened": return .opened
        case "terminal.refused": return .refused(reason: object["reason"] as? String ?? TerminalServerMessage.invalid)
        case "terminal.exit": return .exited(status: object["status"] as? Int)
        default: return nil
        }
    }
}
