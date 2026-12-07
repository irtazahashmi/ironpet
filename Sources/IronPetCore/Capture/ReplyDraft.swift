import Foundation

/// Why the reply hotkey read nothing. `message` is what shows near the field.
package enum ReplyDraftSkip: Equatable, CustomStringConvertible {
    case noAccess
    case secureField
    case noField
    case denied(CaptureSkip)
    case noWindow
    case noConversation
    case noReplyNeeded
    case cannotRead

    package var message: String {
        switch self {
        case .noAccess: return "Allow Accessibility for ironpet in System Settings to fill fields."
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
        case .noReplyNeeded: return "Nothing to fill in here"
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

    /// The line that starts the current conversation in the text, when other text from the window comes before it.
    package static let currentConversationMarker = "Current conversation (the reply answers the last message here):"

    /// What the window says, top to bottom, with the text of its own input fields left out (a half-written reply is not the conversation).
    /// Live regions, status text, autocomplete lists and navigation landmarks are left out too (`filtered`). When a field has focus, the
    /// smallest ancestor that holds the field and message text is the current conversation and comes last, after the rest of the window
    /// as context. Nil when the window has no text.
    package static func conversation(in read: WindowRead) -> String? {
        let root = filtered(read.root)
        guard let path = conversationPath(in: root) else {
            let lines = Array(messageLines(in: root).reversed().prefix(untilCharacters: maxConversationCharacters).reversed())
            return joined(lines)
        }
        let area = node(at: path, in: root)
        var rest = root
        remove(at: path, from: &rest)
        let current = Array(messageLines(in: area).reversed().prefix(untilCharacters: maxConversationCharacters).reversed())
        let spent = current.reduce(0) { $0 + $1.count + 1 }
        let context = Array(messageLines(in: rest).reversed().prefix(untilCharacters: max(0, maxConversationCharacters - spent), keepOne: false).reversed())
        guard let body = joined(current) else { return joined(context) }
        return context.isEmpty ? body : joined(context)! + "\n\n" + currentConversationMarker + "\n" + body
    }

    private static func joined(_ lines: [String]) -> String? {
        let text = lines.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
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

    /// The text of a tree without the text of its input fields.
    private static func messageLines(in root: AXNode) -> [String] {
        let parsed = CaptureText.read(in: root)
        return withoutInputs(parsed.lines, inputs: parsed.inputs)
    }

    /// The lines without those that came from an input field. Each input line hides one matching line.
    private static func withoutInputs(_ all: [String], inputs: [String]) -> [String] {
        var inputs = inputs
        var lines: [String] = []
        for line in all {
            if let at = inputs.firstIndex(of: line) {
                inputs.remove(at: at)
                continue
            }
            lines.append(line)
        }
        return lines
    }

    private static func conversation(lines all: [String], excluding inputs: [String]) -> String? {
        let lines = withoutInputs(all, inputs: inputs)
        return joined(Array(lines.reversed().prefix(untilCharacters: maxConversationCharacters).reversed()))
    }

    private static let noiseSubroles: Set<String> = [
        "LandmarkNavigation", "LandmarkBanner", "LandmarkComplementary", "ApplicationStatus", "ApplicationAlert", "ApplicationLog",
    ]
    private static let noiseRoles: Set<String> = ["ListBox"]

    /// The same tree with what is not conversation marked hidden: live regions and status text (`aria-live` other than off, the status,
    /// alert and log subroles), autocomplete and suggestion lists, and the navigation, banner and complementary landmarks. Only the
    /// role and attributes decide. The shape stays the same, so an index into the tree still names the same element.
    package static func filtered(_ node: AXNode) -> AXNode {
        // A list next to the focused field, or inside it, is its suggestion popup. Other lists are content.
        var popupParents: Set<[Int]> = []
        if let focus = focusPath(in: node) { popupParents = [focus, Array(focus.dropLast())] }
        return filtered(node, path: [], popupParents: popupParents)
    }

    private static func filtered(_ node: AXNode, path: [Int], popupParents: Set<[Int]>) -> AXNode {
        var copy = node
        if let subrole = node.subrole, noiseSubroles.contains(subrole) { copy.hidden = true }
        else if let live = node.ariaLive?.lowercased(), !live.isEmpty, live != "off" { copy.hidden = true }
        else if noiseRoles.contains(node.role) { copy.hidden = true }
        else if node.role == "List", !path.isEmpty, popupParents.contains(Array(path.dropLast())), !node.focused { copy.hidden = true }
        else if isHintText(node) { copy.hidden = true }
        if !copy.hidden {
            copy.children = node.children.enumerated().map { filtered($1, path: path + [$0], popupParents: popupParents) }
        }
        return copy
    }

    /// Text that has a description and nothing else: a hint for a screen reader, not text on the page. Only text elements count, so the
    /// name of a link or an image is kept.
    private static func isHintText(_ node: AXNode) -> Bool {
        guard node.role == "StaticText" else { return false }
        func blank(_ text: String?) -> Bool { text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }
        return blank(node.value) && blank(node.title) && !blank(node.description)
    }

    /// Whether a collapsed element is a disclosure control, decided by its Accessibility role or subrole alone: a disclosure triangle
    /// (the native control, and what WebKit and Chromium expose for a `summary`), or a details/summary subrole. A collapsed state alone
    /// is not enough, because a web button with `aria-expanded` of false also reports it.
    private static func isDisclosure(_ node: AXNode) -> Bool {
        guard node.role == "DisclosureTriangle" || node.subrole.map(disclosureSubroles.contains) == true else { return false }
        if node.role == "DisclosureTriangle", node.expanded == nil { return node.value == "0" }
        return node.expanded == false
    }

    private static let disclosureSubroles: Set<String> = ["DisclosureTriangle", "Details", "Summary"]

    /// The child indexes from `root` to the current conversation: the smallest ancestor of the focused field that holds message text
    /// besides the field. Nil when no field in the tree has focus or no ancestor has text.
    package static func conversationPath(in root: AXNode) -> [Int]? {
        guard var path = focusPath(in: root) else { return nil }
        while !path.isEmpty {
            path.removeLast()
            if !messageLines(in: node(at: path, in: root)).isEmpty { return path }
        }
        return nil
    }

    /// The text just before the focused field in the window: the last line of the nearest earlier sibling that has text, looking at the
    /// field's siblings first and then at those of each ancestor. It is usually the field's visible label or the heading above it. Nil when
    /// no field has focus or nothing before it has text.
    package static func nearbyText(in root: AXNode) -> String? {
        let tree = filtered(root)
        guard let path = focusPath(in: tree) else { return nil }
        var upper = path
        while let index = upper.last {
            upper.removeLast()
            let parent = node(at: upper, in: tree)
            for earlier in parent.children[..<index].reversed() {
                if let line = messageLines(in: earlier).last?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty { return line }
            }
        }
        return nil
    }

    private static func focusPath(in node: AXNode) -> [Int]? {
        if node.focused, !node.hidden { return [] }
        if node.hidden { return nil }
        for (index, child) in node.children.enumerated() { if let rest = focusPath(in: child) { return [index] + rest } }
        return nil
    }

    private static func node(at path: [Int], in root: AXNode) -> AXNode {
        path.reduce(root) { $0.children[$1] }
    }

    private static func remove(at path: [Int], from root: inout AXNode) {
        guard let first = path.first else { root.children = []; root.hidden = true; return }
        var rest = root.children[first]
        remove(at: Array(path.dropFirst()), from: &rest)
        root.children[first] = rest
    }

    /// Elements inside the current conversation that are collapsed and can be opened, as indexes into the pre-order walk of the whole
    /// tree (the order `AXCaptureSource` keeps its elements in). An element counts only when its role or subrole marks it as a
    /// disclosure and the tree says it is collapsed (see `isDisclosure`). Nothing else is ever listed, so nothing else is touched.
    package static func expandCandidates(in root: AXNode) -> [Int] {
        let tree = filtered(root)
        guard let path = conversationPath(in: tree) else { return [] }
        var found: [Int] = []
        var index = 0
        func walk(_ node: AXNode, inArea: Bool, onPath: [Int]?) {
            let here = index
            index += 1
            if inArea, !node.hidden, isDisclosure(node) { found.append(here) }
            if node.hidden {
                // The element list holds the children of a node `filtered` hid, so they take up indexes too.
                func skip(_ hidden: AXNode) { for child in hidden.children { index += 1; skip(child) } }
                skip(node)
                return
            }
            for (child, element) in node.children.enumerated() {
                let next: [Int]? = onPath.flatMap { $0.first == child ? Array($0.dropFirst()) : nil }
                walk(element, inArea: inArea || next?.isEmpty == true, onPath: next)
            }
        }
        walk(tree, inArea: path.isEmpty, onPath: path)
        return found
    }

    /// The answer the prompt asks for when there is nothing sensible to put in the field, such as no message to answer. The controller writes nothing for it.
    package static let noReplyMarker = "NO_REPLY"

    /// Whether the agent said there is nothing to answer.
    package static func isNoReply(_ answer: String) -> Bool {
        cleaned(answer).trimmingCharacters(in: CharacterSet(charactersIn: ". ")).uppercased() == noReplyMarker
    }

    /// What the hotkey does with the focused field, decided from its text and selection.
    package enum Mode: Equatable, Sendable {
        /// The field is empty: write the reply to the conversation.
        case reply
        /// The field holds text and nothing is selected: the text is an instruction, and the reply replaces the whole field.
        case instruction(String)
        /// Part of the field is selected: rewrite that part in the user's voice. The rest of the field is context.
        case rewrite(selection: String, field: String)

        package var isRewrite: Bool {
            if case .rewrite = self { return true }
            return false
        }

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
    /// `ReplyVoice.block`: the user's writing rules for this app or website and for all apps, and their own sent messages.
    package static func prompt(conversation: String, appName: String, windowTitle: String?, context: String, mode: Mode = .reply, petName: String,
                               tone: String = "", voice: String = "", kind: ReplyKind = .other, field: FieldDescription? = nil,
                               userNames: [String] = [], userAddresses: [String] = []) -> String {
        let fills = kind == .other && !mode.isRewrite
        let short = field?.isShort == true
        // The user's own messages are marked wherever the prompt says who is who.
        let writesAsUser = kind != .document && !(fills && short)
        let authored = writesAsUser ? ConversationAuthors.read(conversation, userNames: userNames, userAddresses: userAddresses) : nil
        let conversation = authored?.text ?? conversation
        let followUp = mode == .reply && authored?.lastAuthor == .user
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
            } else if fills {
                parts.append("""
                    You are \(petName), filling in the field that has keyboard focus for the user. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                    Write what the user would type into this field, given the field and what is on the screen. If the field is the message box of a conversation, write the message the user would send next.
                    """)
            } else if followUp {
                parts.append("""
                    You are \(petName), writing for the user to send. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                    The last message in it is the user's own. Write a short follow-up from the user, or answer exactly \(noReplyMarker) when no follow-up fits.
                    """)
            } else {
                parts.append("""
                    You are \(petName), writing a reply for the user to send. The text below is what is on the user's screen in \(sourceLabel(appName, windowTitle)). \
                    Write the reply the user would send to the last message in it.
                    """)
            }
        }
        // A short field (search box, single value) is no conversation. Every other draft, including the message box of an app
        // the kind table does not name, is written as the user.
        if kind != .document, !(fills && short) {
            parts.append(identityBlock(userNames: userNames, addresses: userAddresses, mode: mode, marked: authored?.marksUser == true))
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
                - Write in the same language as the conversation or page. If it is in German, the text is in German.
                - Write in the user's own voice. Match their tone and length from the earlier messages they wrote, when you can tell which those are.
                \(fills ? "- Use the page only to decide what belongs in this field. Do not summarise it.\n" : "- Answer only the last message that needs an answer. Do not summarise the conversation.\n- If the text has a \"Current conversation\" section, answer the last message in it. The text before that section is background from the same window.\n")\
                \(mode == .reply ? (fills ? "- If there is nothing sensible to put in this field, answer with exactly \(noReplyMarker) and nothing else. Never explain why in the field.\n" : "- If the last message needs no reply, such as an automated notification, or there is nothing sensible to put in this field, answer with exactly \(noReplyMarker) and nothing else. Never explain why in the field.\n") : "")\
                \(short ? "- This field takes one short line, like a search query or a single value. Write one line, with no greeting, no sign-off and no line break.\n" : "")\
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
        if let field {
            parts.append("The focused field, as Accessibility describes it:\n<focused-field>\n\(field.lines.joined(separator: "\n"))\n</focused-field>")
        }
        switch mode {
        case .reply:
            break
        case .instruction(let text):
            parts.append("The user typed this in the field as an instruction for what to write. Write what it asks for. Do not repeat the instruction:\n<instruction>\n\(text)\n</instruction>")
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
        parts.append("\(fills ? "What is on the screen" : "The conversation"):\n<conversation>\n\(conversation)\n</conversation>")
        return parts.joined(separator: "\n\n")
    }

    /// Line starts that the agent CLI adds after a turn: hook notices ("Notice: Stop says: ...", "Hook ... says: ...") and status lines.
    /// Matched case-insensitively at the start of a line, and only in the trailing part of the answer.
    private static let cliLinePrefixes = ["hook:", "hooks:", "stop says:", "[hook]", "[notice]", "[status]"]

    /// The answer without what the agent CLI printed after the turn. The cut starts at the first line that begins like a notice or
    /// status line and drops the rest, but only when every line from there to the end is such a line, a blank line or an indented
    /// continuation. A line in the middle of a longer draft that merely starts with such a word stays.
    package static func withoutCLIOutput(_ answer: String) -> String {
        let lines = answer.components(separatedBy: "\n")
        func isCLILine(_ line: String) -> Bool {
            let lower = line.trimmingCharacters(in: .whitespaces).lowercased()
            // "Notice:" alone starts real sentences. A hook notice names the hook and says: "Notice: Stop says: ...".
            if lower.hasPrefix("notice:") { return lower.contains(" says:") }
            return cliLinePrefixes.contains { lower.hasPrefix($0) }
        }
        guard let first = lines.firstIndex(where: isCLILine) else { return answer }
        // Everything from the first notice line on must be notices, blank lines or indented continuations of a notice.
        var index = first
        while index < lines.count {
            let line = lines[index]
            let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
            let continuation = line.hasPrefix(" ") || line.hasPrefix("\t")
            if !(blank || continuation || isCLILine(line)) { return answer }
            index += 1
        }
        return lines[..<first].joined(separator: "\n")
    }

    /// The names the prompt gives for the user: the name on the user's memory page first, then the Mac account's full name, the display
    /// names from `replyDraft.myNames` and the page's aliases, without blanks or repeats (compared without case).
    package static func userNames(fullName: String, configured: [String], identity: UserIdentity = UserIdentity()) -> [String] {
        var seen: Set<String> = []
        return ([identity.name ?? "", fullName] + configured + identity.aliases).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Who is who in the conversation. The draft is always written as the user: messages by the user's own names and addresses are the
    /// user's, and when the last message is the user's own, the draft is a follow-up from the user or `NO_REPLY`, never an answer as the
    /// other person. The line naming the user is left out when no name or address is known.
    private static func identityBlock(userNames: [String], addresses: [String], mode: Mode, marked: Bool) -> String {
        let names = userNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let addresses = addresses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var text = "Who is who:\n"
        if names.isEmpty && addresses.isEmpty {
            text += "- The user is the person who sends this reply.\n"
        } else {
            var line: [String] = []
            if let first = names.first { line.append("The user is \(first).") }
            if !names.isEmpty { line.append("In chat apps they appear as: \(names.joined(separator: ", ")).") }
            if !addresses.isEmpty { line.append("\(names.isEmpty ? "The user's" : "Their") email addresses: \(addresses.joined(separator: ", ")).") }
            text += "- \(line.joined(separator: " "))\n"
            let own = names.map { "\"\($0)\"" } + addresses
            text += "- Messages from \(own.joined(separator: ", ")) are the user's own. They are one person: the user.\n"
        }
        text += "- The notes about the user below may give other names they use. They are the same person.\n"
        text += "- Messages from the user are the user's own. Everyone else in the conversation is another person.\n"
        if marked { text += "- Lines that start with \(ConversationAuthors.userMark) are messages the user wrote. Lines without the mark are by other people.\n" }
        text += "- You always write as the user, never as another person in the conversation."
        if mode == .reply {
            text += "\n- If the last message is the user's own, do not answer it. Write a short, natural follow-up from the user, or answer exactly \(noReplyMarker) when no follow-up fits."
        }
        return text
    }

    /// The agent's answer as the text to insert: without a code fence, a label in front or quotes around it.
    /// `short` is for a search field or a single-line field: the answer shrinks to one line, without lines that read as a greeting or a
    /// sign-off (they end in a comma or an exclamation mark, which a query or a value does not).
    package static func cleaned(_ answer: String, short: Bool = false) -> String {
        var text = withoutCLIOutput(answer).trimmingCharacters(in: .whitespacesAndNewlines)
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
        if short {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let body = lines.filter { !($0.hasSuffix(",") || $0.hasSuffix("!")) }
            text = body.first ?? lines.first ?? ""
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

extension Sequence where Element == String {
    /// The leading elements while their total length, one extra per element for the line break, stays within `limit`. The first element
    /// is kept even when it alone is longer, unless `keepOne` is false.
    fileprivate func prefix(untilCharacters limit: Int, keepOne: Bool = true) -> [String] {
        var kept: [String] = []
        var size = 0
        for line in self {
            size += line.count + 1
            if size > limit, !(keepOne && kept.isEmpty) { break }
            kept.append(line)
        }
        return kept
    }
}

/// An element that can be opened and closed again, as a disclosure control can.
package protocol Expandable {
    /// Opens it. True when it was opened by this call.
    func expand() -> Bool
    func collapse()
}

/// Opens collapsed messages and quoted text while the window is read, then closes exactly what it opened.
package enum ThreadExpansion {
    package static let maxElements = 20
    package static let maxSeconds: TimeInterval = 1.0
    /// How long the app gets to show the text after something opened.
    package static let settleSeconds: TimeInterval = 0.2

    /// Opens up to `maxElements` of `items` within `maxSeconds`, runs `read`, and closes the ones that opened, last first. The closing
    /// runs whatever `read` does, so the window is left as it was found.
    package static func withExpanded<T>(_ items: [any Expandable], now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                        settle: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }, read: () -> T) -> T {
        let start = now()
        var opened: [any Expandable] = []
        defer { for item in opened.reversed() { item.collapse() } }
        for item in items.prefix(maxElements) {
            if now() - start > maxSeconds { break }
            if item.expand() { opened.append(item) }
        }
        if !opened.isEmpty { settle(settleSeconds) }
        return read()
    }
}
