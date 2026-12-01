import Foundation

/// The five questions of the About you step, in the order the pet asks them.
package enum AboutYouQuestion: String, CaseIterable, Codable {
    case days, hours, nudging, offload, forgetting

    /// What the pet asks. The first question follows a short intro, the others a one-line acknowledgement.
    package var prompt: String {
        switch self {
        case .days: "What fills most of your days?"
        case .hours: "When do you usually work?"
        case .nudging: "How should I nudge you?"
        case .offload: "Got it. What would you love to take off your plate? Pick as many as you like."
        case .forgetting: "What do you keep forgetting or dropping?"
        }
    }

    package var multiple: Bool { self == .offload || self == .forgetting }

    package var chips: [String] {
        switch self {
        case .days: ["Meetings and email", "Focused work, like coding or writing", "Calls and talking to people", "A bit of everything"]
        case .hours: [AboutYou.weekdays9to6, "Weekdays, 8 to 4", "Weekdays, 10 to 7", AboutYou.anyTime]
        case .nudging: [AboutYou.quietly, AboutYou.proactively]
        case .offload: ["Staying on top of email", "Remembering follow-ups", "Prepping for meetings", "Tracking tasks across tools", "Writing and replies"]
        case .forgetting: ["Replying to people", "Follow-ups after meetings", "Small promises I make", "Deadlines"]
        }
    }

    /// How the answer reads in memory, ahead of the user's words.
    var memoryLead: String {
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
package struct AboutYouAnswer: Equatable, Codable {
    package var picks: [String] = []
    package var other = ""

    /// A longer answer would not fit in one memory fact (`config.memory.noteMaxLength`, 240 by default).
    package static let maxOther = 80

    package init(picks: [String] = [], other: String = "") {
        self.picks = picks
        self.other = String(other.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxOther))
    }

    /// Picks first, then the free text. Empty when nothing was said.
    package var values: [String] { picks + (other.isEmpty ? [] : [other]) }
    package var isEmpty: Bool { values.isEmpty }
    package var text: String { values.joined(separator: ", ") }
}

/// The About you chat: which question is up, what was answered, and the summary the pet gives back. It holds no UI and writes
/// nothing until `save` runs, so a skipped step leaves memory and settings as they were.
package struct AboutYou: Equatable {
    package static let weekdays9to6 = "Weekdays, 9 to 6"
    package static let anyTime = "Any time"
    package static let quietly = "Quietly, only when it matters"
    package static let proactively = "Proactively, when I could use a nudge"

    package enum Phase: Equatable {
        case asking(AboutYouQuestion)
        case summary
    }

    package private(set) var answers: [AboutYouQuestion: AboutYouAnswer] = [:]
    package private(set) var phase: Phase = .asking(.days)
    /// Set by "Change something": after the one answer is changed, the chat goes straight back to the summary.
    private var returnsToSummary = false
    /// True while one answer is being changed from the summary.
    package var isChanging: Bool { returnsToSummary }

    package init() {}

    package var question: AboutYouQuestion? {
        if case .asking(let q) = phase { return q }
        return nil
    }

    /// Questions already answered, in order, for the chat to replay above the one that is up.
    package var history: [(question: AboutYouQuestion, answer: AboutYouAnswer)] {
        AboutYouQuestion.allCases.compactMap { q in answers[q].map { (q, $0) } }
    }

    /// Records the answer to the current question and moves on. An empty answer is ignored.
    package mutating func answer(picks: [String] = [], other: String = "") {
        guard case .asking(let q) = phase else { return }
        let answer = AboutYouAnswer(picks: picks, other: other)
        guard !answer.isEmpty else { return }
        answers[q] = answer
        if returnsToSummary {
            returnsToSummary = false
            phase = .summary
        } else if let next = AboutYouQuestion.allCases.firstIndex(of: q).map({ $0 + 1 }), next < AboutYouQuestion.allCases.count {
            phase = .asking(AboutYouQuestion.allCases[next])
        } else {
            phase = .summary
        }
    }

    /// "Change something": asks `question` again. The old answer stays until a new one replaces it.
    package mutating func change(_ question: AboutYouQuestion) {
        guard phase == .summary else { return }
        returnsToSummary = true
        phase = .asking(question)
    }

    /// Leaves a change without answering. The summary shows the old answer.
    package mutating func cancelChange() {
        guard returnsToSummary else { return }
        returnsToSummary = false
        phase = .summary
    }

    // MARK: Summary

    /// Three or four sentences on what the pet will do, built from the answers. Always ends on how it will nudge.
    package var summary: [String] {
        var lines: [String] = []
        if let offload = answers[.offload] {
            lines += offload.values.prefix(2).map(Self.offloadLine)
        }
        if let forgetting = answers[.forgetting] {
            lines.append("I'll remind you before these slip: \(forgetting.values.joined(separator: "; ")).")
        }
        if lines.count < 2, let days = answers[.days] {
            lines.append("I'll keep your days in mind (\(Self.lowercased(days.text))) when I decide what is worth a mention.")
        }
        lines.append(nudgeLine)
        return Array(lines.suffix(4))
    }

    private var nudgeLine: String {
        let quiet = answers[.nudging].map { $0.picks.contains(Self.quietly) } ?? false
        let hours = workHours.map { $0.enabled ? " I stay silent outside \(Self.describe($0))." : "" } ?? ""
        let how = quiet ? "I stay quiet and only speak up when something is due or slipping." : "I speak up when something could use a nudge."
        return how + hours
    }

    private static func offloadLine(_ item: String) -> String {
        switch item {
        case "Staying on top of email": "I'll help you keep up with email, starting with threads that need a reply."
        case "Remembering follow-ups": "After each meeting, I'll list the follow-ups you promised."
        case "Prepping for meetings": "Before a meeting, I'll gather what you need to know."
        case "Tracking tasks across tools": "I'll keep one task list, so nothing lives only in your head."
        case "Writing and replies": "I'll draft replies and writing for you to edit."
        default: "I'll help with \"\(item)\"."
        }
    }

    private static func lowercased(_ text: String) -> String { text.prefix(1).lowercased() + text.dropFirst() }

    // MARK: Settings

    /// The work hours the hours answer sets, nil when it sets none (nothing answered, or words that name no time).
    package var workHours: Config.Nudges.WorkHours? {
        guard let answer = answers[.hours] else { return nil }
        if answer.picks.contains(Self.anyTime) { return Config.Nudges.WorkHours(enabled: false) }
        if answer.picks.contains(Self.weekdays9to6) { return Config.Nudges.WorkHours(enabled: true, start: "09:00", end: "18:00") }
        if answer.picks.contains("Weekdays, 8 to 4") { return Config.Nudges.WorkHours(enabled: true, start: "08:00", end: "16:00") }
        if answer.picks.contains("Weekdays, 10 to 7") { return Config.Nudges.WorkHours(enabled: true, start: "10:00", end: "19:00") }
        return Self.parseHours(answer.other)
    }

    /// The nudging answer laid over `current`. Free text names no mode, so it changes nothing.
    package func nudges(over current: Config.Nudges) -> Config.Nudges {
        var nudges = current
        if let answer = answers[.nudging] {
            if answer.picks.contains(Self.quietly) { nudges.mode = .quiet }
            if answer.picks.contains(Self.proactively) { nudges.mode = .proactive }
        }
        if let hours = workHours { nudges.workHours = hours }
        return nudges
    }

    private static func describe(_ hours: Config.Nudges.WorkHours) -> String {
        let days = hours.weekdays
        let weekdays = ["mon", "tue", "wed", "thu", "fri"]
        let label = days == weekdays ? "weekdays" : days.count == 7 ? "every day" : days.joined(separator: ", ")
        return "\(label) \(clock(hours.start)) to \(clock(hours.end))"
    }

    private static func clock(_ text: String) -> String {
        guard let minutes = Config.Nudges.WorkHours.minutes(text) else { return text }
        let hour = minutes / 60 % 12 == 0 ? 12 : minutes / 60 % 12
        return minutes % 60 == 0 ? "\(hour)" : "\(hour):" + String(format: "%02d", minutes % 60)
    }

    /// Reads "9 to 6", "weekends 10am-4pm" or "8:30 until 5:30 every day". Nil when two times cannot be found. An end with no am or pm
    /// that falls before the start is the afternoon ("9 to 6" is 09:00 to 18:00).
    package static func parseHours(_ text: String) -> Config.Nudges.WorkHours? {
        let lower = text.lowercased()
        let time = #"(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"#
        guard let regex = try? NSRegularExpression(pattern: time + #"\s*(?:to|until|till|-|–)\s*"# + time) else { return nil }
        let range = NSRange(lower.startIndex..., in: lower)
        guard let match = regex.firstMatch(in: lower, range: range) else { return nil }
        func group(_ i: Int) -> String? { Range(match.range(at: i), in: lower).map { String(lower[$0]) } }
        func minutes(hour: String?, minute: String?, meridiem: String?, after start: Int? = nil) -> Int? {
            guard var h = hour.flatMap({ Int($0) }), (0...24).contains(h) else { return nil }
            let m = minute.flatMap { Int($0) } ?? 0
            guard (0..<60).contains(m) else { return nil }
            if meridiem == "pm", h < 12 { h += 12 }
            if meridiem == "am", h == 12 { h = 0 }
            var total = h * 60 + m
            if meridiem == nil, let start, total <= start, h < 12 { total += 12 * 60 }
            return total < 24 * 60 ? total : nil
        }
        guard let start = minutes(hour: group(1), minute: group(2), meridiem: group(3)),
              let end = minutes(hour: group(4), minute: group(5), meridiem: group(6), after: start), start != end else { return nil }
        let days: [String]
        if lower.contains("weekend") { days = ["sat", "sun"] }
        else if lower.contains("every day") || lower.contains("daily") || lower.contains("7 days") { days = Config.Nudges.WorkHours.dayNames }
        else { days = ["mon", "tue", "wed", "thu", "fri"] }
        return Config.Nudges.WorkHours(enabled: true, start: Config.Nudges.WorkHours.text(minutes: start),
                                       end: Config.Nudges.WorkHours.text(minutes: end), weekdays: days)
    }

    // MARK: Memory

    /// One fact per answered question, with the user's words as typed. Written to the "About me" page by `save`.
    package var facts: [String] {
        AboutYouQuestion.allCases.compactMap { q in
            answers[q].map { "\(q.memoryLead): \($0.text)" }
        }
    }

    /// Writes the facts to the "About me" page and returns the claim each question's fact lives in. Pass what an earlier call returned
    /// as `previous` when the user changed an answer after saving: the old fact is edited in place, not left beside the new one. A fact
    /// that is already on the page is reused. Refused text (too long, or holding a secret) is logged and left out.
    @MainActor @discardableResult
    package func save(into store: EntityMemoryStore, previous: [AboutYouQuestion: Int64] = [:]) -> [AboutYouQuestion: Int64] {
        var saved: [AboutYouQuestion: Int64] = [:]
        for q in AboutYouQuestion.allCases {
            guard let answer = answers[q] else { continue }
            let fact = "\(q.memoryLead): \(answer.text)"
            let key = MemoryNote.normalized(fact)
            if let existing = store.claims(of: "me").first(where: { MemoryNote.normalized($0.text) == key }) {
                saved[q] = existing.id
                continue
            }
            let result = previous[q].flatMap { id in store.claims(of: "me").contains { $0.id == id } ? store.editClaim(id, to: fact) : nil }
                ?? store.addClaim(fact, to: "me")
            switch result {
            case .success(let claim): saved[q] = claim.id
            case .failure(let error): NSLog("ironpet: About you fact not saved: \(error.message)")
            }
        }
        return saved
    }

    /// The one line the ready screen shows for this step. `saved` counts the facts memory took, which is fewer than the answers
    /// when memory is off or refused one.
    package static func readyLine(saved: Int) -> String { saved == 1 ? "1 answer saved to memory" : "\(saved) answers saved to memory" }
}
