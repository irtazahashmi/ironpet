import Foundation

/// Rules the user makes by voice ("from now on, when I say ship it, press Send") and the deterministic run of one. A rule's phrase
/// starts it before any model call. The checks that keep it safe are in `DesktopTriggerSafety`, and the timing and spacing in
/// `DesktopTriggerGate`.
extension DesktopAgent {
    private static let triggerPath = "trigger, no model call"

    // MARK: Events

    /// The event this request is: a sound `startTrigger` queued, or the whole utterance of a request the user spoke while desktop mode
    /// is on, when a rule has that phrase. `forced` is true for the sound, which is never a request to the model.
    func triggerEvent(for transcript: String) -> (DesktopTriggerEvent, forced: Bool)? {
        if let event = pendingEvent {
            pendingEvent = nil
            return (event, true)
        }
        guard requestFromUser, !startedByChat, modeOn(), let store = triggers else { return nil }
        let phrase = DesktopFastPath.normalize(transcript)
        guard !phrase.isEmpty, store.hasEnabledRule(for: .phrase(phrase)) else { return nil }
        return (DesktopTriggerEvent(.phrase(phrase), at: now()), false)
    }

    /// Starts the rule an event names, or nil when nothing starts. An event while a request runs, a question waits or the last rule
    /// fired less than a second ago does nothing, and one during a sending rule's wait cancels it. Sound events come in here.
    @discardableResult
    package func startTrigger(_ event: DesktopTriggerEvent) -> Task<DesktopAgentResult, Never>? {
        guard triggers?.hasEnabledRule(for: event.trigger) == true else { return nil }
        switch triggerGate.admit(at: event.at, modeOn: modeOn(), busy: state != .idle, counting: countingDown) {
        case .cancelCountdown: stop(reason: "a trigger arrived"); return nil
        case .ignore: return nil
        case .fire: break
        }
        pendingEvent = event
        let task = start(transcript: event.trigger.soundName ?? "trigger")
        if task == nil { pendingEvent = nil }
        return task
    }

    /// Runs the rule for `event` in the app in front, or returns nil when no rule applies there.
    func runTriggerEvent(_ event: DesktopTriggerEvent, forced: Bool) async -> DesktopAgentResult? {
        guard let store = triggers, store.hasEnabledRule(for: event.trigger) else { return nil }
        let probe = await screen.frontWindowProbe()
        guard let rule = store.match(event, app: probe?.app) else { return nil }
        // A forced event passed the gate in `startTrigger`.
        if !forced, triggerGate.admit(at: now(), modeOn: true, busy: false, counting: false) != .fire {
            return DesktopAgentResult(kind: .ignored, path: Self.triggerPath, summary: "That came too soon after the last rule.")
        }
        return await runTrigger(rule)
    }

    /// "No" or the words of any rule cancel a sending rule's wait. "stop" and "cancel" are stops already.
    func cancelsCountdown(_ text: String) -> Bool {
        if DesktopAnswer.verdict(text) == .no { return true }
        return triggers?.hasEnabledRule(for: .phrase(DesktopFastPath.normalize(text))) == true
    }

    // MARK: Running a rule

    private enum Found {
        case ready(DesktopToolCall)
        case stop(DesktopAgentResult)
    }

    private func triggerResult(_ kind: DesktopAgentResult.Kind, _ text: String) -> DesktopAgentResult {
        DesktopAgentResult(kind: kind, path: Self.triggerPath, summary: text)
    }

    /// Reads the front window and finds what the rule presses, or says why it cannot.
    private func locate(_ rule: DesktopTriggerRule) async -> Found {
        switch rule.action {
        case .key:
            if let why = DesktopTriggerSafety.refusal(for: rule.action, label: "", secure: false) { return .stop(triggerResult(.failed, why)) }
            return .ready(rule.action.call(id: nil))
        case .press(let label):
            let tree = await screen.readTree()
            if let failure = tree.failure, !tree.noApp { return .stop(triggerResult(.failed, failure)) }
            let place = rule.app == nil ? "the front window" : rule.appName
            switch await screen.findControl(named: label) {
            case .none:
                return .stop(triggerResult(.failed, "Found no \(label) button in \(place)."))
            case .several(let count):
                return .stop(triggerResult(.failed, "Found \(count) \(label) buttons, so I did nothing."))
            case .one(let id, let found, _, let secure):
                if let why = DesktopTriggerSafety.refusal(for: rule.action, label: found, secure: secure) {
                    return .stop(triggerResult(.failed, "Nothing was pressed. " + why))
                }
                if !rule.sends, DesktopTriggerSafety.sends(rule.action, label: found) {
                    return .stop(triggerResult(.failed, "Nothing was pressed. \"\(found)\" now sends a message, and this rule was not made to send."))
                }
                return .ready(rule.action.call(id: id))
            }
        }
    }

    func runTrigger(_ rule: DesktopTriggerRule) async -> DesktopAgentResult {
        setRunning(.acting)
        onStatus("Running")
        var call: DesktopToolCall
        switch await locate(rule) {
        case .stop(let result): return result
        case .ready(let found): call = found
        }
        if rule.sends {
            // Two seconds with a Cancel. A stop, Esc, "no", another trigger or a click on Cancel ends it, and nothing is sent.
            onStatus("Sending\u{2026}")
            countingDown = true
            waiting = true
            defer { countingDown = false; waiting = false; onCountdown(nil) }
            let step = 0.1
            var elapsed = 0.0
            while elapsed < DesktopTriggerText.countdown, !stopped {
                onCountdown(elapsed / DesktopTriggerText.countdown)
                await sleeper(step)
                elapsed += step
            }
            if stopped { return triggerResult(.stopped, "Cancelled, nothing was sent.") }
            onCountdown(1)
            // The window may have changed while it waited, so it is read again before anything is pressed.
            if let app = rule.app, await screen.frontWindowProbe()?.app != app { return triggerResult(.stopped, "The front app changed, so nothing was sent.") }
            switch await locate(rule) {
            case .stop(let result): return result
            case .ready(let found): call = found
            }
            if stopped { return triggerResult(.stopped, "Cancelled, nothing was sent.") }
        }
        let allowsSend = rule.sends
        let result = await screen.performForRule(call) { approval in approval.sendsMessage && !approval.paysMoney && allowsSend }
        if result.isError {
            if result.declined { return triggerResult(.failed, "I did nothing: the app asked a question that this rule may not answer.") }
            return triggerResult(.failed, DesktopAgent.reason(of: result))
        }
        actionLog.append(call.name)
        switch rule.action {
        case .press(let label): return triggerResult(.done, "Pressed \(label).")
        case .key(let combo): return triggerResult(.done, "Pressed \(combo).")
        }
    }

    // MARK: The tool

    /// `trigger_rule`. A rule is made or removed only from the user's own spoken words: a request the chat started, or one nobody said,
    /// is refused, and so is one whose words do not hold the phrase and the control the model named. The result is the sentence for the user.
    func triggerRule(_ call: DesktopToolCall) async -> DesktopToolResult {
        func reply(_ text: String, error: Bool = false) -> DesktopToolResult {
            triggerSentence = text
            return DesktopToolResult(text: text, isError: error, how: "trigger_rule")
        }
        let args = call.args
        guard let store = triggers else { return reply("Rules are not available right now.", error: true) }
        let op = (args["op"] as? String)?.lowercased() ?? ""
        if op == "list" { return reply(store.summary()) }
        guard requestFromUser, !startedByChat else { return reply(DesktopTriggerText.refusedWords, error: true) }
        guard modeOn() else { return reply("Rules work only in desktop mode. Turn it on with the shortcut first.", error: true) }
        let trigger = args["trigger"] as? [String: Any] ?? [:]
        var words = (trigger["phrase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let sound = Self.soundTrigger(trigger["kind"] as? String), let name = sound.soundName { words = name }
        switch op {
        case "forget":
            guard DesktopTriggerSafety.said(words, transcript: userTranscript, spoken: heardWords) else { return reply(DesktopTriggerText.refusedWords, error: true) }
            return reply(DesktopTriggerText.forgot(store.forget(matching: words)))
        case "save":
            return await saveRule(args, trigger: trigger, words: words, store: store, reply: reply)
        default:
            return reply("op is save, forget or list.", error: true)
        }
    }

    /// The sound a trigger kind of the tool names, or nil for a phrase or a kind that is not known.
    private static func soundTrigger(_ kind: String?) -> DesktopTrigger? {
        switch kind {
        case "snap": return .snap
        case "double_snap": return .doubleSnap
        case "clap": return .clap
        default: return nil
        }
    }

    private func saveRule(_ args: [String: Any], trigger: [String: Any], words: String, store: DesktopTriggerRules,
                          reply: (String, Bool) -> DesktopToolResult) async -> DesktopToolResult {
        func fail(_ text: String) -> DesktopToolResult { reply(text, true) }
        let kind = trigger["kind"] as? String
        let sound = Self.soundTrigger(kind)
        if let kind, kind != "phrase", sound == nil { return fail("A rule starts with a phrase, a snap, a double snap or a clap.") }
        let action = args["action"] as? [String: Any] ?? [:]
        if action["type"] != nil || action["text"] != nil { return fail(DesktopTriggerText.refusedAction) }
        let press = (action["press"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = (action["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard press.isEmpty != key.isEmpty else { return fail(DesktopTriggerText.nothingToPress) }
        let what: DesktopTriggerAction = press.isEmpty ? .key(key) : .press(press)
        if case .key(let combo) = what, case .failure = DesktopKeys.parse(combo) { return fail("\"\(combo)\" is not a key combination I know.") }
        if sound == nil, let why = DesktopTriggerSafety.phraseRefusal(words) { return fail(why) }
        if let why = DesktopTriggerSafety.refusal(for: what, label: press, secure: false) { return fail(why) }
        let when = sound ?? .phrase(DesktopFastPath.normalize(words))
        let everywhere = (args["where"] as? String) == "everywhere"
        let always = (args["lasts"] as? String) == "always"
        guard DesktopTriggerSafety.userWords(transcript: userTranscript, spoken: heardWords, trigger: when, action: what,
                                             everywhere: everywhere, always: always) else { return fail(DesktopTriggerText.refusedWords) }
        var app: String?
        var appName = "any app"
        if !everywhere {
            guard let probe = await screen.frontWindowProbe() else { return fail("I cannot tell which app is in front.") }
            app = probe.app
            appName = probe.name.isEmpty ? probe.app : probe.name
        }
        let rule = DesktopTriggerRule(trigger: when, action: what, app: app, appName: appName, lasts: always ? .always : .session,
                                      sends: DesktopTriggerSafety.sends(what, label: press), created: now())
        guard store.canSave(rule) else { return fail(DesktopTriggerText.full(DesktopTriggerRules.limit)) }
        // A rule that sends is asked about once, when it is made.
        if rule.sends, !(await ask(DesktopTriggerText.question(rule))) { return reply("I did not save the rule.", false) }
        switch store.save(rule) {
        case .full: return fail(DesktopTriggerText.full(DesktopTriggerRules.limit))
        case .saved(let saved, let replaced): return reply(DesktopTriggerText.said(saved, replaced: replaced), false)
        }
    }
}
