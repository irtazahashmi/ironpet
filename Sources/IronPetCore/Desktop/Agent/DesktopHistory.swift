import Foundation


/// The turns of one request, as text, and the messages built from them. The history only grows: a turn is added at the end and
/// nothing earlier changes, so each request starts with the bytes of the one before it and the provider reads that part from its
/// prompt cache. The screen is not here; it goes to the provider with each request and is never kept.
///
/// The one exception is a compaction (`DesktopCompaction`): past about 60,000 tokens the older turns are replaced once by one
/// summary, and the cache is written again from there. The history then only grows again until the next compaction.
package struct DesktopHistory {
    /// Tokens are estimated from the UTF-8 bytes of the request text.
    package static let bytesPerToken = 3.5
    /// A result text of an answer from the main agent or a reply that was waited for stays up to this long, as content.
    package static let answerLimit = 1_000
    static let answerTools: Set<String> = ["ask_main_agent", "wait"]

    private struct Turn {
        var text: String
        var calls: [DesktopToolCall]
        var results: [DesktopMessage.Result]
        /// What the user said while the turn ran, and the loop's own notes.
        var note: String
        var opaque: [String] = []
    }

    private var head: String
    private var progress: [String] = []
    private var turns: [Turn] = []
    /// The summary of the turns that were folded, or nil before the first compaction.
    package private(set) var summary: String?
    /// A compaction or a fold ran at least once.
    package private(set) var compacted = false

    /// `head` is the date and the request.
    package init(head: String) {
        self.head = head
    }

    package var turnCount: Int { turns.count }

    /// Adds the turn the model just took. `note` is what the loop writes after the results: the sentences the user said and any
    /// reminder. A turn with no calls has no results to carry.
    package mutating func add(text: String, calls: [DesktopToolCall], results: [DesktopMessage.Result], note: String = "",
                              opaque: [String] = []) {
        turns.append(Turn(text: text.isEmpty && calls.isEmpty ? "(no reply)" : text, calls: calls, results: results, note: note, opaque: opaque))
    }

    /// The messages to send.
    package var messages: [DesktopMessage] {
        var first = head
        if let summary { first += "\n\nSummary of the earlier steps of this task:\n" + summary }
        if !progress.isEmpty { first += "\n\nProgress so far (older steps, shortened):\n" + progress.joined(separator: "\n") }
        var out: [DesktopMessage] = [.user(first)]
        for turn in turns {
            out.append(.assistant(text: turn.text, calls: turn.calls, opaque: turn.opaque))
            out.append(turn.results.isEmpty ? .user(turn.note.isEmpty ? "(no result)" : turn.note) : .results(turn.results, note: turn.note))
        }
        return out
    }

    /// The estimated tokens of a request that sends `messages` with this system text and these tools.
    package func estimate(system: String, tools: [DesktopToolDef]) -> Int {
        Self.estimate(messages, system: system, tools: tools)
    }

    package static func estimate(_ messages: [DesktopMessage], system: String, tools: [DesktopToolDef]) -> Int {
        var bytes = system.utf8.count
        for tool in tools {
            bytes += tool.name.utf8.count + tool.description.utf8.count
            bytes += (try? JSONSerialization.data(withJSONObject: tool.schema).count) ?? 0
        }
        for message in messages {
            switch message {
            case .user(let text): bytes += text.utf8.count
            case .assistant(let text, let calls, let opaque):
                for item in opaque { bytes += item.utf8.count }
                bytes += text.utf8.count
                for call in calls { bytes += call.name.utf8.count + call.id.utf8.count + ((try? JSONSerialization.data(withJSONObject: call.args).count) ?? 2) }
            case .results(let results, let note):
                bytes += note.utf8.count
                for result in results { bytes += result.outcome.text.utf8.count + result.call.id.utf8.count }
            }
        }
        return Int((Double(bytes) / bytesPerToken).rounded(.up))
    }

    /// The text of the oldest `count` turns, for the summary call: the earlier summary and progress lines first, then each turn with its
    /// calls and arguments, its results and its note. A turn goes whole, so no call is left without its result.
    package func foldedText(oldest count: Int) -> String {
        var lines: [String] = []
        if let summary { lines.append("Summary so far:\n" + summary) }
        lines.append(contentsOf: progress)
        for (index, turn) in turns.prefix(count).enumerated() {
            lines.append("Step \(index + 1):")
            if !turn.text.isEmpty { lines.append("  The agent wrote: " + Self.clip(turn.text, 600)) }
            for call in turn.calls {
                let args = (try? JSONSerialization.data(withJSONObject: call.args, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                lines.append("  Action: \(call.name) \(Self.clip(args, 400))")
            }
            for result in turn.results {
                lines.append("  Result of \(result.call.name)\(result.outcome.isError ? " (error)" : ""): " + Self.clip(result.outcome.text.replacingOccurrences(of: "\n", with: " "), 600))
            }
            if !turn.note.isEmpty { lines.append("  Note: " + Self.clip(turn.note.replacingOccurrences(of: "\n", with: " "), 600)) }
        }
        return lines.joined(separator: "\n")
    }

    /// Forgets every effort change the results carry (part BA): the model refused one, so none is sent again.
    package mutating func clearEffort() {
        for turn in turns.indices {
            for result in turns[turn].results.indices { turns[turn].results[result].effort = nil }
        }
    }

    /// The last effort level in the oldest `count` turns, which a compaction must not lose: it goes to the first turn that stays.
    private mutating func carryEffort(from count: Int) {
        guard let level = turns.prefix(count).flatMap(\.results).compactMap(\.effort).last, turns.count > count,
              let index = turns[count...].firstIndex(where: { !$0.results.isEmpty }),
              turns[index].results.last?.effort == nil else { return }
        turns[index].results[turns[index].results.count - 1].effort = level
    }

    /// Replaces the oldest `count` turns, and the earlier summary and progress lines, with `summary`. The turns after them are kept as
    /// they are, so the messages after the compaction point are byte-identical to what they were.
    package mutating func compact(summary: String, oldest count: Int) {
        guard count > 0, count <= turns.count else { return }
        carryEffort(from: count)
        turns.removeFirst(count)
        progress.removeAll()
        self.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        compacted = true
    }

    /// The fallback when no summary could be written: the oldest `count` turns become the shortened lines of the progress note, and the
    /// list of parts is repeated as its last line.
    package mutating func foldToProgress(oldest count: Int, steps: String? = nil) {
        guard count > 0, count <= turns.count else { return }
        carryEffort(from: count)
        fold(oldest: count)
        if let steps { setStepsNote(steps) }
        compacted = true
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\u{2026} (cut)"
    }

    /// Turns the oldest `count` turns into lines of the progress note: what ran, and what the user said. A turn goes whole, with all of
    /// its results, so no call is left without its result.
    private mutating func fold(oldest count: Int) {
        for turn in turns.prefix(count) {
            var line = "- " + turn.calls.map(Self.describe).joined(separator: ", ")
            if turn.calls.isEmpty { line = "- (no actions)" }
            let failed = turn.results.filter { $0.outcome.isError }.count
            if failed > 0 { line += " (\(failed) failed)" }
            progress.append(line)
            let said = Self.spokenSentences(turn.note)
            if !said.isEmpty { progress.append("  The user said: " + said) }
            if let answer = turn.results.first(where: { Self.answerTools.contains($0.call.name) && !$0.outcome.isError }) {
                progress.append("  Answer: " + Self.clip(answer.outcome.text.replacingOccurrences(of: "\n", with: " "), 300))
            }
        }
        turns.removeFirst(count)
        // Lines of a very long request are themselves cut: the oldest go first.
        // Lines of what the user said are the last to go.
        while progress.count > 120, let index = progress.firstIndex(where: { !$0.hasPrefix("  The user said") }) { progress.remove(at: index) }
    }

    private mutating func setStepsNote(_ steps: String) {
        progress.removeAll { $0.hasPrefix("Steps now:") }
        progress.append("Steps now:\n" + steps)
    }

    /// The part of `spoken` (the note the loop wrote) that holds the user's words, without the surrounding instructions.
    private static func spokenSentences(_ spoken: String) -> String {
        guard let range = spoken.range(of: "The user said while you were working: ") else { return "" }
        let rest = spoken[range.upperBound...]
        for end in ["\nThese actions already ran", "\nContinue, change course"] {
            if let stop = rest.range(of: end) { return String(rest[..<stop.lowerBound]) }
        }
        return String(rest.prefix(while: { $0 != "\n" }))
    }

    private static func describe(_ call: DesktopToolCall) -> String {
        switch call.name {
        case "open_app": return "open_app " + (call.args["name"] as? String ?? "")
        case "open_url": return "open_url " + DesktopStepTitle.host(of: call.args["url"] as? String ?? "")
        case "key": return "key " + DesktopKeyList.combos(of: call).joined(separator: " ")
        case "system_key": return "system_key " + (call.args["name"] as? String ?? "") + (DesktopToolCall.int(call.args["count"]).map { " x\($0)" } ?? "")
        case "scroll": return "scroll " + (call.args["direction"] as? String ?? "")
        case "steps", "update_task", "done", "wait", "screenshot", "capture": return call.name
        default:
            if let id = call.elementID { return "\(call.name) [\(id)]" }
            return call.name
        }
    }
}
