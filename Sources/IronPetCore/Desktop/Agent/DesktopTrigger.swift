import Foundation

/// What starts a rule. A phrase is stored as `DesktopFastPath.normalize` writes it. The sound kinds are here so a later change adds
/// no new model, and no part of ironpet raises them yet.
package enum DesktopTrigger: Codable, Equatable, Hashable {
    case phrase(String)
    case snap
    case doubleSnap
    case clap

    private enum Keys: String, CodingKey { case kind, phrase }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "phrase": self = .phrase(try container.decode(String.self, forKey: .phrase))
        case "snap": self = .snap
        case "doubleSnap": self = .doubleSnap
        case "clap": self = .clap
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown trigger kind")
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .phrase(let text): try container.encode("phrase", forKey: .kind); try container.encode(text, forKey: .phrase)
        case .snap: try container.encode("snap", forKey: .kind)
        case .doubleSnap: try container.encode("doubleSnap", forKey: .kind)
        case .clap: try container.encode("clap", forKey: .kind)
        }
    }

    /// The words that name a sound kind, for "forget the snap".
    package var soundName: String? {
        switch self {
        case .phrase: return nil
        case .snap: return "snap"
        case .doubleSnap: return "double snap"
        case .clap: return "clap"
        }
    }
}

/// What a rule does: presses one named control, or one key combination. Nothing else.
package enum DesktopTriggerAction: Codable, Equatable {
    case press(String)
    case key(String)

    private enum Keys: String, CodingKey { case press, key }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        if let label = try container.decodeIfPresent(String.self, forKey: .press) { self = .press(label); return }
        self = .key(try container.decode(String.self, forKey: .key))
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .press(let label): try container.encode(label, forKey: .press)
        case .key(let combo): try container.encode(combo, forKey: .key)
        }
    }

    /// The same action as a tool call of the agent's loop. `id` is the element the control was found as.
    package func call(id: Int?) -> DesktopToolCall {
        switch self {
        case .press: return DesktopToolCall(name: "press", args: ["id": id ?? 0])
        case .key(let combo): return DesktopToolCall(name: "key", args: ["combo": combo])
        }
    }
}

package struct DesktopTriggerRule: Codable, Equatable, Identifiable {
    package enum Lasts: String, Codable { case session, always }

    package var id: UUID
    package var trigger: DesktopTrigger
    package var action: DesktopTriggerAction
    /// The app the rule is for, as `frontWindowProbe` names it (bundle id, else name). Nil for every app.
    package var app: String?
    /// The app's name as the user knows it, for sentences. "any app" for a rule with no app.
    package var appName: String
    package var lasts: Lasts
    /// The action sends a message, so it waits 2 seconds with a Cancel before it runs.
    package var sends: Bool
    package var enabled: Bool
    package var created: Date

    package init(id: UUID = UUID(), trigger: DesktopTrigger, action: DesktopTriggerAction, app: String?, appName: String, lasts: Lasts,
                 sends: Bool, enabled: Bool = true, created: Date = Date()) {
        self.id = id
        self.trigger = trigger
        self.action = action
        self.app = app
        self.appName = appName
        self.lasts = lasts
        self.sends = sends
        self.enabled = enabled
        self.created = created
    }
}

/// Something that may fire a rule: a heard phrase now, a sound later.
package struct DesktopTriggerEvent: Equatable {
    package var trigger: DesktopTrigger
    package var at: Date

    package init(_ trigger: DesktopTrigger, at: Date) {
        self.trigger = trigger
        self.at = at
    }
}

/// The sentences about rules. The code writes them, so the model never paraphrases what was saved.
package enum DesktopTriggerText {
    /// Seconds a sending rule waits, with a Cancel, before it presses.
    package static let countdown = 2.0

    private static func quoted(_ text: String) -> String { "\"\(text)\"" }

    /// "say "ship it"", "snap", for the start of a line.
    private static func event(_ trigger: DesktopTrigger) -> String {
        switch trigger {
        case .phrase(let text): return "say \(quoted(text))"
        case .snap: return "snap your fingers"
        case .doubleSnap: return "snap twice"
        case .clap: return "clap"
        }
    }

    private static func place(_ rule: DesktopTriggerRule) -> String { rule.app == nil ? "in any app" : "in \(rule.appName)" }

    private static func what(_ action: DesktopTriggerAction) -> String {
        switch action {
        case .press(let label): return "press \(label)"
        case .key(let combo): return "press \(combo)"
        }
    }

    /// The one question asked when a sending rule is made.
    package static func question(_ rule: DesktopTriggerRule) -> String {
        "When you \(event(rule.trigger)) \(place(rule)), \(what(rule.action))? You can cancel for \(Int(countdown)) seconds."
    }

    /// What the agent says after it saved a rule.
    package static func said(_ rule: DesktopTriggerRule, replaced: Bool) -> String {
        var text = replaced ? "This replaces the earlier rule. " : ""
        text += "When you \(event(rule.trigger)) \(place(rule)), I will \(what(rule.action))."
        if rule.sends { text += " You get \(Int(countdown)) seconds to cancel." }
        text += rule.lasts == .session ? " It lasts until desktop mode turns off." : " I keep it until you remove it."
        return text
    }

    /// One line of Settings.
    package static func settingsLine(_ rule: DesktopTriggerRule) -> String {
        let head = event(rule.trigger)
        return head.prefix(1).uppercased() + head.dropFirst() + " \(place(rule)): \(what(rule.action)). "
            + (rule.lasts == .session ? "Until desktop mode turns off." : "Kept until you remove it.")
    }

    /// What the agent says after it removed rules.
    package static func forgot(_ rules: [DesktopTriggerRule]) -> String {
        guard let first = rules.first else { return none }
        let one = "I removed the rule: when you \(event(first.trigger)) \(place(first)), \(what(first.action))."
        return rules.count == 1 ? one : one + " \(rules.count - 1) more for the same words went too."
    }

    package static let none = "I have no rule like that."
    package static let refusedWords = "I can only make a rule from your own words."
    package static let refusedAction = "I won't run delete, payment or password actions from a trigger."
    package static let nothingToPress = "A rule can only press one named control or one key combination."

    package static func full(_ limit: Int) -> String { "You have \(limit) rules already, so I did not save this one. Remove one first." }
}
