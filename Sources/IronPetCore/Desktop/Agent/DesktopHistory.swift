import Foundation

/// The turns of one request, and the messages built from them. The loop adds a turn per model answer, and the history keeps every
/// request under a size. A long task would otherwise send every old tree and picture again on every turn.
///
/// A cut changes the start of the prompt, so the provider's prompt cache is written again from there. The history therefore waits
/// until it passes `trimAt`, then cuts far below it, and leaves the old turns alone until it passes `trimAt` again.
package struct DesktopHistory {
    /// Tokens are estimated from the UTF-8 bytes of the request text, plus a fixed amount for each picture.
    package static let bytesPerToken = 3.5
    package static let tokensPerPicture = 2_100
    /// The size that starts a cut.
    package static let trimAt = 40_000
    /// A cut goes on until the history is this small, so the next cut is several turns away.
    package static let trimTo = 25_000
    /// No request may be larger than this once the last step ran.
    package static let hardLimit = 60_000
    /// The newest turns that keep their screens and pictures.
    package static let freshTurns = 2
    /// A result text of an answer from the main agent or a reply that was waited for stays up to this long, as content.
    package static let answerLimit = 1_000
    /// Other result texts of an old turn stay up to this long.
    package static let resultLimit = 300
    /// Tools whose result text is a whole tree.
    static let treeTools: Set<String> = ["read_window", "list_windows", "menu_bar", "read_text"]
    static let answerTools: Set<String> = ["ask_main_agent", "wait_for_reply", "wait_for_change"]

    private struct Turn {
        var text: String
        var calls: [DesktopToolCall]
        var results: [DesktopMessage.Result]
        var tree: String?
        /// What the user said while the turn ran, and the model's own notes: they stay when the tree goes.
        var spoken: String
        var note: String
        var image: Data?
    }

    private var head: String
    private var firstScreen: String?
    private var progress: [String] = []
    private var turns: [Turn] = []
    /// A cut ran at least once.
    package private(set) var trimmed = false

    /// `head` is the date and the request. `screen` is the first tree.
    package init(head: String, screen: String) {
        self.head = head
        self.firstScreen = screen
    }

    package var turnCount: Int { turns.count }

    /// Adds the turn the model just took. `tree` is the screen after it. `spoken` is the sentences the user said, as the model reads
    /// them, and `note` is any line the loop adds. Both stay when the tree is cut. A turn with no calls has no results to carry.
    package mutating func add(text: String, calls: [DesktopToolCall], results: [DesktopMessage.Result], tree: String, spoken: String = "",
                              note: String = "", image: Data? = nil) {
        turns.append(Turn(text: text.isEmpty && calls.isEmpty ? "(no reply)" : text, calls: calls, results: results, tree: tree,
                          spoken: spoken, note: note, image: image))
    }

    /// The messages to send.
    package var messages: [DesktopMessage] {
        var first = head
        if !progress.isEmpty { first += "\n\nProgress so far (older steps, shortened):\n" + progress.joined(separator: "\n") }
        first += "\n\nScreen:\n" + (firstScreen ?? "(the first screen was dropped to save space)")
        var out: [DesktopMessage] = [.user(first)]
        for turn in turns {
            out.append(.assistant(text: turn.text, calls: turn.calls))
            let screen = (turn.tree ?? "(the screen of this turn was dropped to save space)") + turn.spoken + turn.note
            out.append(turn.results.isEmpty ? .user(screen) : .results(turn.results, screen: screen, image: turn.image))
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
        var pictures = 0
        for message in messages {
            switch message {
            case .user(let text): bytes += text.utf8.count
            case .assistant(let text, let calls):
                bytes += text.utf8.count
                for call in calls { bytes += call.name.utf8.count + call.id.utf8.count + ((try? JSONSerialization.data(withJSONObject: call.args).count) ?? 2) }
            case .results(let results, let screen, let image):
                bytes += screen.utf8.count
                for result in results {
                    bytes += result.outcome.text.utf8.count + result.call.id.utf8.count
                    if result.outcome.image != nil { pictures += 1 }
                }
                if image != nil { pictures += 1 }
            }
        }
        return Int((Double(bytes) / bytesPerToken).rounded(.up)) + pictures * tokensPerPicture
    }

    /// Cuts the history when a request would pass `trimAt`. `steps` is the list of parts, which the progress note repeats. Returns
    /// whether it cut.
    @discardableResult
    package mutating func trim(system: String, tools: [DesktopToolDef], steps: String? = nil) -> Bool {
        guard estimate(system: system, tools: tools) > Self.trimAt else { return false }
        trimmed = true
        dropOldScreens()
        // Still large: the oldest whole turns become lines of one note, down to what leaves room for several more turns.
        while estimate(system: system, tools: tools) > Self.trimTo, turns.count > Self.freshTurns { fold(oldest: 1) }
        if let steps { setStepsNote(steps) }
        if estimate(system: system, tools: tools) > Self.hardLimit { clipRemaining(system: system, tools: tools) }
        return true
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\u{2026} (cut)"
    }

    /// Drops the trees, pictures and long result texts of every turn but the newest `freshTurns`. Sentences the user said stay.
    private mutating func dropOldScreens() {
        firstScreen = nil
        for index in turns.indices.dropLast(Self.freshTurns) {
            turns[index].tree = nil
            turns[index].image = nil
            for r in turns[index].results.indices {
                var outcome = turns[index].results[r].outcome
                // A picture the model asked for is in the result, and it is dropped like the automatic one.
                outcome.image = nil
                let name = turns[index].results[r].call.name
                if Self.treeTools.contains(name), outcome.text.count > 80 {
                    outcome.text = "(the text of this result was dropped to save space)"
                } else {
                    outcome.text = Self.clip(outcome.text, Self.answerTools.contains(name) ? Self.answerLimit : Self.resultLimit)
                }
                turns[index].results[r].outcome = outcome
            }
        }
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
            let said = Self.spokenSentences(turn.spoken)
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

    /// Last resort: the screens and results that are left are cut shorter.
    private mutating func clipRemaining(system: String, tools: [DesktopToolDef]) {
        for index in turns.indices {
            if let tree = turns[index].tree { turns[index].tree = Self.clip(tree, 6_000) }
            for r in turns[index].results.indices {
                turns[index].results[r].outcome.text = Self.clip(turns[index].results[r].outcome.text, 300)
            }
        }
        if let first = firstScreen { firstScreen = Self.clip(first, 3_000) }
        while estimate(system: system, tools: tools) > Self.hardLimit, turns.count > Self.freshTurns { fold(oldest: 1) }
        // Pictures last, since the model asked for them. The newest turn keeps its own.
        if estimate(system: system, tools: tools) > Self.hardLimit {
            for index in turns.indices.dropLast() { turns[index].image = nil }
        }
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
        case "steps", "done", "wait", "screenshot", "capture": return call.name
        default:
            if let id = call.elementID { return "\(call.name) [\(id)]" }
            return call.name
        }
    }
}
