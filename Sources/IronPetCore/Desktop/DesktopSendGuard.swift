import Foundation

/// Decides whether an action posts a message to a person, and writes the question that asks first. It is a rule of the code, not
/// something the model has to remember: every way of submitting from a compose field goes through it (Return, Cmd+Return, a send
/// button, a reaction, a click or a drop on either).
///
/// It combines three facts and never an app name alone. The app's kind comes from its bundle id class (`CaptureAppKinds`), from the
/// window title and from the roles in the window. The element's kind comes from its role, its subrole and its label. The label words
/// that count are the ones a compose field or a send control carries (Compose, Message, Reply, Send). A field the rule cannot place
/// is an unknown field, and an unknown field asks.
///
/// Not asked: a search field, an address bar, a terminal, an editor, a form field that names something other than a message, the
/// app's own chat and an assistant's chat, which is not a person.
package enum DesktopSendGuard {
    package enum Move: Equatable {
        /// A plain Return, or Enter, with no modifier that makes a new line.
        case returnKey
        case commandReturn
        /// A mail app's send shortcut (Cmd+Shift+D). Only a mail window asks.
        case mailSend
        case press
        case click
        /// The drop end of a drag, or either end of it.
        case drag
    }

    package enum Kind: String, Equatable {
        case own, aiChat, terminal, editor, mail, chat, page, unknown
    }

    package struct Review: Equatable {
        package var question: String
        /// Why it asks, for the approval's detail line. It holds no message text, so the activity log can keep it.
        package var reason: String
        /// For the Helper log: the focused field's role and class and whether the window held a date field, so a refusal in the calendar
        /// can be told from the tree it saw. It holds no text of the user's.
        package var diagnosis = ""
    }

    static let reason = "it sends a message to a person"

    private enum Control: Equatable {
        case send(hard: Bool)
        case reaction
    }

    private enum Field: Equatable { case compose, form, unknown }

    private enum Class: Equatable {
        case control(Control)
        case field(Field)
        case other
    }

    private enum Draft: Equatable {
        case text(String)
        case empty
        case unknown
    }

    // MARK: The decision

    /// The question to ask before `move` runs, or nil when it sends nothing to a person. `target` is the element the move touches:
    /// the focused element for a key, the pressed or clicked element, the element a drag ends on. `root` is the window as it is now.
    /// `payload` names what a drag carries.
    package static func review(move: Move, app: CaptureApp, ownBundleId: String, windowTitle: String, root: AXNode?, target: AXNode?,
                               payload: String? = nil) -> Review? {
        let kind = kind(app: app, ownBundleId: ownBundleId, windowTitle: windowTitle, root: root, target: target)
        switch kind {
        case .own, .aiChat, .terminal, .editor: return nil
        case .mail, .chat, .page, .unknown: break
        }
        let found = target.map { classify($0, kind: kind) } ?? .other
        let draft = draft(root: root, target: target, kind: kind)
        let asks: Bool
        switch move {
        case .returnKey:
            switch found {
            case .field(.unknown): asks = !(CaptureAppKinds.isCalendar(app.bundleId) && isEventWithoutInvitees(editor(in: root, holding: target)))
            case .field(.compose), .control: asks = true
            case .field(.form): asks = false
            // Nothing placed, or a focus the rule cannot read as a field: it may still send, so it asks. Only a plain control that
            // names nothing about sending is left alone. In the calendar, a focus inside an event editor that has date fields and no
            // invitees saves the event whatever the focus is.
            case .other:
                let calendarEditor = CaptureAppKinds.isCalendar(app.bundleId) && isEventWithoutInvitees(editor(in: root, holding: target))
                asks = !calendarEditor && (target == nil || !quietRoles.contains(target?.role ?? ""))
            }
        case .mailSend:
            asks = kind == .mail
        case .commandReturn:
            // Cmd+Return sends from any field, a form field included. Only a search field and an address bar never send.
            asks = !(target.map(isSearch) ?? false)
        case .press, .click:
            switch found {
            case .control(.send(hard: false)): asks = draft != .empty
            case .control: asks = true
            default: asks = false
            }
        case .drag:
            switch found {
            case .field(.form), .other: asks = false
            case .field, .control: asks = true
            }
        }
        guard asks else { return nil }
        var reaction = false
        var text: String?
        if case .control(.reaction) = found, let target {
            reaction = true
            text = labelText(target)
        } else if move == .drag || move == .returnKey, let payload, !payload.isEmpty {
            text = payload
        } else if case .text(let drafted) = draft {
            text = drafted
        }
        let who = recipient(root: root, target: target, kind: kind, windowTitle: windowTitle, appName: app.name)
        var asked = Review(question: question(text: text, recipient: who, reaction: reaction), reason: reason)
        asked.diagnosis = diagnosis(found: found, target: target, root: editor(in: root, holding: target))
        return asked
    }

    private static func diagnosis(found: Class, target: AXNode?, root: AXNode?) -> String {
        let named: String
        switch found {
        case .control(.send): named = "send control"
        case .control(.reaction): named = "reaction control"
        case .field(.compose): named = "compose field"
        case .field(.form): named = "form field"
        case .field(.unknown): named = "unplaced field"
        case .other: named = "not a field"
        }
        let dates = root.map { nodes($0).contains { $0.role == "DateTimeArea" } } ?? false
        return "field role \(target?.role ?? "none"), class \(named), date field found: \(dates ? "yes" : "no")"
    }

    /// The part of the window that holds `target` and has date fields: the popover, sheet or window of an event editor. The whole root
    /// when the target is unknown or no part around it has date fields.
    static func editor(in root: AXNode?, holding target: AXNode?) -> AXNode? {
        guard let root, let target else { return root }
        func path(_ node: AXNode) -> [AXNode]? {
            if node == target { return [node] }
            for child in node.children { if let found = path(child) { return [node] + found } }
            return nil
        }
        guard let chain = path(root) else { return root }
        return chain.reversed().first { nodes($0).contains { $0.role == "DateTimeArea" } } ?? root
    }

    /// In the system calendar, a window that holds date or time fields and no invitees is an entry, a form: Return in its unnamed title field
    /// saves it and sends nothing. Any invitee, attendee or guest that is listed (other than the empty "add" field) makes it ask again,
    /// and so does a compose or mail field. The Send button and Cmd+Return are not touched by this.
    static func isEventWithoutInvitees(_ root: AXNode?) -> Bool {
        guard let root else { return false }
        let all = nodes(root)
        guard all.contains(where: { $0.role == "DateTimeArea" }) else { return false }
        if all.contains(where: { isInput($0, kind: .unknown) && classify($0, kind: .unknown) == .field(.compose) }) || hasMailFields(all) { return false }
        let invitees = words(#"\b(invitees?|attendees?|guests?|participants?)\b"#)
        let listed = all.contains { node in
            let label = [labelText(node), node.value ?? ""].joined(separator: " ")
            guard matches(invitees, label) else { return false }
            let emptyAdd = isInput(node, kind: .unknown) && (node.value ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            // "Add Invitees", "Edit Attendees" and "No invitees" name the control or the empty list, not a person on it (the recorded popover).
            return !emptyAdd && !matches(words(#"^\W*(add|edit|show|hide|no|none)\b"#), label)
        }
        return !listed
    }

    /// Whether an element with this role and name could be a send control or a reaction, so the caller reads the window only then.
    package static func mayBeControl(role: String, name: String) -> Bool {
        controlRoles.contains(role) && control(name) != nil
    }

    /// Whether this node of a read tree could be a send control or a reaction, so a click on its frame may post a message.
    package static func couldBeControl(_ node: AXNode) -> Bool {
        !node.isSecure && controlRoles.contains(node.role) && control(labelText(node)) != nil
    }

    /// Whether an element with this role is a field, so a confirm action on it may submit what it holds.
    package static func isFieldRole(_ role: String) -> Bool { inputRoles.contains(role) || role == "WebArea" }

    // MARK: The question

    /// The words the user hears or reads. The text and the recipient are named when they are known, and the question says so when
    /// either is not.
    static func question(text: String?, recipient: String?, reaction: Bool) -> String {
        let shown = text.map(clip)
        switch (shown, recipient) {
        case (let shown?, let who?): return reaction ? "Send the reaction \"\(shown)\" to \(who)?" : "Send \"\(shown)\" to \(who)?"
        case (let shown?, nil): return (reaction ? "Send the reaction \"\(shown)\"?" : "Send \"\(shown)\"?") + " I cannot tell who it goes to."
        case (nil, let who?): return "Send a message to \(who)? I cannot read what it says."
        case (nil, nil): return "Send a message? I cannot read what it says or who gets it."
        }
    }

    private static func clip(_ text: String) -> String {
        let one = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > 200 ? String(one.prefix(199)) + "\u{2026}" : one
    }

    /// Whether a `done` right after typing into `target` waits for the edit to be committed (CHANGE55). The field must take text, and not
    /// be a password, a search field, an address bar or a message field. An app that is chat, mail, an assistant's chat, a terminal or
    /// ironpet itself is left alone: its fields commit on their own or are not edits.
    package static func opensEditGuard(app: CaptureApp, ownBundleId: String, windowTitle: String, root: AXNode?, target: AXNode) -> Bool {
        guard !target.isSecure else { return false }
        let editable = inputRoles.contains(target.role) || target.role == "DateTimeArea" || target.subrole?.contains("Search") == true
        guard editable, !isSearch(target), classify(target, kind: .unknown) != .field(.compose) else { return false }
        switch kind(app: app, ownBundleId: ownBundleId, windowTitle: windowTitle, root: root, target: target) {
        case .own, .aiChat, .terminal, .mail, .chat: return false
        default: return true
        }
    }

    // MARK: The app

    static func kind(app: CaptureApp, ownBundleId: String, windowTitle: String, root: AXNode?, target: AXNode?) -> Kind {
        let id = app.bundleId.lowercased()
        if (!ownBundleId.isEmpty && id == ownBundleId.lowercased()) || CaptureAppKinds.isOwn(id) { return .own }
        if CaptureAppKinds.isAIChat(id) { return .aiChat }
        let browser = CaptureAppKinds.isBrowserLike(id)
        let all = root.map(nodes) ?? []
        // Only the page's own address counts. A link to an assistant inside a mail or a chat is not that page.
        if browser, let page = pageURL(root), CaptureAppKinds.isAIChatPage(page) { return .aiChat }
        if CaptureAppKinds.isTerminal(id) { return .terminal }
        if CaptureAppKinds.isEditor(id) { return .editor }
        let label = target.map(labelText) ?? ""
        let hasCompose = all.contains { isInput($0, kind: .unknown) && classify($0, kind: .unknown) == .field(.compose) }
        // A label or a window title is text the page or the other person chose. In a browser, and wherever the window holds a message
        // field, it cannot make the field a terminal or an editor.
        // The window title is not a signal: a chat titled "bash-help" or "ssh" is still a chat.
        if !browser, !hasCompose, !matches(composeWords, label) {
            if matches(terminalLabel, label) { return .terminal }
            if matches(editorLabel, label) { return .editor }
        }
        if browser { return .page }
        if CaptureAppKinds.isMail(id) || hasMailFields(all) { return .mail }
        if hasCompose { return .chat }
        return .unknown
    }

    /// The address of the page a browser window shows: the window's own address, else the first web area's.
    private static func pageURL(_ root: AXNode?) -> String? {
        guard let root else { return nil }
        if let url = root.url { return url }
        return nodes(root).first { $0.role == "WebArea" && $0.url != nil }?.url
    }

    private static func hasMailFields(_ all: [AXNode]) -> Bool {
        let inputs = all.filter { isInput($0, kind: .unknown) }
        return inputs.contains { matches(toWord, labelText($0)) } && inputs.contains { matches(subjectWord, labelText($0)) }
    }

    // MARK: The element

    private static let controlRoles: Set<String> = ["Button", "MenuItem", "Link", "MenuButton", "Group", "Image", "StaticText", "Cell"]
    /// Roles of a focus that does nothing on Return unless its label says send: a plain button, a row, a link.
    private static let quietRoles: Set<String> = ["Button", "CheckBox", "RadioButton", "Link", "Row", "Cell", "Outline", "Table", "List", "MenuItem", "MenuButton"]
    private static let inputRoles: Set<String> = ["TextArea", "TextField", "SearchField", "ComboBox"]

    private static func isInput(_ node: AXNode, kind: Kind) -> Bool {
        if inputRoles.contains(node.role) || node.subrole?.contains("Search") == true { return true }
        return node.role == "WebArea" && kind == .page
    }

    private static func classify(_ node: AXNode, kind: Kind) -> Class {
        if node.isSecure { return .other }
        let label = labelText(node)
        if controlRoles.contains(node.role), let found = control(label) { return .control(found) }
        guard isInput(node, kind: kind) else { return .other }
        // A page's web area is named after the page, so its title says nothing about a message.
        if node.role == "WebArea" { return .field(.unknown) }
        // A search field by role, or by a label that starts with a search word. A message field named "Message #search-help" is a message
        // field, so the compose words are tried before the search words found later in a label.
        if isSearchByRole(node) { return .field(.form) }
        if matches(composeWords, label) { return .field(.compose) }
        if matches(searchWords, label) { return .field(.form) }
        if kind == .mail { return .field(matches(formWords, label) ? .form : .compose) }
        if matches(formWords, label) { return .field(.form) }
        return .field(.unknown)
    }

    /// A search field or an address bar, by its role or by a label that starts with a search word.
    private static func isSearchByRole(_ node: AXNode) -> Bool {
        guard isInput(node, kind: .unknown), node.role != "WebArea" else { return false }
        return node.subrole?.contains("Search") == true || node.role == "SearchField" || matches(searchLead, labelText(node))
    }

    /// Also a label that names searching and nothing about a message.
    private static func isSearch(_ node: AXNode) -> Bool {
        isSearchByRole(node) || (isInput(node, kind: .unknown) && node.role != "WebArea" && matches(searchWords, labelText(node)) && !matches(composeWords, labelText(node)))
    }

    private static func control(_ label: String) -> Control? {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if matches(sendWord, text) || matches(hardNames, text) { return .send(hard: true) }
        if matches(softNames, text) { return .send(hard: false) }
        if matches(reactionNever, text) { return nil }
        if matches(reactionNames, text) || isEmojiOnly(text) { return .reaction }
        return nil
    }

    private static func isEmojiOnly(_ text: String) -> Bool {
        let scalars = text.unicodeScalars.filter { !$0.properties.isWhitespace }
        guard !scalars.isEmpty, scalars.count <= 16 else { return false }
        return scalars.allSatisfy { scalar in
            // A digit, # and * are emoji by property, so only code points above the basic punctuation count.
            (scalar.properties.isEmoji && scalar.value > 0x2000) || scalar.value == 0x200D || scalar.value == 0xFE0F
        } && scalars.contains { $0.properties.isEmoji && $0.value > 0x2000 }
    }

    /// What the app calls the element: its title and its description.
    private static func labelText(_ node: AXNode) -> String {
        [node.title, node.description].compactMap { $0 }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func nodes(_ root: AXNode) -> [AXNode] { [root] + root.children.flatMap(nodes) }

    /// The pre-order list of a tree, the order a live read lists its elements in.
    package static func preorder(_ root: AXNode) -> [AXNode] { nodes(root) }

    // MARK: The draft

    private static func draft(root: AXNode?, target: AXNode?, kind: Kind) -> Draft {
        func text(_ node: AXNode) -> String? { node.isSecure ? nil : node.value }
        func filled(_ node: AXNode) -> Bool { text(node).map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false }
        if let target, isInput(target, kind: kind), filled(target), target.role != "WebArea", let value = text(target) { return .text(value) }
        let inputs = (root.map(nodes) ?? []).filter { isInput($0, kind: kind) && $0.role != "WebArea" && !$0.isSecure && !$0.hidden }
        if let focused = inputs.first(where: { $0.focused && filled($0) }), let value = text(focused) { return .text(value) }
        let writable = inputs.filter { classify($0, kind: kind) != .field(.form) }
        if let one = writable.first(where: filled), let value = text(one) { return .text(value) }
        return writable.contains { text($0) != nil } ? .empty : .unknown
    }

    // MARK: The recipient

    private static func recipient(root: AXNode?, target: AXNode?, kind: Kind, windowTitle: String, appName: String) -> String? {
        var labels: [String] = []
        if let target { labels.append(labelText(target)) }
        let all = root.map(nodes) ?? []
        labels += all.filter { isInput($0, kind: kind) && classify($0, kind: kind) == .field(.compose) }.map(labelText)
        for label in labels { if let who = named(in: label) { return who } }
        if kind == .mail, let who = mailRecipients(all) { return who }
        if kind == .chat, let who = titleName(windowTitle, appName: appName) { return who }
        return nil
    }

    /// "Message #general" or "Reply to Dana" names who the field writes to.
    private static func named(in label: String) -> String? {
        let range = NSRange(label.startIndex..., in: label)
        guard let match = namedField.firstMatch(in: label, range: range), let found = Range(match.range(at: 1), in: label) else { return nil }
        let who = String(label[found]).trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{2026}.\"'"))
        guard !who.isEmpty, who.count <= 60, !matches(notAName, who) else { return nil }
        return who
    }

    private static func mailRecipients(_ all: [AXNode]) -> String? {
        for index in all.indices where matches(toWord, labelText(all[index])) && isInput(all[index], kind: .mail) {
            if let value = all[index].value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return clip(value) }
            let inside = all[index].children.flatMap(nodes).compactMap { $0.value ?? $0.title ?? $0.description }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !inside.isEmpty { return clip(inside.joined(separator: ", ")) }
        }
        return nil
    }

    /// A chat window is usually titled with the person or the channel, maybe followed by the app's name or an unread count.
    private static func titleName(_ title: String, appName: String) -> String? {
        var first = title.components(separatedBy: CharacterSet(charactersIn: "\u{2014}\u{2013}|\u{00B7}")).first ?? title
        if let dash = first.range(of: " - ") { first = String(first[..<dash.lowerBound]) }
        first = first.replacingOccurrences(of: #"^\(\d+\)\s*|\s*\(\d+\)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty, first.count <= 60, first.lowercased() != appName.lowercased(), !matches(genericTitle, first) else { return nil }
        return first
    }

    // MARK: The words

    private static func words(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern, options: .caseInsensitive) }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let composeWords = words(#"\b(compose|message|reply|respond|comment|chat|write|say something|type a|dm|post|new message)\b"#)
    private static let searchLead = words(#"^\W*(search|find|filter|look ?up|go to|address|url|location bar|spotlight)\b"#)
    private static let searchWords = words(#"\b(search|find|filter|address|url|location bar|go to|look ?up|query|spotlight)\b"#)
    private static let formWords = words(#"^\W*(name|first name|last name|full name|email|e-mail|email address|phone|phone number|password|username|user name|city|zip|zip code|postcode|postal code|street|company|title|subject|to|cc|bcc|quantity|amount|date|number|coupon|promo code|rename|tags?|labels?|age|country|state)\W*$"#)
    private static let toWord = words(#"^\W*(to|recipients?)\W*$"#)
    private static let subjectWord = words(#"^\W*subject\W*$"#)
    private static let terminalLabel = words(#"\b(shell|terminal|command line|console)\b"#)
    private static let editorLabel = words(#"\b(source editor|code editor|text editor|editor)\b"#)
    private static let sendWord = words(#"\b(send|sends|sending)\b"#)
    private static let hardNames = words(#"^(post|post comment|post reply|submit|publish|tweet)$"#)
    private static let softNames = words(#"^(reply|reply all|respond|comment|add comment|add reply|share|answer)$"#)
    private static let reactionNames = words(#"\breact(ed)? with\b|\b(thumbs? (up|down)|heart|clap|laugh)\b|^(like|unlike|love|dislike)$"#)
    private static let reactionNever = words(#"\b(add|open|show|more|picker|choose|search|skin tone|recent)\b"#)
    private static let namedField = words(#"^\s*(?:send (?:a )?message to|compose message to|write a message to|message to|write to|reply to|chat with|message|talk to|dm)\s+(?:to\s+)?(.+?)\s*$"#)
    private static let notAName = words(#"^(a|an|the|your|this|new)?\s*(message|reply|comment|chat|note|thread|conversation|friend|send|sending|body|input|text|field|box|area|content|composer|editor|here)\b"#)
    private static let genericTitle = words(#"^(messages?|chats?|inbox|new message|compose|untitled|conversations?|home|direct messages|mail)$"#)
}
