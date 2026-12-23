import Foundation

/// The last few requests of the desktop agent, so "no, the other one" or "an hour later" can refer back. A request is kept as the
/// user's words, what the agent did and what it answered. Old screens, screenshots and typed text are never kept.
///
/// This lives in memory only. Nothing here is written to disk, and the log carries only the count (the timing table's "conversation"
/// row). The conversation ends after ten minutes without a request, when the app quits, or on `clear()`.
package struct DesktopConversation {
    package static let maxRequests = 5
    package static let maxAge: TimeInterval = 600

    private struct Entry {
        let at: Date
        let request: String
        let actions: [String]
        let answer: String
    }

    private var entries: [Entry] = []

    package init() {}

    /// How many earlier requests still count at `now`.
    package func count(at now: Date) -> Int { current(at: now).count }

    private func current(at now: Date) -> [Entry] {
        // A gap longer than `maxAge` since the last request ends the conversation.
        guard let last = entries.last, now.timeIntervalSince(last.at) < Self.maxAge else { return [] }
        return entries
    }

    /// Keeps a finished request. `actions` are the lines from `describe`, in the order they ran.
    package mutating func add(request: String, actions: [String], answer: String, at now: Date) {
        entries = current(at: now)
        entries.append(Entry(at: now, request: Self.clip(request, 300), actions: Self.shorten(actions), answer: Self.clip(answer, 400)))
        if entries.count > Self.maxRequests { entries.removeFirst(entries.count - Self.maxRequests) }
    }

    package mutating func clear() { entries = [] }

    /// Takes out the newest entry whose request is `request`, such as one that ended early and is going on.
    package mutating func removeLast(matching request: String) {
        let kept = Self.clip(request, 300)
        if let index = entries.lastIndex(where: { $0.request == kept }) { entries.remove(at: index) }
    }

    /// The text to put after a new request so the model sees the earlier ones, oldest first. Nil when none count.
    package func earlier(at now: Date) -> String? {
        let kept = current(at: now)
        guard !kept.isEmpty else { return nil }
        var out = "Earlier in this conversation, oldest first (already handled, for reference only):"
        for entry in kept {
            let minutes = Int(now.timeIntervalSince(entry.at) / 60)
            out += "\n- \(minutes == 0 ? "just now" : "\(minutes) min ago"), user: \"\(entry.request)\""
            if !entry.actions.isEmpty { out += "\n  you did: \(entry.actions.joined(separator: "; "))" }
            out += "\n  you answered: \(entry.answer)"
        }
        return out
    }

    /// One short line for an action that ran, for the model to read later. It names the control or the target, never typed text, and
    /// never a password field's name.
    package static func describe(_ call: DesktopToolCall, label: String = "", secure: Bool = false) -> String {
        switch call.name {
        case "open_app":
            return describing(call.name, call.args["name"] as? String)
        case "open_url":
            // Query strings and fragments can hold tokens.
            let url = (call.args["url"] as? String)?.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init)
            return describing(call.name, url)
        case "key":
            return describing(call.name, DesktopKeyList.combos(of: call).joined(separator: " "))
        case "system_key":
            // The key and the count, never the level.
            let count = DesktopToolCall.int(call.args["count"]).map { " x\($0)" } ?? ""
            return describing(call.name, ((call.args["name"] as? String) ?? "") + count)
        case "scroll":
            return describing(call.name, call.args["direction"] as? String)
        case "open_folder":
            return describing(call.name, call.args["name"] as? String)
        case "type_text":
            // The text can be anything the user said. Only its length is kept.
            let length = (call.args["text"] as? String)?.count ?? 0
            return "\(call.name) (\(length) characters)"
        default:
            return describing(call.name, secure ? nil : label)
        }
    }

    private static func describing(_ name: String, _ detail: String?) -> String {
        guard let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else { return name }
        return "\(name) \"\(clip(detail, 80))\""
    }

    /// A long run keeps its first three and last six steps.
    private static func shorten(_ actions: [String]) -> [String] {
        guard actions.count > 10 else { return actions }
        return Array(actions.prefix(3)) + ["… \(actions.count - 9) more …"] + Array(actions.suffix(6))
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
