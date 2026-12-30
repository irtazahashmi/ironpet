#if DEBUG
import Foundation
import IronPetCore

/// A model that plays a fixed script, for the check of the voice agent on two computers. Only a debug build has it, and only with
/// `IRONPET_DESKTOP_SCRIPT=<file>`, a JSON list of turns, each a list of `{"name": ..., "args": {...}}` tool calls. The script is the
/// made-up model: it needs no key and sends nothing anywhere. A string argument `"@Name"` becomes the id of the first element of the
/// screen's tree whose line holds `Name`, so a script does not depend on the numbers of a tree. The tree is read from the screen block
/// of the turn (`[12] button "Name"`), so the ids are the ones the agent itself would give.
// @unchecked Sendable: `next` is only touched under `lock`; `turns` never changes after init.
package final class ScriptedDesktopProvider: DesktopModelProvider, @unchecked Sendable {
    package static let variable = "IRONPET_DESKTOP_SCRIPT"
    package let name = "Scripted model"
    private let lock = NSLock()
    private var turns: [[DesktopToolCall]]
    private var next = 0

    package init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let path = environment[Self.variable], let data = FileManager.default.contents(atPath: path),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[[String: Any]]] else { return nil }
        turns = list.map { $0.compactMap { item in (item["name"] as? String).map { DesktopToolCall(name: $0, args: item["args"] as? [String: Any] ?? [:]) } } }
    }

    /// Replaces `"@Name"` values (also inside lists and objects) by the id of the line that holds `Name`.
    package static func resolve(_ value: [String: Any], in tree: String) -> [String: Any] {
        func walk(_ any: Any) -> Any {
            if let text = any as? String, text.hasPrefix("@") {
                let label = String(text.dropFirst())
                for line in tree.split(separator: "\n") where line.contains(label) {
                    if let open = line.firstIndex(of: "["), let close = line.firstIndex(of: "]"), let id = Int(line[line.index(after: open)..<close]) { return id }
                }
                return text
            }
            if let list = any as? [Any] { return list.map(walk) }
            if let object = any as? [String: Any] { return object.mapValues(walk) }
            return any
        }
        return value.mapValues(walk)
    }

    package func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let index: Int = lock.withLock { defer { next += 1 }; return next }
        var calls = index < turns.count ? turns[index] : []
        for number in calls.indices {
            calls[number].args = Self.resolve(calls[number].args, in: screen.text)
            calls[number].id = "script\(index)-\(number)"
            _ = await run(calls[number])
        }
        return DesktopTurn(text: calls.isEmpty ? "Nothing to do." : "", calls: calls, stopReason: "end_turn", headers: 0.01, firstCall: calls.isEmpty ? nil : 0.02, total: 0.03)
    }
}
#endif
