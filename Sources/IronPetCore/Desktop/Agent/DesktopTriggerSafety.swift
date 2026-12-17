import Foundation

/// The checks a rule passes when it is made and again when it fires. All pure.
package enum DesktopTriggerSafety {
    private static let sendingWords: Set<String> = ["send", "sends", "sending", "submit", "submits", "submitting"]
    private static let sendingCombos: Set<String> = ["cmd+return", "cmd+enter"]
    /// Combos that quit the app, which `riskyCombos` does not list.
    private static let quitCombos: Set<String> = ["cmd+q", "cmd+opt+q"]
    private static let sendingPattern = try! NSRegularExpression(pattern: #"\b(send|sends|sending|submit|submits|submitting)\b"#, options: .caseInsensitive)
    private static let passwordPattern = try! NSRegularExpression(pattern: #"\b(password|passwords|passcode|passphrase)\b"#, options: .caseInsensitive)

    package static func combo(_ text: String) -> String { text.lowercased().replacingOccurrences(of: " ", with: "") }

    /// A label with its sending words taken out, which is what the delete and payment checks read.
    private static func withoutSending(_ label: String) -> String {
        sendingPattern.stringByReplacingMatches(in: label, range: NSRange(label.startIndex..., in: label), withTemplate: " ")
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Whether the action sends a message: a control that says send or submit, or Cmd+Return. Such a rule waits 2 seconds with a Cancel.
    package static func sends(_ action: DesktopTriggerAction, label: String) -> Bool {
        switch action {
        case .press: return matches(sendingPattern, label) && refusal(for: action, label: label, secure: false) == nil
        case .key(let text): return sendingCombos.contains(combo(text))
        }
    }

    /// Why a trigger never runs this, or nil. The words that send are allowed (a rule for them waits 2 seconds). Every other risky
    /// word, a payment, a password and a key that deletes or quits is refused.
    package static func refusal(for action: DesktopTriggerAction, label: String, secure: Bool) -> String? {
        if secure { return DesktopTriggerText.refusedAction }
        switch action {
        case .press(let name):
            for text in [name, label] {
                if DesktopPayment.isPayControl(text) || matches(passwordPattern, text) { return DesktopTriggerText.refusedAction }
                if DesktopConfirmation.riskyWord(in: withoutSending(text)) != nil { return DesktopTriggerText.refusedAction }
            }
        case .key(let text):
            let combo = combo(text)
            if DesktopConfirmation.riskyCombos.contains(combo), !sendingCombos.contains(combo) { return DesktopTriggerText.refusedAction }
            if quitCombos.contains(combo) { return DesktopTriggerText.refusedAction }
        }
        return nil
    }

    /// Why this phrase cannot be a trigger, or nil. A phrase the agent already understands (an answer, "stop", "wait", "scroll down",
    /// "open Safari", "again", "continue") keeps its meaning.
    package static func phraseRefusal(_ phrase: String) -> String? {
        let text = DesktopFastPath.normalize(phrase)
        guard !text.isEmpty else { return "A trigger needs words to listen for." }
        let taken = DesktopAnswer.verdict(text) != .unclear
            || DesktopInterrupt.classify(text, retryActive: true) != .none
            || DesktopFastPath.isAgain(text)
            || DesktopResume.isContinue(text)
            || DesktopAgent.phantoms.contains(text)
            || DesktopFastPath(appExists: { _ in true }).parse(text) != nil
        return taken ? "\"\(text)\" already means something to me, so it cannot be a trigger." : nil
    }

    private static let everywhereWords = ["everywhere", "anywhere", "any app", "every app", "all apps", "all my apps", "any application"]
    private static let alwaysWords: Set<String> = ["always", "permanent", "permanently", "forever", "keep", "save", "remember"]

    private static func words(_ text: String) -> [String] { DesktopFastPath.normalize(text).split(separator: " ").map(String.init) }

    private static func contains(_ said: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, said.count >= needle.count else { return false }
        return (0...(said.count - needle.count)).contains { Array(said[$0..<($0 + needle.count)]) == needle }
    }

    private static let spoken: [String: [String]] = ["cmd": ["command", "cmd"], "ctrl": ["control", "ctrl"], "opt": ["option", "alt", "opt"],
                                                     "return": ["return", "enter"], "esc": ["escape", "esc"], "delete": ["delete", "backspace"]]

    /// The words that name each sound. "double snap" and "snap twice" name the double snap only, so they do not make a snap rule.
    private static func soundNamed(_ trigger: DesktopTrigger, in said: [String]) -> Bool {
        let double = ["double snap", "double snaps", "snap twice", "snaps twice"].map(words)
        switch trigger {
        case .phrase: return false
        case .doubleSnap: return double.contains { contains(said, $0) }
        case .clap: return ["clap", "claps", "clapping"].contains { said.contains($0) }
        case .snap:
            var rest = said
            for pair in double where pair.count == 2 {
                while let at = (0..<max(rest.count - 1, 0)).first(where: { Array(rest[$0..<($0 + 2)]) == pair }) { rest.removeSubrange(at..<(at + 2)) }
            }
            return ["snap", "snaps", "snapping"].contains { rest.contains($0) } || contains(rest, ["click", "my", "fingers"])
                || contains(rest, ["click", "your", "fingers"])
        }
    }

    /// Whether the user's own words hold `text`, such as the phrase of a rule they ask to forget.
    package static func said(_ text: String, transcript: String, spoken sentences: [String]) -> Bool {
        var needle = words(text)
        while let first = needle.first, ["the", "my", "that"].contains(first) { needle.removeFirst() }
        return contains(([transcript] + sentences).flatMap { words($0) }, needle)
    }

    /// Whether the user's own words hold the trigger, the control's name (or the key) and, for a wide or lasting rule, the words that
    /// ask for it. `transcript` is this request, `spoken` the sentences heard while it ran. Earlier requests and screen text never count.
    package static func userWords(transcript: String, spoken sentences: [String], trigger: DesktopTrigger, action: DesktopTriggerAction,
                                  everywhere: Bool, always: Bool) -> Bool {
        let said = ([transcript] + sentences).flatMap { words($0) }
        switch trigger {
        case .phrase(let phrase): guard contains(said, words(phrase)) else { return false }
        default: guard soundNamed(trigger, in: said) else { return false }
        }
        switch action {
        case .press(let label): guard contains(said, words(label)) else { return false }
        case .key(let text):
            for part in combo(text).split(separator: "+").map(String.init) {
                let options = spoken[part] ?? [part]
                guard options.contains(where: { said.contains($0) }) else { return false }
            }
        }
        if everywhere, !everywhereWords.contains(where: { contains(said, words($0)) }) { return false }
        if always, !said.contains(where: { alwaysWords.contains($0) }) { return false }
        return true
    }
}
