import Foundation

/// The daily job that learns writing rules per app or website. Each run goes through its steps in order: the rules learned from the
/// user's edits to reply drafts (`learnFromEdits`), then the rules observed in sent messages (`learnFromSent`). Edits go first, so a
/// rule both steps find is marked as learned from edits. A step reads what it needs from `Context` and writes only through
/// `WritingStyleStore`, so the user's added, edited, switched-off and deleted rules are kept as they are. Nothing here reads a message that `ReplyVoice.isAllowed`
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
    /// A scope needs at least this many edited drafts since its last edit-learning answer before the job asks about it.
    package static let minEditsPerScope = 3
    /// Most edited drafts per scope that go to the agent, newest first. Older ones give context for the rules learned before.
    package static let maxEditsPerScope = 20
    /// How many edited drafts the job reads from capture.
    package static let editLimit = 500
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
        /// Scopes whose rules learned from edits the agent answered for, in the order they were asked.
        package var editScopes: [WritingRuleScope] = []
    }

    /// Whether a run is due: never ran, or the last run is at least `interval` old.
    package static func isDue(lastRun: Date?, now: Date = Date(), runsJobs: Bool = true) -> Bool {
        guard runsJobs else { return false }
        guard let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= interval
    }

    /// Runs every step, then records the run for `isDue`, also when a step learned nothing. Each step keeps its own cursor per scope, so
    /// a scope a step skipped or could not answer is asked again on a later run.
    @discardableResult
    package static func run(_ context: Context) async -> Report {
        var report = Report()
        report.editScopes = await learnFromEdits(context)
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

    // MARK: Draft edits

    /// The allowed edited drafts of one scope, newest first.
    package struct ScopeEdits: Equatable, Sendable {
        package var scope: WritingRuleScope
        /// The app's name for an app scope, for display.
        package var name: String?
        package var edits: [ReplyDraftEdit]
    }

    /// The edited drafts the job asks about, by scope: only scopes with at least `minEditsPerScope` allowed edits sent after the scope's
    /// cursor (or with no cursor), at most `maxEditsPerScope` edits each, newest first. Never-answered scopes come first, then the
    /// longest unanswered.
    package static func editGroups(_ edits: [ReplyDraftEdit], cursors: [WritingRuleScope: Date], privacy: CapturePrivacy,
                                   now: Date = Date()) -> [ScopeEdits] {
        var all: [WritingRuleScope: [ReplyDraftEdit]] = [:]
        for edit in edits.sorted(by: { $0.at > $1.at }) where ReplyVoice.isAllowed(edit.asSent, privacy: privacy, now: now) {
            all[edit.scope, default: []].append(edit)
        }
        let due = all.filter { scope, edits in
            edits.filter { edit in cursors[scope].map { edit.at > $0 } ?? true }.count >= minEditsPerScope
        }
        return due.sorted { a, b in
            let left = cursors[a.key] ?? .distantPast, right = cursors[b.key] ?? .distantPast
            return (left, a.key.description) < (right, b.key.description)
        }.map { scope, edits in
            ScopeEdits(scope: scope, name: scope.isApp ? edits.first?.app.name : nil, edits: Array(edits.prefix(maxEditsPerScope)))
        }
    }

    /// For each scope with enough new edited drafts, at most `maxScopesPerRun`, asks the agent for the rules the user's changes show and
    /// replaces that scope's rules learned from edits with the answer. A failed or empty answer leaves the scope's rules and its cursor
    /// alone, so the next run asks again. Returns the scopes that got an answer.
    package static func learnFromEdits(_ context: Context) async -> [WritingRuleScope] {
        let groups = editGroups(context.capture.replyDraftEdits(limit: editLimit), cursors: context.rules.editCursors(),
                                privacy: context.privacy, now: context.now)
        var answered: [WritingRuleScope] = []
        for group in groups.prefix(maxScopesPerRun) {
            let prompt = editsPrompt(group, rules: context.rules.rules(), deleted: context.rules.tombstones())
            guard case .success(let answer) = await context.runner(prompt) else { continue }
            let texts = rules(from: answer)
            guard !texts.isEmpty else { continue }
            guard (try? context.rules.replaceLearned(texts, scope: group.scope, scopeName: group.name, source: .edits, now: context.now)) != nil
            else { continue }
            try? context.rules.setEditCursor(group.scope, context.now)
            answered.append(group.scope)
        }
        return answered
    }

    /// What the job asks the agent about the drafts the user changed in one scope. The agent has no tools. As in `sentPrompt`, the
    /// rules this run keeps and the deleted ones are listed so the agent does not repeat them. The scope's current rules learned from
    /// edits are listed apart, because the answer replaces them, and so are its unedited, enabled observed rules, which an answer that
    /// repeats them turns into rules learned from edits (`WritingStyleStore.replaceLearned`).
    package static func editsPrompt(_ group: ScopeEdits, rules: [WritingRule], deleted: [WritingRuleTombstone]) -> String {
        let learned = { (rule: WritingRule) in
            rule.scope == group.scope && (rule.source == .edits || rule.source == .sent) && rule.enabled && !rule.edited
        }
        let current = rules.filter(learned).map(\.text)
        let kept = rules.filter { ($0.scope == group.scope || $0.scope == .all) && !learned($0) }.map(\.text)
        let removed = deleted.filter { $0.scope == group.scope }.map(\.text)
        func quoted(_ text: String) -> String { String(text.prefix(ReplyVoice.maxExampleCharacters)).replacingOccurrences(of: "\n", with: "\n  ") }
        let pairs = group.edits.map { "<draft>\n\(quoted($0.draft))\n</draft>\n<sent>\n\(quoted($0.sent))\n</sent>" }.joined(separator: "\n\n")
        return """
            An assistant wrote the drafts below for one person \(place(group.scope, name: group.name)). Each <draft> is what the assistant \
            wrote, and the <sent> after it is what the person changed it to and sent. Write the rules the assistant must follow so the \
            person no longer needs to make these changes: greeting, length, tone, emoji, punctuation, sign-off, language, phrases. Only \
            rules that several changes show. Do not use tools.
            Answer with at most \(maxRulesPerScope) rules, one per line, each one short sentence such as "No greeting" or "Shorter, one or \
            two sentences". Nothing else: no heading, no numbering, no explanation.
            Describe the style only. Do not quote names, numbers or private details.
            Do not repeat or reword a rule from <kept_rules> or <deleted_rules>. The user keeps the first and removed the second.
            <current_rules> are what was learned before. Repeat those that the changes still show, word for word, and leave out the rest.

            <kept_rules>
            \(list(kept))
            </kept_rules>

            <deleted_rules>
            \(list(removed))
            </deleted_rules>

            <current_rules>
            \(list(current))
            </current_rules>

            <changes>
            \(pairs)
            </changes>
            """
    }

    private static func place(_ scope: WritingRuleScope, name: String?) -> String {
        switch scope {
        case .website(let host): return "on the website \(host)"
        case .app(let id): return "in the app \(name.map { "\($0) (\(id))" } ?? id)"
        case .all: return "in all apps"
        }
    }

    private static func list(_ items: [String]) -> String {
        items.isEmpty ? "(none)" : items.map { "- " + $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n")
    }

    // MARK: Sent messages prompt, and the answer

    /// What the job asks the agent for one scope. The agent has no tools. The prompt lists the rules this run keeps (added, edited,
    /// switched off or learned from edits, and the all-apps rules) and the deleted ones, and says not to repeat either. The scope's
    /// current observed rules are listed apart: the answer replaces them, so the agent repeats the ones that still hold.
    package static func sentPrompt(_ group: ScopeMessages, rules: [WritingRule], deleted: [WritingRuleTombstone]) -> String {
        let location = place(group.scope, name: group.name)
        let replaceable = { (rule: WritingRule) in rule.scope == group.scope && rule.source == .sent && rule.enabled && !rule.edited }
        let observed = rules.filter(replaceable).map(\.text)
        let kept = rules.filter { ($0.scope == group.scope || $0.scope == .all) && !replaceable($0) }.map(\.text)
        let removed = deleted.filter { $0.scope == group.scope }.map(\.text)
        let messages = group.messages.map { "- " + String($0.prefix(ReplyVoice.maxExampleCharacters)).replacingOccurrences(of: "\n", with: "\n  ") }
            .joined(separator: "\n")
        return """
            Below are messages one person sent \(location). Write the rules someone else must follow to write a message there that sounds \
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
