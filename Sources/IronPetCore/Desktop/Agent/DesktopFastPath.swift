import Foundation
import IronPetKit

/// The direction and time of the last fast-path scroll that worked, so "a bit more" can repeat it. `DesktopAgent` holds one and clears it
/// at every other action, at the start of a model turn, at a stop and at Esc.
package struct DesktopFastPathMemory: Equatable {
    package var direction: String
    package var at: Date

    package init(direction: String, at: Date) {
        self.direction = direction
        self.at = at
    }

    /// How long after a scroll "more" still repeats it.
    package static let window: TimeInterval = 15
}

/// Phrases that run without a model call. `parse` returns nil when the phrase needs the model.
package struct DesktopFastPath {
    /// Whether an app with this name is installed or running, for "open the browser".
    package var appExists: (String) -> Bool

    /// Another app's name starts with this one and is longer. A finished-looking "open mail" may be on the way to "open mail client".
    package var appNameContinues: (String) -> Bool = { _ in false }

    /// Whether the user's filler-word setting is on, for the text of "type ...". The text is typed as transcribed, after this cleanup.
    package var removesFillers: () -> Bool = { true }

    package init(appExists: @escaping (String) -> Bool = { _ in false }) { self.appExists = appExists }

    package static let again: Set<String> = ["again", "do it again", "repeat", "repeat that", "one more time", "once more"]

    /// Lowercase, without punctuation or politeness words.
    package static func normalize(_ text: String) -> String {
        let kept = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "+" ? Character($0) : " " }
        var out = String(kept).split(separator: " ").joined(separator: " ")
        while out.hasSuffix(".") { out.removeLast() }
        for filler in ["please ", "can you ", "could you ", "hey ironpet ", "ironpet "] where out.hasPrefix(filler) { out.removeFirst(filler.count) }
        if out.hasSuffix(" please") { out.removeLast(7) }
        return out.trimmingCharacters(in: .whitespaces)
    }

    package static func isAgain(_ text: String) -> Bool { again.contains(normalize(text)) }

    /// The phrases that repeat the last fast-path scroll. They work only through `DesktopFastPathMemory`.
    package static let more: Set<String> = ["more", "a bit more", "a little more", "scroll a little more"]

    /// The calls for `transcript`, or nil, for callers that only ask whether it is a command. `last` is what "again" repeats.
    package func parse(_ transcript: String, last: [DesktopToolCall] = []) -> [DesktopToolCall]? {
        parse(transcript, last: last, memory: nil, now: Date())
    }

    /// The calls for `transcript`, or nil. `last` is what "again" repeats, `memory` what "more" repeats within 15 seconds of `now`.
    package func parse(_ transcript: String, last: [DesktopToolCall], memory: DesktopFastPathMemory?, now: Date) -> [DesktopToolCall]? {
        if let text = typedText(transcript) {
            return [DesktopToolCall(name: "type_text", args: ["text": text])]
        }
        let text = Self.normalize(transcript)
        if text.isEmpty { return nil }
        if Self.more.contains(text) {
            guard let memory, now.timeIntervalSince(memory.at) >= 0, now.timeIntervalSince(memory.at) < DesktopFastPathMemory.window else { return nil }
            return [DesktopToolCall(name: "scroll", args: ["direction": memory.direction, "amount": 0.4])]
        }
        if Self.again.contains(text) { return last.isEmpty ? nil : last }
        let scroll: [String: (String, Double)] = [
            "scroll down": ("down", 1), "scroll up": ("up", 1), "page down": ("down", 1), "page up": ("up", 1),
            "scroll down a bit": ("down", 0.4), "scroll up a bit": ("up", 0.4), "scroll down more": ("down", 2),
            "scroll down a lot": ("down", 3), "scroll up a lot": ("up", 3), "scroll left": ("left", 1), "scroll right": ("right", 1),
            "down": ("down", 1), "up": ("up", 1),
        ]
        if let (direction, amount) = scroll[text] { return [DesktopToolCall(name: "scroll", args: ["direction": direction, "amount": amount])] }
        if ["scroll to the top", "go to the top", "top"].contains(text) { return [Self.key("cmd+up")] }
        if ["scroll to the bottom", "go to the bottom", "bottom"].contains(text) { return [Self.key("cmd+down")] }
        if Self.isAppSwitcher(text) { return [DesktopToolCall(name: "system_key", args: ["name": "app_switcher"])] }
        let keys: [String: String] = [
            "next tab": "ctrl+tab", "previous tab": "ctrl+shift+tab", "prev tab": "ctrl+shift+tab", "last tab": "ctrl+shift+tab",
            "new tab": "cmd+t", "open a new tab": "cmd+t", "open new tab": "cmd+t", "close tab": "cmd+w", "close this tab": "cmd+w",
            "go back": "cmd+[", "back": "cmd+[", "go forward": "cmd+]", "forward": "cmd+]",
            "reload": "cmd+r", "refresh": "cmd+r", "reload the page": "cmd+r", "new window": "cmd+n",
            "undo": "cmd+z", "redo": "cmd+shift+z", "copy": "cmd+c", "paste": "cmd+v", "select all": "cmd+a",
            "escape": "esc", "zoom in": "cmd+=", "zoom out": "cmd+-",
        ]
        if let combo = keys[text] { return [Self.key(combo)] }
        if text.hasPrefix("press ") || text.hasPrefix("hit ") {
            let rest = String(text.drop(while: { $0 != " " }).dropFirst())
            if let combo = Self.spokenCombo(rest) { return [Self.key(combo)] }
        }
        for prefix in ["open ", "launch ", "switch to ", "go to "] where text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            if rest.contains(" and ") || rest.contains(" then ") { return nil }
            if Self.looksLikeDomain(rest) {
                let address = rest.replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " ", with: "")
                return [DesktopToolCall(name: "open_url", args: ["url": address])]
            }
            if prefix == "open ", let folder = Self.folderName(rest) { return [DesktopToolCall(name: "open_folder", args: ["name": folder])] }
            if prefix != "go to ", appExists(rest) { return [DesktopToolCall(name: "open_app", args: ["name": rest])] }
        }
        return nil
    }

    /// The three folders that need no "folder" word: "open downloads", "open my documents". Any other name needs "folder" after it.
    private static let plainFolders = ["downloads": "Downloads", "documents": "Documents", "desktop": "Desktop"]

    /// The folder name in "my downloads", "the documents folder" or "projects folder", or nil when `rest` names no folder.
    /// Whether the folder exists is for `DesktopHomeFolders` to decide.
    static func folderName(_ rest: String) -> String? {
        var words = rest.split(separator: " ").map(String.init)
        var hasFolderWord = false
        if words.last == "folder" { words.removeLast(); hasFolderWord = true }
        if let first = words.first, first == "my" || first == "the" { words.removeFirst() }
        guard !words.isEmpty, words.count <= 4 else { return nil }
        let name = words.joined(separator: " ")
        if let plain = plainFolders[name] { return plain }
        return hasFolderWord ? name : nil
    }

    /// Whether the sentence starts with "type" and a text, before any cleanup. The text itself comes from `typedText`.
    package static func isTypeCommand(_ transcript: String) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("type"), let next = trimmed.dropFirst(4).first else { return false }
        return next == " " || next == ":"
    }

    /// The text of "type <text>": the transcript after the user's filler setting, with the word "type" and the space or colon after it
    /// removed and nothing else changed. Nil without text, and for a sentence that sends, deletes, pays or names a password.
    package func typedText(_ transcript: String) -> String? {
        guard Self.isTypeCommand(transcript) else { return nil }
        let cleaned = SpeechCleanup.clean(text: transcript, samples: [], removeFillers: removesFillers()).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.lowercased().hasPrefix("type") else { return nil }
        var rest = Substring(cleaned.dropFirst(4))
        guard let first = rest.first, first == " " || first == ":" else { return nil }
        rest = rest.drop(while: { $0 == ":" || $0 == " " })
        let text = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
        guard TranscriptCleanup.hasWords(text), DesktopConfirmation.riskyWord(in: text) == nil, !text.lowercased().contains("password") else { return nil }
        // "type hello in the name field" names where to type. The fast path types into whatever has focus, so it would type the whole
        // sentence. The model finds the field and types only the text.
        if text.range(of: Self.namesAField, options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        return text
    }

    /// A trailing "in the name field", "into my search box" or "in a text area".
    private static let namesAField = #"\b(in|into)\s+(the|my|this|that|a|an)\s+(\w+\s+){0,3}(field|box|bar|input|area)\s*[.!?]?$"#

    private static let appSwitcherPhrases: Set<String> = [
        "switch apps", "switch app", "switch windows", "switch the windows", "app switcher", "the app switcher",
    ]
    /// The transcript hears "command" as "comment" and "tab" as "tap".
    private static let appSwitcherTokens = [
        "command tab", "cmd tab", "comment tab", "comment app", "command app", "command tap", "comment tap",
    ]

    /// "command tab" and its misheard forms, alone or after switch, press, hit or do. "open the comment app" is not one.
    package static func isAppSwitcher(_ text: String) -> Bool {
        if appSwitcherPhrases.contains(text) { return true }
        for token in appSwitcherTokens where text.contains(token) {
            if text == token { return true }
            if ["switch", "press", "hit", "do"].contains(where: { text.hasPrefix($0 + " ") }) { return true }
        }
        return false
    }

    private static func key(_ combo: String) -> DesktopToolCall { DesktopToolCall(name: "key", args: ["combo": combo]) }

    package static func looksLikeDomain(_ text: String) -> Bool {
        let compact = text.replacingOccurrences(of: " dot ", with: ".").replacingOccurrences(of: " ", with: "")
        return compact.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)*\.(com|org|net|io|dev|app|co|uk|de|rs|ai|edu|gov)(/.*)?$"#, options: .regularExpression) != nil
    }

    /// "command t" becomes "cmd+t", "control shift tab" becomes "ctrl+shift+tab".
    package static func spokenCombo(_ text: String) -> String? {
        let words = text.replacingOccurrences(of: "+", with: " ").split(separator: " ").map(String.init)
        var modifiers: [String] = []
        var key: String?
        let names = ["command": "cmd", "cmd": "cmd", "control": "ctrl", "ctrl": "ctrl", "option": "opt", "alt": "opt",
                     "shift": "shift", "enter": "return", "return": "return", "escape": "esc", "esc": "esc",
                     "space": "space", "tab": "tab", "delete": "delete", "backspace": "delete",
                     "up": "up", "down": "down", "left": "left", "right": "right"]
        for word in words {
            if let name = names[word], ["cmd", "ctrl", "opt", "shift"].contains(name) { modifiers.append(name); continue }
            if let name = names[word] { key = name; continue }
            if word.count == 1 { key = word; continue }
            if word == "and" || word == "plus" || word == "key" { continue }
            return nil
        }
        guard let key else { return nil }
        let combo = (modifiers + [key]).joined(separator: "+")
        if case .success = DesktopKeys.parse(combo) { return combo }
        return nil
    }
}
