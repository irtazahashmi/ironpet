import Foundation

/// The five questions of the About you step, in the order the pet asks them.
public enum AboutYouQuestion: String, CaseIterable, Codable, Sendable {
    case days, hours, nudging, offload, forgetting

    public static let weekdays9to6 = "Weekdays, 9 to 6"
    public static let anyTime = "Any time"
    public static let quietly = "Quietly, only when it matters"
    public static let proactively = "Proactively, when I could use a nudge"

    /// What the pet asks. The first question follows a short intro, the others a one-line acknowledgement.
    public var prompt: String {
        switch self {
        case .days: "What fills most of your days?"
        case .hours: "When do you usually work?"
        case .nudging: "How should I nudge you?"
        case .offload: "Got it. What would you love to take off your plate? Pick as many as you like."
        case .forgetting: "What do you keep forgetting or dropping?"
        }
    }

    public var multiple: Bool { self == .offload || self == .forgetting }

    public var chips: [String] {
        switch self {
        case .days: ["Meetings and email", "Focused work, like coding or writing", "Calls and talking to people", "A bit of everything"]
        case .hours: [Self.weekdays9to6, "Weekdays, 8 to 4", "Weekdays, 10 to 7", Self.anyTime]
        case .nudging: [Self.quietly, Self.proactively]
        case .offload: ["Staying on top of email", "Remembering follow-ups", "Prepping for meetings", "Tracking tasks across tools", "Writing and replies"]
        case .forgetting: ["Replying to people", "Follow-ups after meetings", "Small promises I make", "Deadlines"]
        }
    }

    /// How the answer reads in memory, ahead of the user's words.
    public var memoryLead: String {
        switch self {
        case .days: "Spends most days on"
        case .hours: "Usually works"
        case .nudging: "Prefers to be nudged"
        case .offload: "Would like help with"
        case .forgetting: "Often forgets or drops"
        }
    }
}

/// One answer: the chips picked and the user's own words from "Something else", kept as typed.
public struct AboutYouAnswer: Equatable, Codable, Sendable {
    public var picks: [String] = []
    public var other = ""

    /// A longer answer would not fit in one memory fact (`config.memory.noteMaxLength`, 240 by default).
    public static let maxOther = 80

    public init(picks: [String] = [], other: String = "") {
        self.picks = picks
        self.other = String(other.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxOther))
    }

    /// Picks first, then the free text. Empty when nothing was said.
    public var values: [String] { picks + (other.isEmpty ? [] : [other]) }
    public var isEmpty: Bool { values.isEmpty }
    public var text: String { values.joined(separator: ", ") }
}


extension AboutYouAnswer {
    /// The fact one answer becomes in memory, with the user's words as typed.
    public func fact(for question: AboutYouQuestion) -> String { "\(question.memoryLead): \(text)" }
}
