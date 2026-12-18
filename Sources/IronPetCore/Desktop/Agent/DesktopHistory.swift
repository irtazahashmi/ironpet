import Foundation


/// The turns of one request, as text, and the messages built from them. The history only grows: a turn is added at the end and
/// nothing earlier changes, so each request starts with the bytes of the one before it and the provider reads that part from its
/// prompt cache. The screen is not here; it goes to the provider with each request and is never kept.
///
/// The one exception is a request that passes `hardLimit`: the oldest turns fold once into a progress note, and the cache is
/// written again from there. Part T of the plan replaces this cut with one compaction.
package struct DesktopHistory {
    /// Tokens are estimated from the UTF-8 bytes of the request text.
    package static let bytesPerToken = 3.5
    /// No request may be larger than this. Text only, a request of 120 steps stays near 50,000 tokens.
    package static let hardLimit = 100_000
    /// The newest turns the cut keeps.
    package static let freshTurns = 6
    /// A result text of an answer from the main agent or a reply that was waited for stays up to this long, as content.
    package static let answerLimit = 1_000
    static let answerTools: Set<String> = ["ask_main_agent", "wait_for_reply", "wait_for_change"]

    private struct Turn {
        var text: String
        var calls: [DesktopToolCall]
        var results: [DesktopMessage.Result]
        /// What the user said while the turn ran, and the loop's own notes.
        var note: String
    }

    private var head: String
    private var progress: [String] = []
    private var turns: [Turn] = []
    /// A cut ran at least once.
    package private(set) var trimmed = false

    /// `head` is the date and the request.
    package init(head: String) {
        self.head = head
    }

    package var turnCount: Int { turns.count }

    /// Adds the turn the model just took. `note` is what the loop writes after the results: the sentences the user said and any
    /// reminder. A turn with no calls has no results to carry.
    package mutating func add(text: String, calls: [DesktopToolCall], results: [DesktopMessage.Result], note: String = "") {
        turns.append(Turn(text: text.isEmpty && calls.isEmpty ? "(no reply)" : text, calls: calls, results: results, note: note))
    }

    /// The messages to send.
    package var messages: [DesktopMessage] {
        var first = head
        if !progress.isEmpty { first += "\n\nProgress so far (older steps, shortened):\n" + progress.joined(separator: "\n") }
        var out: [DesktopMessage] = [.user(first)]
        for turn in turns {
            out.append(.assistant(text: turn.text, calls: turn.calls))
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
            case .assistant(let text, let calls):
                bytes += text.utf8.count
                for call in calls { bytes += call.name.utf8.count + call.id.utf8.count + ((try? JSONSerialization.data(withJSONObject: call.args).count) ?? 2) }
            case .results(let results, let note):
                bytes += note.utf8.count
                for result in results { bytes += result.outcome.text.utf8.count + result.call.id.utf8.count }
            }
        }
        return Int((Double(bytes) / bytesPerToken).rounded(.up))
    }

    /// Folds the oldest turns into the progress note when a request would pass `hardLimit`, and keeps the newest `freshTurns`. It
    /// changes the start of the prompt once, and the cache is written again from there. `steps` is the list of parts, which the note
    /// repeats. Returns whether it cut.
    @discardableResult
    package mutating func trim(system: String, tools: [DesktopToolDef], steps: String? = nil) -> Bool {
        guard estimate(system: system, tools: tools) > Self.hardLimit else { return false }
        trimmed = true
        while estimate(system: system, tools: tools) > Self.hardLimit * 3 / 5, turns.count > Self.freshTurns { fold(oldest: 1) }
        if let steps { setStepsNote(steps) }
        return true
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
        case "key": return "key " + (call.args["combo"] as? String ?? "")
        case "system_key": return "system_key " + (call.args["name"] as? String ?? "") + (DesktopToolCall.int(call.args["count"]).map { " x\($0)" } ?? "")
        case "scroll": return "scroll " + (call.args["direction"] as? String ?? "")
        case "steps", "update_task", "done", "wait", "screenshot", "capture": return call.name
        default:
            if let id = call.elementID { return "\(call.name) [\(id)]" }
            return call.name
        }
    }
}
