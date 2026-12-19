import Foundation

/// When the agent must ask before it acts, and how the answer is read. The word list merges `DesktopSafety`'s with the verbs the
/// Steer prototype added, so a button called "Remove" or "Unsubscribe" asks here even though the MCP tools let it through.
package enum DesktopConfirmation {
    private static let extra = try! NSRegularExpression(
        pattern: #"\b(remove|trash|erase|order now|place order|unsubscribe)\b"#,
        options: .caseInsensitive)

    /// The risky word in `text`, from `DesktopSafety`'s list first.
    package static func riskyWord(in text: String) -> String? {
        if let verb = DesktopSafety.riskyVerb(in: text) { return verb }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = extra.firstMatch(in: text, range: range), let found = Range(match.range, in: text) else { return nil }
        return text[found].lowercased()
    }

    /// Key combos that send, delete or close in most apps, whatever has the focus.
    package static let riskyCombos: Set<String> = ["cmd+delete", "cmd+backspace", "cmd+return", "cmd+enter", "cmd+shift+delete"]

    /// Why `call` needs the user's yes first, or nil. `label` is what the target element shows, `secure` whether it is a password field.
    package static func reason(for call: DesktopToolCall, label: String, secure: Bool) -> String? {
        // A password field is refused by the service without a question, for the text tools.
        if DesktopTextTools.names.contains(call.name), secure { return nil }
        if call.needsConfirmation { return "the model marked it as sending, deleting, paying or entering a password" }
        if secure { return "it types into a password field" }
        switch call.name {
        case "press", "click", "click_at", "set_value", "type_text", "edit_text", "drag":
            if let word = riskyWord(in: label) { return "the element says \"\(word)\"" }
        case "key":
            for raw in DesktopKeyList.combos(of: call) {
                let combo = raw.lowercased().replacingOccurrences(of: " ", with: "")
                if riskyCombos.contains(combo) { return "the key \(combo) sends, deletes or quits in most apps" }
            }
        default:
            break
        }
        return nil
    }

    /// Whether the only reason `call` asks is a label that says send. The service then asks its own question about the message and the
    /// person, so the pill's generic one is dropped and the user is asked once.
    package static func onlySendsMessage(_ call: DesktopToolCall, label: String, secure: Bool) -> Bool {
        guard !call.needsConfirmation, !secure, ["press", "click", "click_at", "set_value", "type_text", "edit_text", "drag"].contains(call.name) else { return false }
        guard let word = riskyWord(in: label) else { return false }
        return ["send", "sends", "sending"].contains(word)
    }

    /// The question the pill asks.
    /// `payment` is what the page shows when the label pays: the question then names the total and the shop.
    package static func question(for call: DesktopToolCall, label: String, secure: Bool, payment: DesktopPayment? = nil) -> String {
        if let payment, !secure, DesktopPayment.isPayControl(label) { return payment.question }
        switch call.name {
        case "edit_text": return "Change the text in \(label.isEmpty ? "this field" : "\"\(clip(label, 40))\"")?"
        case "type_text", "set_value": return secure ? "Type into a password field?" : "Type \"\(clip(call.args["text"] as? String ?? "", 40))\"?"
        case "key": return "Press \(DesktopKeyList.combos(of: call).joined(separator: ", ").isEmpty ? "this key" : DesktopKeyList.combos(of: call).joined(separator: ", "))?"
        default: return label.isEmpty ? "Do this?" : "Press \"\(clip(label, 40))\"?"
        }
    }

    private static func clip(_ text: String, _ count: Int) -> String {
        let one = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return one.count > count ? String(one.prefix(count)) + "…" : one
    }
}

/// Reads a spoken answer to a confirmation. Only a clear yes continues; anything else, including silence, cancels.
package enum DesktopAnswer {
    private static let yes: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "go ahead", "do it", "confirm", "confirmed",
                                           "approve", "proceed", "go for it", "yes please", "yes do it", "sure go ahead", "send it"]

    package static func isYes(_ transcript: String) -> Bool {
        yes.contains(DesktopFastPath.normalize(transcript))
    }

    package enum Verdict: Equatable { case yes, no, unclear }

    private static let no: Set<String> = ["no", "nope", "nah", "no thanks", "no thank you", "don t", "do not", "don t do it", "do not do it", "no don t",
                                          "cancel", "never mind", "nevermind", "stop"]

    /// Only a clear yes confirms. A clear no declines. Anything else, such as other talk in the room, is neither, and the question waits.
    package static func verdict(_ transcript: String) -> Verdict {
        let normal = DesktopFastPath.normalize(transcript)
        if yes.contains(normal) { return .yes }
        return no.contains(normal) ? .no : .unclear
    }
}
