import Foundation

/// What a heard sentence does to the running task: it adds to it, or it replaces it. A stop or wait word never reaches the decider.
package enum DesktopRedirectRoute {
    package enum Decision: Equatable {
        case add
        /// The new task, in the user's words.
        case replace(task: String)
    }

    package enum Action: Equatable {
        /// Nothing runs: a new request.
        case newRequest(String)
        /// A stop word at once, with no model call. A non-empty `rest` is the new task, which replaces the old one.
        case stopNow(rest: String)
        case pause
        /// Real words that need the decider's answer first.
        case askDecider
        /// Joins the queue for the next step boundary.
        case add
        /// The running `wait` wakes at once, and the words are delivered with the wake.
        case wakeWait
        /// The words run as the next command when the single command ends.
        case queueNext
        /// Cancels the running task and starts this one.
        case replace(String)
        case answer(Bool)
        case notSent(String)
        case drop
        /// A lone hold-on word with nothing running: nothing starts.
        case nothingToWaitFor
    }

    /// The action for a sentence. `decision` is nil until the decider has answered: a state that needs it gives `askDecider` first.
    package static func action(state: DesktopHeardState, transcript: String, verdict: VoiceGateVerdict, decision: Decision?, taskRunning: Bool = true) -> Action {
        switch DesktopHeardRoute.outcome(transcript: transcript, verdict: verdict, state: state, taskRunning: taskRunning) {
        case .stop(let rest): return .stopNow(rest: rest)
        case .pause: return .pause
        case .drop: return .drop
        case .ignoredIdle: return .nothingToWaitFor
        case .start: return .newRequest(DesktopInterrupt.isInterruptWord(transcript) ? transcript : text(of: transcript))
        case .answer(let yes): return .answer(yes)
        case .queueNext: return .queueNext
        case .notSent(let reason):
            // An approval waits: other real words may still redirect the task, which declines the approval.
            guard let decision else { return .askDecider }
            if case .replace(let task) = decision { return .replace(task) }
            return .notSent(reason)
        case .wakeWait, .queue:
            guard let decision else { return .askDecider }
            if case .replace(let task) = decision { return .replace(task) }
            return state == .waiting ? .wakeWait : .add
        }
    }

    /// True when real words from the user cut the helper's own voice short before anything else happens (part AI).
    package static func stopsSpeech(state: DesktopHeardState) -> Bool { state == .speaking }

    /// The words after a leading wait word ("wait, open Calendar" is "open Calendar").
    private static func text(of transcript: String) -> String {
        switch DesktopInterrupt.classify(transcript) {
        case .stop(let rest), .wait(let rest): return rest.isEmpty ? transcript : rest
        case .none, .retry: return transcript
        }
    }
}

/// One text-only call to the provider's cheap model that decides whether new words add to the running task or replace it. It runs in
/// parallel with the request in flight, answers in strict JSON and gives up after 3 s, when the words are added.
package struct DesktopRedirectDecider: Sendable {
    package static let cap: TimeInterval = 3
    package static let maxTokens = 80
    package static let system = "You decide whether the user's new words add to the running desktop task or replace it. Answer with JSON only: {\"decision\": \"add\" or \"replace\", \"task\": the new task in the user's words when it is replace}. Replace only when the words change the goal."

    package struct Result: Equatable {
        package var decision: DesktopRedirectRoute.Decision
        package var ms: Int
        package var usage: DesktopUsage?
        package var cost: Double?
        /// The Helper log line: "Decided: replace (0.6 s, 412 input tokens)" or why it fell back to add.
        package var line: String
    }

    private let writer: DesktopSummaryWriter

    package init(writer: DesktopSummaryWriter) { self.writer = writer }

    /// The text the model sees: the task, the last five step lines and the new words.
    package static func input(task: String, steps: [String], words: String) -> String {
        var text = "Task: \(task)\n"
        let recent = steps.suffix(5)
        if !recent.isEmpty { text += "Last steps:\n" + recent.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        text += "New words: \(words)"
        return text
    }

    /// The decision in the model's answer, or nil when it is not the JSON asked for. A replace with no task is not a decision.
    package static func parse(_ answer: String) -> DesktopRedirectRoute.Decision? {
        var text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close { text = String(text[open...close]) }
        guard let data = text.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decision = json["decision"] as? String else { return nil }
        switch decision.lowercased() {
        case "add": return .add
        case "replace":
            guard let task = (json["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty else { return nil }
            return .replace(task: task)
        default: return nil
        }
    }

    /// Decides at once. Never throws: a timeout, an error or an unparsable answer is an add, and the line says so.
    package func decide(task: String, steps: [String], words: String, timeout: TimeInterval = DesktopRedirectDecider.cap) async -> Result {
        let started = Date()
        let prompt = Self.input(task: task, steps: steps, words: words)
        func elapsed() -> Int { Int((Date().timeIntervalSince(started) * 1000).rounded()) }
        do {
            let summary = try await withThrowingTaskGroup(of: DesktopSummary.self) { group in
                group.addTask { try await writer.complete(system: Self.system, text: prompt, maxTokens: Self.maxTokens) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                    throw DesktopProviderError("The redirect decision took more than \(Int(timeout)) s.")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw DesktopProviderError("No decision.") }
                return first
            }
            guard let decision = Self.parse(summary.text) else {
                return Result(decision: .add, ms: elapsed(), usage: summary.usage, cost: summary.cost,
                              line: "Redirect decision was not understood, treated as add")
            }
            let name: String
            switch decision {
            case .add: name = "add"
            case .replace: name = "replace"
            }
            let seconds = String(format: "%.1f", Double(elapsed()) / 1000)
            let tokens = summary.usage?.input.map { ", \($0) input tokens" } ?? ""
            return Result(decision: decision, ms: elapsed(), usage: summary.usage, cost: summary.cost, line: "Decided: \(name) (\(seconds) s\(tokens))")
        } catch {
            let timedOut = (error as? DesktopProviderError)?.message.contains("took more than") == true
            return Result(decision: .add, ms: elapsed(), usage: nil, cost: nil,
                          line: timedOut ? "Redirect decision timed out, treated as add" : "Redirect decision failed, treated as add")
        }
    }
}
