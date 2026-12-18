import Foundation

/// How a request ended, as far as the user must be told. Every case except nothing-was-asked becomes a card by the flame and,
/// when allowed, a spoken line.
package enum DesktopRequestOutcome: Equatable {
    case success(String)
    case partial(String)
    case wrongResult(String)
    case notFound(String)
    case failed(String)
    /// An early end the code wrote: it gave up, ran out of steps or hit a limit.
    case gaveUp(String)
    case question(String)
    case stopped
    /// The task's estimated cost reached the money limit of this amount.
    case moneyLimit(Double)
    case declined
    case handedOver(String)
    /// Desktop mode turned off. Only a reason that `notifies` becomes a notice.
    case modeOff(DesktopModeOffReason)

    /// `targetName` is the agent a hand over went to. Nil for `.ignored`: nothing was asked, so nothing is said.
    package init?(result: DesktopAgentResult, targetName: String) {
        switch result.kind {
        case .ignored:
            return nil
        case .stopped:
            if let limit = result.moneyLimit { self = .moneyLimit(limit) } else { self = .stopped }
        case .declined:
            self = .declined
        case .done:
            if result.handedOver { self = .handedOver(targetName) }
            else if DesktopCard.asksBack(result.summary) { self = .question(result.summary) }
            else { self = .success(result.summary) }
        case .failed:
            switch result.shortfall {
            case .partial?: self = .partial(result.summary)
            case .wrongResult?: self = .wrongResult(result.summary)
            case .notFound?: self = .notFound(result.summary)
            case nil: self = result.headline == nil ? .failed(result.summary) : .gaveUp(result.summary)
            }
        }
    }

    /// One value per case. The test maps each through an exhaustive `switch`, so a new case does not compile until it is listed here.
    package static let examples: [DesktopRequestOutcome] = [
        .success("Opened YouTube."), .partial("Opened YouTube in the default profile, not Work."), .wrongResult("It opened Maps, not Mail."),
        .notFound("There is no Merge button."), .failed("The key is missing."), .gaveUp("Stopped at 4 of 8: butter."),
        .question("Which profile?"), .stopped, .moneyLimit(10), .declined, .handedOver("Ghost"), .modeOff(.call(apps: ["com.google.Chrome"])),
    ]
}

/// The card and the spoken line for one end of a request. Pure: the app draws the card and says the line.
package struct DesktopRequestNotice: Equatable {
    package var text: String
    /// What the helper says aloud, or nil when it says nothing.
    package var spoken: String?
    package var kind: DesktopCard.Kind
    /// Every notice has the x.
    package var closable: Bool

    package init(text: String, spoken: String?, kind: DesktopCard.Kind, closable: Bool) {
        self.text = text
        self.spoken = spoken
        self.kind = kind
        self.closable = closable
    }

    package static func make(for outcome: DesktopRequestOutcome) -> DesktopRequestNotice {
        switch outcome {
        case .success(let text):
            return DesktopRequestNotice(text: text, spoken: spokenLine(text), kind: .notice, closable: true)
        case .partial(let text), .wrongResult(let text), .notFound(let text), .failed(let text), .gaveUp(let text):
            return DesktopRequestNotice(text: text, spoken: text, kind: .failure, closable: true)
        case .question(let text):
            return DesktopRequestNotice(text: text, spoken: text, kind: .question, closable: true)
        case .stopped:
            return DesktopRequestNotice(text: "Stopped.", spoken: nil, kind: .notice, closable: true)
        case .moneyLimit(let limit):
            let text = DesktopTaskBudget.stopText(limit: limit)
            return DesktopRequestNotice(text: text, spoken: text, kind: .notice, closable: true)
        case .declined:
            return DesktopRequestNotice(text: "Cancelled: you said no.", spoken: nil, kind: .notice, closable: true)
        case .handedOver(let name):
            return DesktopRequestNotice(text: "Passed to \(name).", spoken: nil, kind: .notice, closable: true)
        case .modeOff(let reason):
            return DesktopRequestNotice(text: reason.text, spoken: reason.text, kind: .notice, closable: true)
        }
    }

    /// The notice to show, or nil for the one end that shows nothing: an off the user caused.
    package static func notice(for outcome: DesktopRequestOutcome) -> DesktopRequestNotice? {
        if case .modeOff(let reason) = outcome, !reason.notifies { return nil }
        return make(for: outcome)
    }

    /// The first sentence of a summary, or "Done." when it is over 20 words.
    package static func spokenLine(_ summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Done." }
        var sentence = trimmed
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let character = trimmed[index]
            let next = trimmed.index(after: index)
            if ".!?".contains(character), next == trimmed.endIndex || trimmed[next].isWhitespace {
                sentence = String(trimmed[..<next])
                break
            }
            index = next
        }
        return sentence.split(whereSeparator: \.isWhitespace).count > 20 ? "Done." : sentence
    }

    /// What decides whether the line is said.
    package struct SpeakContext: Equatable {
        /// `config.speech.canSpeak`.
        package var speechOn: Bool
        /// A call, a meeting or a locked screen: the helper does not talk.
        package var quiet: Bool
        package var voiceModeActive: Bool
        /// The chat is reading an answer aloud.
        package var chatReading: Bool
        /// `desktop_do` started the request. The main agent reports its end.
        package var startedByChat: Bool

        package init(speechOn: Bool, quiet: Bool, voiceModeActive: Bool, chatReading: Bool, startedByChat: Bool) {
            self.speechOn = speechOn
            self.quiet = quiet
            self.voiceModeActive = voiceModeActive
            self.chatReading = chatReading
            self.startedByChat = startedByChat
        }
    }

    package static func speaks(_ notice: DesktopRequestNotice, context: SpeakContext) -> Bool {
        notice.spoken != nil && context.speechOn && !context.quiet && !context.voiceModeActive && !context.chatReading && !context.startedByChat
    }

    /// Seconds the card stays. A notice holds 4. Any other card holds 6 plus 0.35 per word, between 6 and 30, and never less than
    /// the spoken line plus 2.
    package static func holdSeconds(kind: DesktopCard.Kind, text: String, spokenSeconds: TimeInterval) -> TimeInterval {
        if kind == .notice { return noticeSeconds }
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return max(min(30, max(6, 6 + 0.35 * words)), spokenSeconds + 2)
    }

    package static let noticeSeconds: TimeInterval = 4

    /// A rough length of a spoken line, for the hold: 2.5 words a second.
    package static func estimatedSeconds(of spoken: String?) -> TimeInterval {
        guard let spoken else { return 0 }
        return Double(spoken.split(whereSeparator: \.isWhitespace).count) / 2.5
    }
}
