import Foundation

/// Why the reply hotkey read nothing. `message` is what shows near the field.
package enum ReplyDraftSkip: Equatable, CustomStringConvertible {
    case noAccess
    case secureField
    case noField
    case denied(CaptureSkip)
    case noWindow
    case noConversation
    case cannotRead

    package var message: String {
        switch self {
        case .noAccess: return "Allow Accessibility for ironpet in System Settings to draft replies."
        case .secureField: return "A password field has focus, so ironpet did not read this window."
        case .noField: return "No text field has focus, so there is nowhere to write."
        case .denied(.paused): return "Screen capture is paused, so ironpet did not read this window."
        case .denied(.locked): return "The screen is locked, so ironpet did not read this window."
        case .denied(.privateWindow): return "This is a private browser window, so ironpet did not read it."
        case .denied(.deniedApp(let app)): return "\(app) is on the deny list, so ironpet did not read it."
        case .denied(.deniedHost(let host)): return "\(host) is on the deny list, so ironpet did not read it."
        case .denied: return "ironpet may not read this window."
        case .noWindow: return "There is no window to read."
        case .noConversation: return "ironpet found no text to answer in this window."
        case .cannotRead: return "ironpet cannot read this window. Allow Screen Recording for ironpet in System Settings."
        }
    }

    package var description: String { message }
}

/// The privacy decision and the prompt for one reply draft. The read is on demand and nothing here stores it.
package enum ReplyDraft {
    /// The checks that run before any element of the window is read: the focused field and the app. `CaptureFloor` and the user's
    /// deny list apply exactly as they do for the background capture. The master capture switch does not, because the user asked
    /// for this read.
    package static func checkBeforeReading(app: CaptureApp, focusIsSecure: Bool, privacy: CapturePrivacy, now: Date = Date()) -> ReplyDraftSkip? {
        if focusIsSecure { return .secureField }
        if let skip = privacy.checkApp(app, now: now) { return .denied(skip) }
        return nil
    }

    /// The checks that need the window: a private browser window and a denied address. Browsers fail closed on missing or non-web
    /// addresses; non-browser apps (such as Electron editors) often expose internal `file://` or `about:` web areas, so only a denied
    /// web host blocks them here (nothing is stored).
    package static func checkAfterReading(_ read: WindowRead, privacy: CapturePrivacy, now: Date = Date()) -> ReplyDraftSkip? {
        if CaptureFloor.isBrowser(read.app.bundleId) {
            return privacy.check(read, now: now).map(ReplyDraftSkip.denied)
        }
        if let skip = privacy.checkApp(read.app, now: now) { return .denied(skip) }
        if privacy.isPrivateWindow(app: read.app, title: read.title) { return .denied(.privateWindow) }
        if let raw = read.url,
           let components = URLComponents(string: raw),
           let scheme = components.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = components.host, !host.isEmpty,
           CaptureFloor.deniesHost(host) {
            return .denied(.deniedHost(host.lowercased()))
        }
        return nil
    }

    /// Most characters of the conversation that reach the agent. The newest lines are kept, because the reply answers the last message.
    package static let maxConversationCharacters = 12_000

    /// What the window says, top to bottom, with the text of its own input fields left out (a half-written reply is not the conversation).
    /// Nil when the window has no text.
    package static func conversation(in read: WindowRead) -> String? {
        let parsed = CaptureText.read(in: read.root)
        return conversation(lines: parsed.lines, excluding: parsed.inputs)
    }

    /// Where the conversation of a draft came from. Logged for every draft.
    package enum ConversationSource: String, Equatable, Sendable {
        case accessibility
        case ocr
    }

    /// Fewest characters of conversation that count as "Accessibility read the messages". Below it the window shows only controls (title,
    /// buttons, a sidebar), and the controller reads a screenshot instead.
    package static let minimumConversationCharacters = 300

    /// Whether `conversation` is too short to hold messages.
    package static func isThin(_ conversation: String?) -> Bool {
        (conversation?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0) < minimumConversationCharacters
    }

    /// The conversation from the lines of a screenshot, with secrets redacted as the capture does and the text of the input field left out.
    /// Nil when nothing is left.
    package static func conversation(fromOCR lines: [String], excluding fieldTexts: [String]) -> String? {
        let redacted = lines.map { CaptureRedactor.redact($0).text }
        let fields = fieldTexts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return conversation(lines: redacted, excluding: fields)
    }

    private static func conversation(lines all: [String], excluding inputs: [String]) -> String? {
        var inputs = inputs
        var lines: [String] = []
        for line in all {
            if let at = inputs.firstIndex(of: line) {
                inputs.remove(at: at)
                continue
            }
            lines.append(line)
        }
        var kept: [String] = []
        var size = 0
        for line in lines.reversed() {
            size += line.count + 1
            if size > maxConversationCharacters, !kept.isEmpty { break }
            kept.append(line)
        }
        let text = kept.reversed().joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// The answer the prompt asks for when the conversation holds no message to answer. The controller writes nothing for it.
    package static let noReplyMarker = "NO_REPLY"

    /// Whether the agent said there is nothing to answer.
    package static func isNoReply(_ answer: String) -> Bool {
        cleaned(answer) == noReplyMarker
    }

    /// What the hotkey does with the focused field, decided from its text and selection.
    package enum Mode: Equatable, Sendable {
        /// The field is empty: write the reply to the conversation.
        case reply
        /// The field holds text and nothing is selected: the text is an instruction, and the reply replaces the whole field.
        case instruction(String)
        /// Part of the field is selected: rewrite that part in the user's voice. The rest of the field is context.
        case rewrite(selection: String, field: String)

        /// Whether the result replaces the selection (true) or the whole field (false).
        package var replacesSelection: Bool {
            if case .rewrite = self { return true }
            return false
        }
    }

    /// Picks the mode. A field that is nil, empty or only whitespace counts as empty. A selection of only whitespace counts as none.
    package static func mode(fieldText: String?, selection: String?) -> Mode {
        let field = fieldText ?? ""
        if let selection, !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .rewrite(selection: selection, field: field) }
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .reply : .instruction(trimmed)
    }

    /// The prompt for the agent. `context` is what ironpet knows about the user and the people in the conversation, already limited.
    /// `tone` is the text of the kind's tone prompt (Settings → Prompts), written for this kind of conversation. `voice` is
    /// `ReplyVoice.block`: the user's own sent messages and their style profile.
    package static func prompt(conversation: String, appName: String, windowTitle: String?, context: String, mode: Mode = .reply, petName: String,
                               tone: String = "", voice: String = "", kind: ReplyKind = .other) -> String {
        var parts: [String] = []
        switch mode {
        case .rewrite where kind == .document:
            parts.append("""
                You are \(petName), writing text for the user in a document. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                Rewrite only the selected part, so it reads as the user would write it in this document. Do not answer a message.
                """)
        case .rewrite:
            parts.append("""
                You are \(petName), rewriting part of a message the user is writing. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                Rewrite only the selected part, so it reads as the user would write it in this conversation.
                """)
        case .reply, .instruction:
            if kind == .document {
                parts.append("""
                    You are \(petName), writing text for the user in a document. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                    Rewrite the text the user selected, or continue the text where they stopped, or write what the user's instruction asks for. Do not answer a message.
                    """)
            } else {
                parts.append("""
                    You are \(petName), writing a reply for the user to send. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                    Write the reply the user would send to the last message in it.
                    """)
            }
        }
        if kind == .document {
            parts.append("""
                Rules:
                - Write in the same language as the document.
                - Write in the user's own voice and keep the style of the surrounding text.
                - Answer with the text for the field only. No quotes, no explanation, no markdown fences.
                - You cannot change anything. Do not offer to, and do not use tools.
                """)
        } else {
            parts.append("""
                Rules:
                - Write in the same language as the conversation. If it is in German, the reply is in German.
                - Write in the user's own voice. Match their tone and length from the earlier messages they wrote, when you can tell which those are.
                - Answer only the last message that needs an answer. Do not summarise the conversation.
                \(mode == .reply ? "- If the text holds no message from another person to answer, answer with exactly \(noReplyMarker) and nothing else.\n" : "")\
                - Answer with the text to put in the field only. No quotes, no greeting you were not asked for, no explanation, no markdown fences.
                - You cannot send anything. Do not offer to, and do not use tools.
                """)
        }
        let trimmedTone = tone.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTone.isEmpty { parts.append("How to write this reply:\n\(trimmedTone)") }
        let trimmedContext = context.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedContext.isEmpty { parts.append("What you know about the user and the people in this conversation:\n\(trimmedContext)") }
        let trimmedVoice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVoice.isEmpty { parts.append(trimmedVoice) }
        switch mode {
        case .reply:
            break
        case .instruction(let text):
            parts.append("The user typed this in the message field as an instruction for the reply. Write the reply it asks for. Do not repeat the instruction:\n<instruction>\n\(text)\n</instruction>")
        case .rewrite(let selection, let field):
            parts.append("""
                The message field holds this text. Use it as context and do not repeat it:
                <field>
                \(field)
                </field>

                Rewrite only this selected part of it. Answer with the replacement for the selection and nothing else:
                <selection>
                \(selection)
                </selection>
                """)
        }
        parts.append("The conversation:\n<conversation>\n\(conversation)\n</conversation>")
        return parts.joined(separator: "\n\n")
    }

    /// The agent's answer as the text to insert: without a code fence, a label in front or quotes around it.
    package static func cleaned(_ answer: String) -> String {
        var text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            lines.removeFirst()
            if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
            text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for label in ["Draft reply:", "Reply:", "Draft:"] where text.lowercased().hasPrefix(label.lowercased()) {
            text = String(text.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        for (open, close) in [("\"", "\""), ("“", "”")] where text.count > 1 && text.hasPrefix(open) && text.hasSuffix(close) {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return text
    }

    /// Names that come up more than once in a conversation: capitalised words of three letters or more, most frequent first. They are
    /// what the screen history is searched for. The first word of a line counts only when it stands alone or ends in a colon, as an
    /// author label does, because any word can start a sentence.
    package static func names(in conversation: String, limit: Int = 3) -> [String] {
        var counts: [String: Int] = [:]
        func isName(_ word: String) -> Bool { word.count >= 3 && word.first?.isUppercase == true && word.dropFirst().allSatisfy(\.isLowercase) }
        for line in conversation.split(whereSeparator: \.isNewline) {
            let words = line.split { !$0.isLetter }.map(String.init)
            guard let first = words.first else { continue }
            let label = words.count == 1 || line.drop { !$0.isLetter }.dropFirst(first.count).first == ":"
            for (index, word) in words.enumerated() where (index > 0 || label) && isName(word) { counts[word, default: 0] += 1 }
        }
        return counts.filter { $0.value >= 2 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(limit).map(\.key)
    }

    /// The part of the prompt about the user: what memory says about them and the people named, their open tasks that name someone in
    /// the conversation, and recent screen text about the same names. Empty parts are left out.
    package static func contextBlock(me: String, people: String, tasks: [String], screen: [String]) -> String {
        var parts: [String] = []
        func add(_ title: String, _ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append("\(title):\n\(trimmed)") }
        }
        add("About the user", me)
        add("About the people and topics named", people)
        add("The user's open tasks about them", tasks.map { "- \($0)" }.joined(separator: "\n"))
        add("Recent screen text about them", screen.map { "- \($0)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }

    private static func sourceLabel(_ appName: String, _ title: String?) -> String {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return appName }
        return "\(appName) (\(title))"
    }
}
