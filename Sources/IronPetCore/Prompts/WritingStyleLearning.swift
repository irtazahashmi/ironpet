import Foundation

/// The daily job that learns writing rules per app or website. Each run goes through its steps in order: today the rules observed in
/// sent messages (`learnFromSent`). A step reads what it needs from `Context` and writes only through `WritingStyleStore`, so the
/// user's added, edited, switched-off and deleted rules are kept as they are. Nothing here reads a message that `ReplyVoice.isAllowed`
/// refuses.
package enum WritingStyleLearning {
    /// A scope needs at least this many allowed sent messages before the job asks about it.
    package static let minMessagesPerScope = 5
    /// Most messages per scope that go to the agent, newest first.
    package static let maxMessagesPerScope = 40
    /// Most scopes asked about in one run, those with the most messages first, so one run costs a bounded number of agent turns.
    package static let maxScopesPerRun = 10
    /// Most rules one answer adds to a scope.
    package static let maxRulesPerScope = 8
    /// A learned rule is one short sentence; a longer line in the answer is cut.
    package static let maxLearnedRuleCharacters = 200
    /// How many sent messages the job reads from capture.
    package static let sentMessageLimit = 1_000
    package static let interval: TimeInterval = 24 * 3600
    /// The agent's answer must come back in this time, so a slow agent does not hold the next run.
    package static let timeout: TimeInterval = 90

    package typealias Runner = @Sendable (String) async -> Result<String, ReflectionError>

    /// What every step of a run gets.
    package struct Context {
        package init(capture: CaptureStore, rules: WritingStyleStore, privacy: CapturePrivacy, runner: @escaping Runner, now: Date = Date()) {
            self.capture = capture
            self.rules = rules
            self.privacy = privacy
            self.runner = runner
            self.now = now
        }

        package var capture: CaptureStore
        package var rules: WritingStyleStore
        package var privacy: CapturePrivacy
        package var runner: Runner
        package var now: Date
    }

    /// What a run changed, per step.
    package struct Report: Equatable, Sendable {
        /// Scopes whose observed rules the agent answered for, in the order they were asked.
        package var sentScopes: [WritingRuleScope] = []
    }

    /// Whether a run is due: never ran, or the last run is at least `interval` old.
    package static func isDue(lastRun: Date?, now: Date = Date()) -> Bool {
        guard let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= interval
    }

    /// Runs every step, then records the run for `isDue`, also when a step learned nothing. Each step keeps its own cursor per scope, so
    /// a scope a step skipped or could not answer is asked again on a later run.
    @discardableResult
    package static func run(_ context: Context) async -> Report {
        var report = Report()
        report.sentScopes = await learnFromSent(context)
        try? context.rules.setLastLearningRun(context.now)
        return report
    }

    // MARK: Sent messages

    /// Allowed sent messages of one scope, newest first.
    package struct ScopeMessages: Equatable, Sendable {
        package var scope: WritingRuleScope
        /// The app's name for an app scope, for display.
        package var name: String?
        package var messages: [String]
        /// When the newest message was sent.
        package var newest: Date
    }

    /// Allowed, non-empty sent messages grouped by scope (the page's host in a browser, else the app), newest first and at most
    /// `maxMessagesPerScope` each. Scopes with fewer than `minMessagesPerScope` messages are left out. Ordered by message count, most
    /// first, then by scope.
    package static func groups(_ sent: [SentMessage], privacy: CapturePrivacy, now: Date = Date()) -> [ScopeMessages] {
        var out: [WritingRuleScope: ScopeMessages] = [:]
        for message in sent.sorted(by: { $0.at > $1.at }) where !message.text.isEmpty && ReplyVoice.isAllowed(message, privacy: privacy, now: now) {
            let scope = WritingRuleScope.resolve(bundleId: message.app.bundleId, url: message.url)
            var group = out[scope] ?? ScopeMessages(scope: scope, name: scope.isApp ? message.app.name : nil, messages: [], newest: message.at)
            guard group.messages.count < maxMessagesPerScope else { continue }
            group.messages.append(message.text)
            out[scope] = group
        }
        return out.values.filter { $0.messages.count >= minMessagesPerScope }
            .sorted { ($1.messages.count, $0.scope.description) < ($0.messages.count, $1.scope.description) }
    }

    /// The scopes to ask, in order: only those with a message sent after the scope's cursor (or with no cursor), never-answered scopes
    /// first, then the longest unanswered, then the most messages. A scope the cap leaves out this run is near the front next run.
    package static func order(_ groups: [ScopeMessages], cursors: [WritingRuleScope: Date]) -> [ScopeMessages] {
        let due = groups.filter { group in cursors[group.scope].map { group.newest > $0 } ?? true }
        return due.enumerated().sorted { a, b in
            let left = cursors[a.element.scope] ?? .distantPast, right = cursors[b.element.scope] ?? .distantPast
            return (left, a.offset) < (right, b.offset)
        }.map(\.element)
    }

    /// For each scope with enough messages and a message sent since its last answer, at most `maxScopesPerRun`, asks the agent for rules and replaces that scope's
    /// observed rules with the answer. A failed or empty answer leaves the scope's rules and its cursor alone, so the next run asks again. Returns the scopes that got an
    /// answer.
    package static func learnFromSent(_ context: Context) async -> [WritingRuleScope] {
        let cursors = context.rules.sentCursors()
        let sent = context.capture.sentMessages(app: nil, limit: sentMessageLimit)
        let due = order(groups(sent, privacy: context.privacy, now: context.now), cursors: cursors)
        var answered: [WritingRuleScope] = []
        for group in due.prefix(maxScopesPerRun) {
            let existing = context.rules.rules()
            let prompt = sentPrompt(group, rules: existing, deleted: context.rules.tombstones())
            guard case .success(let answer) = await context.runner(prompt) else { continue }
            let texts = rules(from: answer)
            guard !texts.isEmpty else { continue }
            guard (try? context.rules.replaceLearned(texts, scope: group.scope, scopeName: group.name, source: .sent, now: context.now)) != nil
            else { continue }
            try? context.rules.setSentCursor(group.scope, context.now)
            answered.append(group.scope)
        }
        return answered
    }

    /// What the job asks the agent for one scope. The agent has no tools. The prompt lists the rules this run keeps (added, edited,
    /// switched off or learned from edits, and the all-apps rules) and the deleted ones, and says not to repeat either. The scope's
    /// current observed rules are listed apart: the answer replaces them, so the agent repeats the ones that still hold.
    package static func sentPrompt(_ group: ScopeMessages, rules: [WritingRule], deleted: [WritingRuleTombstone]) -> String {
        let place: String
        switch group.scope {
        case .website(let host): place = "on the website \(host)"
        case .app(let id): place = "in the app \(group.name.map { "\($0) (\(id))" } ?? id)"
        case .all: place = "in all apps"
        }
        let replaceable = { (rule: WritingRule) in rule.scope == group.scope && rule.source == .sent && rule.enabled && !rule.edited }
        let observed = rules.filter(replaceable).map(\.text)
        let kept = rules.filter { ($0.scope == group.scope || $0.scope == .all) && !replaceable($0) }.map(\.text)
        let removed = deleted.filter { $0.scope == group.scope }.map(\.text)
        func list(_ items: [String]) -> String { items.isEmpty ? "(none)" : items.map { "- " + $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n") }
        let messages = group.messages.map { "- " + String($0.prefix(ReplyVoice.maxExampleCharacters)).replacingOccurrences(of: "\n", with: "\n  ") }
            .joined(separator: "\n")
        return """
            Below are messages one person sent \(place). Write the rules someone else must follow to write a message there that sounds \
            like them: greeting, length, tone, emoji, punctuation, sign-off, language, phrases they use. Do not use tools.
            Answer with at most \(maxRulesPerScope) rules, one per line, each one short sentence such as "No greeting" or "Lowercase, \
            no full stop at the end". Nothing else: no heading, no numbering, no explanation.
            Describe the style only. Do not quote names, numbers or private details.
            Do not repeat or reword a rule from <kept_rules> or <deleted_rules>. The user keeps the first and removed the second.
            <current_rules> are what you said last time. Repeat those that still hold, word for word, and leave out the rest.

            <kept_rules>
            \(list(kept))
            </kept_rules>

            <deleted_rules>
            \(list(removed))
            </deleted_rules>

            <current_rules>
            \(list(observed))
            </current_rules>

            <messages>
            \(messages)
            </messages>
            """
    }

    /// The rules in the agent's answer: one per non-empty line, without list markers or numbering, each cut to
    /// `maxLearnedRuleCharacters`, at most `maxRulesPerScope`. Nothing when the answer is empty.
    package static func rules(from answer: String) -> [String] {
        var out: [String] = []
        for raw in ReplyDraft.cleaned(answer).split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let range = line.range(of: #"^(?:[-*•]|\d+[.)])\s*"#, options: .regularExpression) { line.removeSubrange(range) }
            line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”").union(.whitespaces))
            guard !line.isEmpty, !line.hasPrefix("<"), !line.hasSuffix(":") else { continue }
            out.append(String(line.prefix(maxLearnedRuleCharacters)))
            if out.count == maxRulesPerScope { break }
        }
        return out
    }
}
