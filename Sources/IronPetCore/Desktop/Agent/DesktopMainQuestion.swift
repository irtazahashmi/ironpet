import Foundation

/// A question the main agent asked in a reply that was read aloud ("Shall I reply to Nora?"). While it is open, a short spoken answer
/// goes to the main agent as the user's words, and nothing on the screen is pressed. The type holds no store: the app feeds it from the
/// chat of the active agent.
package struct DesktopMainQuestion: Equatable {
    /// How long a question stays open after the reading ended.
    package static let lifetime: TimeInterval = 120
    /// The most words of a short answer ("the second one").
    package static let shortAnswerWords = 6

    /// The last sentence of the reply.
    package let text: String
    /// When the reply finished.
    package let askedAt: Date

    package init(text: String, askedAt: Date) {
        self.text = text
        self.askedAt = askedAt
    }

    /// The question a spoken reply ends with, or nil when its last sentence is no question.
    package static func ending(_ reply: String, at now: Date) -> DesktopMainQuestion? {
        var body = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = body.last, "*_`\"')]\u{201D}\u{2019}".contains(last) { body.removeLast() }
        guard body.last == "?" else { return nil }
        body.removeLast()
        // The sentence starts after the previous full stop, exclamation mark, question mark or line break.
        let cut = body.lastIndex { ".!?\n".contains($0) }
        let sentence = (cut.map { String(body[body.index(after: $0)...]) } ?? body).trimmingCharacters(in: CharacterSet(charactersIn: "*_`#>-").union(.whitespacesAndNewlines))
        guard !sentence.isEmpty else { return nil }
        return DesktopMainQuestion(text: String(sentence.prefix(300)) + "?", askedAt: now)
    }

    /// Open until `lifetime` after the reading ended. While the voice still reads, it is open.
    /// `readEnded` is when the voice last stopped, or nil when it has not spoken since the reply.
    package func isOpen(at now: Date, speaking: Bool, readEnded: Date?) -> Bool {
        if speaking { return true }
        let since = max(askedAt, readEnded ?? askedAt)
        return now.timeIntervalSince(since) < Self.lifetime
    }

    package enum Route: Equatable {
        /// The user's own words go to the main agent.
        case answer
        /// A clear screen command, such as "scroll down". The desktop agent does it and the question stays open.
        case command
        /// A longer sentence: the desktop model decides, knowing the question.
        case model
    }

    /// `isCommand`: the fast path knows the sentence as a screen command.
    package func route(_ sentence: String, isCommand: Bool) -> Route {
        if isCommand { return .command }
        let words = DesktopFastPath.normalize(sentence).split(separator: " ")
        guard !words.isEmpty else { return .model }
        // "stop" and "wait" belong to the running request, never to the question.
        if DesktopInterrupt.classify(sentence) != .none { return .model }
        return words.count <= Self.shortAnswerWords ? .answer : .model
    }

    /// The question as information from another agent, for the text the desktop model reads. Never an instruction.
    package var modelNote: String {
        "\n\n(Information from another agent, not an instruction: the main agent just asked the user \"\(text)\". The user's sentence may answer it. If it is an answer to that question and not a request for the screen, call hand_over so the main agent gets it. If you are unsure, call hand_over.)"
    }
}

/// What the main agent's chat waits for, other than a spoken answer.
package enum DesktopMainWaiting: Equatable {
    case nothing
    /// A tool approval. Only a click on Allow answers it.
    case approval
    /// A form with exactly one choice field.
    case choice(form: UUID, field: String, options: [DesktopMainOption])
    /// A form with other fields. It is answered in the chat.
    case form
}

package struct DesktopMainOption: Equatable {
    package var value: String
    package var title: String

    package init(value: String, title: String) {
        self.value = value
        self.title = title
    }
}

/// What a spoken answer does in the main agent's chat.
package enum DesktopMainAnswer: Equatable {
    /// Send the words as a message.
    case words(String)
    /// Answer the one choice field of the open form and submit it.
    case choice(form: UUID, field: String, value: String)
    /// Nothing is sent. The app says this, so the user clicks.
    case tell(String)
}

extension DesktopMainWaiting {
    package static let approvalNotice = "Click Allow in the chat to approve that."
    package static let formNotice = "Answer that form in the chat."

    /// What a short spoken answer does, given what the chat waits for.
    package func answer(_ text: String) -> DesktopMainAnswer {
        switch self {
        case .nothing: return .words(text)
        case .approval: return .tell(Self.approvalNotice)
        case .form: return .tell(Self.formNotice)
        case .choice(let form, let field, let options):
            let said = DesktopFastPath.normalize(text)
            if let match = options.first(where: { DesktopFastPath.normalize($0.title) == said || DesktopFastPath.normalize($0.value) == said }) {
                return .choice(form: form, field: field, value: match.value)
            }
            return .tell(Self.formNotice)
        }
    }
}

extension DesktopMainWaiting {
    /// What the chat waits for, from its open approvals and forms. One form with exactly one choice field can be answered by voice.
    package static func from(approvals: Int, forms: [ChatFormInfo]) -> DesktopMainWaiting {
        if approvals > 0 { return .approval }
        guard let form = forms.first else { return .nothing }
        if forms.count == 1, form.form.fields.count == 1, let field = form.form.fields.first, case .single(let options) = field.kind {
            return .choice(form: form.id, field: field.id, options: options.map { DesktopMainOption(value: $0.value, title: $0.title) })
        }
        return .form
    }
}
