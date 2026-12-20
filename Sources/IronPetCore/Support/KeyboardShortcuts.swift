import Foundation

/// Where a shortcut works. Two shortcuts conflict only when their scopes overlap and they use the same keys.
package enum ShortcutScope: String, CaseIterable, Equatable {
    case anywhere, listening, app, mainWindow, chat, memory, dashboard, editors

    package var title: String {
        switch self {
        case .anywhere: "Anywhere"
        case .listening: "While listening"
        case .app: "Any IronPet window"
        case .mainWindow: "Main window"
        case .chat: "Chat"
        case .memory: "Memory"
        case .dashboard: "Dashboard"
        case .editors: "Editors"
        }
    }

    /// Anywhere and While listening overlap every scope. Any IronPet window overlaps every scope inside IronPet. The main window
    /// holds Chat, Memory and Dashboard, which never show at the same time. Editors sit in the main window and in sheets.
    package func overlaps(_ other: ShortcutScope) -> Bool {
        if self == other { return true }
        if self == .anywhere || self == .listening || other == .anywhere || other == .listening { return true }
        let pair: Set<ShortcutScope> = [self, other]
        if pair.contains(.app) { return true }
        if pair.contains(.editors) { return pair.contains(.mainWindow) }
        if pair.contains(.mainWindow) { return true }
        return false
    }
}

/// A key and its modifiers, written as `"cmd+opt+g"`. The same text `Shortcut` in the Mac app reads, without Carbon.
package struct KeyCombo: Hashable {
    package struct Modifiers: OptionSet, Hashable {
        package let rawValue: Int
        package init(rawValue: Int) { self.rawValue = rawValue }
        package static let control = Modifiers(rawValue: 1)
        package static let option = Modifiers(rawValue: 2)
        package static let shift = Modifiers(rawValue: 4)
        package static let command = Modifiers(rawValue: 8)

        private static let names: [(names: [String], flag: Modifiers, symbol: String, label: String)] = [
            (["ctrl", "control", "⌃"], .control, "⌃", "ctrl"),
            (["opt", "option", "alt", "⌥"], .option, "⌥", "opt"),
            (["shift", "⇧"], .shift, "⇧", "shift"),
            (["cmd", "command", "⌘"], .command, "⌘", "cmd"),
        ]

        /// `"cmd+opt"`, in a fixed order. Empty for no modifiers.
        package var labels: [String] { Self.names.filter { contains($0.flag) }.map(\.label) }
        /// `"⌥⌘"`.
        package var symbols: String { Self.names.filter { contains($0.flag) }.map(\.symbol).joined() }
        package static func named(_ name: String) -> Modifiers? { names.first { $0.names.contains(name) }?.flag }
    }

    package static let keyNames: Set<String> = {
        var names = Set("abcdefghijklmnopqrstuvwxyz0123456789".map(String.init))
        names.formUnion(["-", "=", "[", "]", ";", "'", ",", ".", "/", "\\", "`", "space", "return", "tab", "escape",
                         "up", "down", "left", "right", "section", "yen", "underscore", "keypad-comma", "eisu", "kana"])
        names.formUnion((1...12).map { "f\($0)" })
        return names
    }()

    package var modifiers: Modifiers
    package var key: String

    package init(modifiers: Modifiers, key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    /// nil for an empty string (off) or text that does not name a key. Modifier order and case do not matter.
    package init?(_ text: String) {
        let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, Self.keyNames.contains(key) else { return nil }
        var flags: Modifiers = []
        for part in parts.dropLast() {
            guard let flag = Modifiers.named(part) else { return nil }
            flags.insert(flag)
        }
        self.init(modifiers: flags, key: key)
    }

    /// `"cmd+opt+g"`, the form stored in config.json.
    package var text: String { (modifiers.labels + [key]).joined(separator: "+") }

    /// `"⌥⌘G"`, matching `Shortcut.display` in the Mac app.
    package var display: String {
        let symbols: [String: String] = ["space": "Space", "return": "↩", "tab": "⇥", "escape": "Esc",
                                         "up": "↑", "down": "↓", "left": "←", "right": "→",
                                         "section": "§", "yen": "¥", "underscore": "_", "keypad-comma": "Num ,",
                                         "eisu": "英数", "kana": "かな"]
        return modifiers.symbols + (symbols[key] ?? key.uppercased())
    }

    private var isFunctionKey: Bool { key.count > 1 && key.hasPrefix("f") && Int(key.dropFirst()) != nil }
    private static let specialKeys: Set<String> = ["return", "escape", "tab", "up", "down", "left", "right"]

    /// Why a shortcut in `scope` cannot use these keys, or nil. Letters, digits and punctuation need ⌘, ⌥ or ⌃ everywhere so typing is not
    /// hijacked. Function keys and § work alone. Return, Esc, Tab and the arrows may also work alone or with Shift, but not Anywhere.
    package func rejection(in scope: ShortcutScope) -> String? {
        if !modifiers.isDisjoint(with: [.command, .option, .control]) || isFunctionKey || key == "section" { return nil }
        if scope != .anywhere, Self.specialKeys.contains(key) { return nil }
        if scope == .anywhere, Self.specialKeys.contains(key) {
            return "A shortcut that works anywhere needs ⌘, ⌥ or ⌃ with \(display)."
        }
        return "Use ⌘, ⌥ or ⌃ (Shift alone isn't enough), or a function key or §."
    }
}

/// How a catalogue row stores and edits its keys.
package enum ShortcutKind: Equatable {
    /// One key combination, `"cmd+n"`. Empty turns it off.
    case combo
    /// Only modifiers, `"ctrl+opt"`. The keys 1 to 9 supply the rest ("Go to sidebar row").
    case modifierSet
    /// Shown but fixed, with the reason.
    case readOnly(String)
}

/// One shortcut in the Keyboard shortcuts page.
package struct ShortcutSpec: Equatable, Identifiable {
    package let id: String
    package let title: String
    /// What it does.
    package let detail: String
    package let scope: ShortcutScope
    /// The stored default: a combo, a modifier set, or for a read-only row the keys as shown.
    package let defaultValue: String
    package let kind: ShortcutKind
    /// The feature that has to be on for the shortcut to work, for the caption "Works while <requires> is on".
    package let requires: String?
    /// The keys of a read-only row, so the conflict check sees them.
    package let lockedKeys: [String]
    /// Overrides how the default prints, where the stored text differs from what the menu shows (⌘+ is stored as ⌘=).
    package let defaultDisplay: String?

    package init(_ id: String, _ title: String, _ detail: String, _ scope: ShortcutScope, default defaultValue: String,
                 kind: ShortcutKind = .combo, requires: String? = nil, lockedKeys: [String] = [], defaultDisplay: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
        self.scope = scope
        self.defaultValue = defaultValue
        self.kind = kind
        self.requires = requires
        self.lockedKeys = lockedKeys
        self.defaultDisplay = defaultDisplay
    }

    package var isReadOnly: Bool { if case .readOnly = kind { true } else { false } }
}

/// The catalogue of every IronPet keyboard shortcut, the stored values, and the checks on a new value. The ten global shortcuts live in
/// `Config.Hotkeys`. Every other row lives in `Config.shortcuts` by id, and only when it differs from its default.
package enum KeyboardShortcuts {
    /// The sidebar row shortcut: its modifiers plus the digits 1 to 9.
    package static let sidebarRowID = "window.sidebarRow"
    package static let actionPickerID = "window.actionPicker"

    package static let hotkeyIDs: [String: WritableKeyPath<Config.Hotkeys, String>] = [
        "chat": \.chat, "captureWindow": \.captureWindow, "captureRegion": \.captureRegion, "replyDraft": \.replyDraft,
        "copyVersion": \.copyVersion, "voice": \.voice, "dictation": \.dictation, "voiceMode": \.voiceMode,
        "meeting": \.meeting, "desktopAgent": \.desktopAgent,
    ]

    package static let rows: [ShortcutSpec] = {
        let voice = "Voice notes", meetings = "Meeting transcripts", desktop = "Desktop control"
        let typing = "Typing key, can't be changed"
        let globals = Config.Hotkeys()
        return [
            ShortcutSpec("chat", "Open chat", "Opens the chat window from any app.", .anywhere, default: globals.chat),
            ShortcutSpec("captureWindow", "Ask about front window", "Captures the frontmost window and asks about it.", .anywhere,
                        default: globals.captureWindow),
            ShortcutSpec("captureRegion", "Ask about a region", "Lets you select an area of the screen and asks about it.", .anywhere,
                        default: globals.captureRegion),
            ShortcutSpec("replyDraft", "Fill this field", "Drafts a reply to the conversation in the front window.", .anywhere,
                        default: globals.replyDraft),
            ShortcutSpec("copyVersion", "Copy version", "Copies the IronPet version and commit.", .anywhere, default: globals.copyVersion),
            ShortcutSpec("voice", "Voice note", "Starts and stops a voice note.", .anywhere, default: globals.voice, requires: voice),
            ShortcutSpec("dictation", "Dictation", "Types what you say into the focused field of any app. Fn works too.", .anywhere,
                        default: globals.dictation, requires: voice),
            ShortcutSpec("voiceMode", "Spoken message", "Records one spoken message and sends it to the chat.", .anywhere,
                        default: globals.voiceMode, requires: voice),
            ShortcutSpec("meeting", "Start or stop a meeting", "Opens the meeting picker, or stops the running meeting.", .anywhere,
                        default: globals.meeting, requires: meetings),
            ShortcutSpec("desktopAgent", "Desktop agent", "Records a request and lets the desktop agent carry it out.", .anywhere,
                        default: globals.desktopAgent, requires: desktop),

            ShortcutSpec("listening.stopVoiceNote", "Stop and transcribe a voice note", "Ends the recording and sends it to transcription.",
                        .listening, default: "return", requires: voice),
            ShortcutSpec("listening.cancelVoiceNote", "Cancel a voice note", "Discards the recording.", .listening, default: "escape",
                        requires: voice),
            ShortcutSpec("listening.cancelSpokenMessage", "Cancel a spoken message", "Discards the recording.", .listening,
                        default: "escape", requires: voice),
            ShortcutSpec("listening.stopDesktopAgent", "Stop listening for the desktop agent", "Stops the recording without a task.",
                        .listening, default: "escape", requires: desktop),
            ShortcutSpec("listening.cancelReplyDraft", "Cancel a reply draft", "Closes the drafted reply.", .listening, default: "escape"),

            ShortcutSpec("app.settings", "Settings", "Opens Settings.", .app, default: "cmd+,"),
            ShortcutSpec("app.quit", "Quit IronPet", "Quits the app.", .app, default: "cmd+q"),
            ShortcutSpec("app.close", "Close window", "Closes the front IronPet window.", .app, default: "cmd+w"),
            ShortcutSpec("app.newChat", "New chat", "Starts a new chat.", .app, default: "cmd+n"),
            ShortcutSpec("app.textBigger", "Make text bigger", "Raises the text size of the IronPet window.", .app, default: "cmd+=",
                        defaultDisplay: "⌘+"),
            ShortcutSpec("app.textSmaller", "Make text smaller", "Lowers the text size of the IronPet window.", .app, default: "cmd+-"),
            ShortcutSpec("app.textActualSize", "Actual size", "Returns the text to the medium size.", .app, default: "cmd+0"),
            ShortcutSpec("app.undo", "Undo", "Undoes the last edit in a text field.", .app, default: "cmd+z"),
            ShortcutSpec("app.redo", "Redo", "Redoes the last undone edit.", .app, default: "cmd+shift+z"),
            ShortcutSpec("app.cut", "Cut", "Cuts the selection.", .app, default: "cmd+x"),
            ShortcutSpec("app.copy", "Copy", "Copies the selection.", .app, default: "cmd+c"),
            ShortcutSpec("app.paste", "Paste", "Pastes. In a chat, an image or a long text becomes an attachment.", .app, default: "cmd+v"),
            ShortcutSpec("app.pasteMatchStyle", "Paste and match style", "Pastes without the source formatting.", .app,
                        default: "cmd+opt+shift+v"),
            ShortcutSpec("app.selectAll", "Select all", "Selects everything in the text field.", .app, default: "cmd+a"),

            ShortcutSpec("window.actionPicker", "Action picker", "Opens a search over every action in the main window.", .mainWindow,
                        default: "cmd+shift+p"),
            ShortcutSpec(sidebarRowID, "Go to sidebar row 1 to 9", "Opens the Nth row of the sidebar. These are the modifiers; the digits stay.",
                        .mainWindow, default: "cmd", kind: .modifierSet),
            ShortcutSpec("window.toggleSidebar", "Show or hide the sidebar", "Collapses or expands the sidebar.", .mainWindow,
                        default: "cmd+ctrl+s"),

            ShortcutSpec("window.closePage", "Close a page opened from a list", "Goes back from an automation, notification, transcript or capture.",
                         .mainWindow, default: "Esc", kind: .readOnly("List navigation, can't be changed")),

            ShortcutSpec("chat.find", "Find in chat", "Searches the conversation.", .chat, default: "cmd+f"),
            ShortcutSpec("chat.allow", "Allow the agent's request", "Allows the pending permission request.", .chat, default: "cmd+return"),
            ShortcutSpec("chat.previousQuestion", "Previous question in a form", "Goes back one question when an agent asks several.",
                        .chat, default: "left"),
            ShortcutSpec("chat.nextQuestion", "Next question in a form", "Goes to the next question when an agent asks several.", .chat,
                        default: "right"),
            ShortcutSpec("chat.send", "Send", "Sends the message.", .chat, default: "Return", kind: .readOnly(typing), lockedKeys: ["return"]),
            ShortcutSpec("chat.newLine", "New line", "Adds a line to the message.", .chat, default: "⇧Return", kind: .readOnly(typing),
                        lockedKeys: ["shift+return"]),
            ShortcutSpec("chat.slashComplete", "Complete a slash command", "Fills in the highlighted command.", .chat, default: "Tab",
                        kind: .readOnly(typing), lockedKeys: ["tab"]),
            ShortcutSpec("chat.slashMove", "Move in the slash menu", "Moves the highlight.", .chat, default: "↑ ↓", kind: .readOnly(typing),
                        lockedKeys: ["up", "down"]),
            ShortcutSpec("chat.clearQuote", "Clear a reply or quote", "Removes the quote above the message field.", .chat, default: "Esc",
                        kind: .readOnly(typing)),
            ShortcutSpec("chat.findNext", "Next match, previous match", "Moves between matches while the find field has focus.", .chat,
                         default: "Return, ⇧Return", kind: .readOnly(typing), lockedKeys: []),
            ShortcutSpec("chat.stopOrClose", "Stop the reply, or close the window", "Stops a running reply, or closes an idle chat.", .chat,
                        default: "escape"),

            ShortcutSpec("memory.search", "Search memory", "Moves to the search field.", .memory, default: "cmd+f"),
            ShortcutSpec("memory.back", "Back", "Returns to the list.", .memory, default: "cmd+["),
            ShortcutSpec("memory.navigate", "Move in the list", "Moves the selection and opens it.", .memory, default: "↑ ↓ Return",
                        kind: .readOnly("List navigation, can't be changed"), lockedKeys: ["up", "down", "return"]),

            ShortcutSpec("dashboard.back", "Back", "Returns to the previous page.", .dashboard, default: "cmd+["),

            ShortcutSpec("editors.save", "Save or send in an editor", "Saves the note, page or message being edited.", .editors,
                        default: "cmd+return"),
        ]
    }()

    package static func row(_ id: String) -> ShortcutSpec? { rows.first { $0.id == id } }

    // MARK: Values

    /// The stored text: for a global shortcut the `Config.Hotkeys` field, otherwise the entry in `shortcuts`, else the default.
    package static func value(for id: String, in config: Config) -> String {
        if let path = hotkeyIDs[id] { return config.hotkeys[keyPath: path] }
        return config.shortcuts[id] ?? row(id)?.defaultValue ?? ""
    }

    /// The keys of a combo row. nil when off, when the row is a modifier set or read-only, or for the Fn choice.
    package static func combo(for id: String, in config: Config) -> KeyCombo? {
        guard let row = row(id), row.kind == .combo else { return nil }
        return KeyCombo(value(for: id, in: config))
    }

    /// The modifiers of the sidebar row shortcut. Empty when the row is off, which turns the shortcut off.
    package static func sidebarModifiers(in config: Config) -> KeyCombo.Modifiers? {
        modifiers(value(for: sidebarRowID, in: config))
    }

    /// `"ctrl+opt"` as modifiers. nil for an empty string or text with a key in it.
    package static func modifiers(_ text: String) -> KeyCombo.Modifiers? {
        let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var flags: KeyCombo.Modifiers = []
        for part in parts {
            guard let flag = KeyCombo.Modifiers.named(part) else { return nil }
            flags.insert(flag)
        }
        guard !flags.isDisjoint(with: [.command, .option, .control]) else { return nil }
        return flags
    }

    /// How the row's current keys print: "⌥⌘G", "⌘1 to ⌘9", "Off", or a read-only row's own text.
    package static func display(for id: String, in config: Config) -> String {
        guard let row = row(id) else { return "Off" }
        return display(row, value: value(for: id, in: config))
    }

    package static func display(_ row: ShortcutSpec, value: String) -> String {
        switch row.kind {
        case .readOnly: return row.defaultValue
        case .modifierSet:
            guard let flags = modifiers(value) else { return "Off" }
            return "\(flags.symbols)1 to \(flags.symbols)9"
        case .combo:
            if matchesDefault(value, row), let shown = row.defaultDisplay { return shown }
            if value.lowercased() == "fn" && row.id == "dictation" { return "Fn" }
            return KeyCombo(value)?.display ?? "Off"
        }
    }

    package static func isDefault(_ id: String, in config: Config) -> Bool {
        guard let row = row(id) else { return true }
        return matchesDefault(value(for: id, in: config), row)
    }

    /// Whether the text is the row's default, whatever the order of the modifiers.
    package static func matchesDefault(_ text: String, _ row: ShortcutSpec) -> Bool {
        normalized(text, for: row) == normalized(row.defaultValue, for: row)
    }

    /// Stores a new value. Text that does not parse is ignored, and a value equal to the default is removed from `shortcuts`.
    package static func set(_ id: String, _ text: String, in config: inout Config) {
        guard let row = row(id), !row.isReadOnly, let normal = normalized(text, for: row) else { return }
        if let path = hotkeyIDs[id] {
            config.hotkeys[keyPath: path] = normal
        } else if matchesDefault(normal, row) {
            config.shortcuts[id] = nil
        } else {
            config.shortcuts[id] = normal
        }
    }

    package static func reset(_ id: String, in config: inout Config) {
        guard let row = row(id), !row.isReadOnly else { return }
        if let path = hotkeyIDs[id] { config.hotkeys[keyPath: path] = row.defaultValue } else { config.shortcuts[id] = nil }
    }

    /// Every shortcut back to its default, `shortcuts` empty.
    package static func resetAll(in config: inout Config) {
        config.hotkeys = Config.Hotkeys()
        config.shortcuts = [:]
    }

    /// The text to store: empty for off, `"fn"` for the dictation choice, otherwise the combo or modifier set in its fixed form.
    /// nil when the text does not parse.
    package static func normalized(_ text: String, for row: ShortcutSpec) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "" }
        switch row.kind {
        case .readOnly: return nil
        case .modifierSet:
            guard let flags = modifiers(trimmed) else { return nil }
            return flags.labels.joined(separator: "+")
        case .combo:
            if row.id == "dictation", trimmed.lowercased() == "fn" { return "fn" }
            guard let combo = KeyCombo(trimmed), combo.rejection(in: row.scope) == nil else { return nil }
            return combo.text
        }
    }

    /// `shortcuts` without ids the catalogue does not know, global shortcuts (they live in `hotkeys`), read-only rows and text that
    /// does not parse. Empty values stay: they turn the shortcut off.
    package static func sanitized(_ shortcuts: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (id, text) in shortcuts {
            guard let row = row(id), hotkeyIDs[id] == nil, let normal = normalized(text, for: row), !matchesDefault(normal, row) else { continue }
            result[id] = normal
        }
        return result
    }

    // MARK: Conflicts

    /// The key combinations a row uses with this value. The sidebar row expands to its nine digits.
    package static func combos(of row: ShortcutSpec, value: String) -> [KeyCombo] {
        switch row.kind {
        case .readOnly: return row.lockedKeys.compactMap(KeyCombo.init)
        case .modifierSet:
            guard let flags = modifiers(value) else { return [] }
            return (1...9).map { KeyCombo(modifiers: flags, key: String($0)) }
        case .combo:
            return KeyCombo(value).map { [$0] } ?? []
        }
    }

    /// The first other row in an overlapping scope that already uses one of the combinations `text` gives `id`. The While listening
    /// rows belong to different modes that never run together, so they do not conflict with each other.
    package static func conflict(for id: String, value text: String, in config: Config) -> ShortcutSpec? {
        guard let row = row(id), let normal = normalized(text, for: row) else { return nil }
        let wanted = Set(combos(of: row, value: normal))
        guard !wanted.isEmpty else { return nil }
        for other in rows where other.id != id && other.scope.overlaps(row.scope) {
            if other.scope == .listening, row.scope == .listening { continue }
            if !wanted.isDisjoint(with: combos(of: other, value: value(for: other.id, in: config))) { return other }
        }
        return nil
    }

    /// The refusal text for the row, or nil when the keys are free.
    package static func conflictMessage(for id: String, value text: String, in config: Config) -> String? {
        guard let other = conflict(for: id, value: text, in: config), let row = row(id),
              let normal = normalized(text, for: row) else { return nil }
        let shown = display(row, value: normal)
        return "\(shown) is already used by \(other.title)"
    }

    // MARK: macOS shortcuts

    private static let systemShortcutList: [String: String] = [
        "cmd+space": "Spotlight",
        "ctrl+space": "switching the input source",
        "ctrl+opt+space": "switching the input source",
        "cmd+tab": "switching apps",
        "cmd+shift+3": "screenshots", "cmd+shift+4": "screenshots", "cmd+shift+5": "screenshots",
        "ctrl+up": "Mission Control", "ctrl+down": "Mission Control",
        "ctrl+left": "switching Spaces", "ctrl+right": "switching Spaces",
        "cmd+opt+escape": "Force Quit",
        "cmd+h": "hiding the app",
        "cmd+m": "minimizing the window",
        "cmd+ctrl+q": "locking the screen",
        "cmd+ctrl+f": "full screen",
        "cmd+opt+d": "showing and hiding the Dock",
    ]

    /// The list keyed by `KeyCombo.text`, which fixes the modifier order, so "cmd+shift+4" and "shift+cmd+4" both match.
    private static let systemShortcuts: [String: String] = Dictionary(
        uniqueKeysWithValues: systemShortcutList.compactMap { key, use in KeyCombo(key).map { ($0.text, use) } })

    /// A warning when macOS already uses these keys, for a shortcut that works Anywhere or While listening. nil otherwise.
    /// App-level rows like ⌘Q are meant to match the system.
    package static func systemShortcutWarning(_ combo: KeyCombo, scope: ShortcutScope) -> String? {
        guard scope == .anywhere || scope == .listening, let use = systemShortcuts[combo.text] else { return nil }
        return "macOS uses \(combo.display) for \(use). Both may react."
    }

    /// The warning for a stored value of a row.
    package static func systemShortcutWarning(for id: String, value text: String) -> String? {
        guard let row = row(id), let combo = KeyCombo(text) else { return nil }
        return systemShortcutWarning(combo, scope: row.scope)
    }
}

/// One entry in the action picker.
package struct PickerAction: Equatable, Identifiable {
    package let id: String
    package let title: String
    /// Extra words that find the action, like "voice" for Dictation.
    package let keywords: [String]
    /// The shortcut shown on the row.
    package let shortcut: String?

    package init(id: String, title: String, keywords: [String] = [], shortcut: String? = nil) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.shortcut = shortcut
    }
}

/// Orders the picker's actions for a query.
package enum ActionPickerRanking {
    package static let recentsLimit = 10

    /// An empty query lists recent actions first, newest first, then the rest in the given order. A query keeps the actions whose title or
    /// keywords hold its letters in order, best match first. A match in the title beats one in a keyword. Among equal scores, a recent
    /// action comes before the others.
    package static func rank(_ actions: [PickerAction], query: String, recents: [String]) -> [PickerAction] {
        let needle = query.lowercased().filter { !$0.isWhitespace }
        func recency(_ action: PickerAction) -> Int { recents.firstIndex(of: action.id) ?? Int.max }
        let indexed = Array(actions.enumerated())
        if needle.isEmpty {
            return indexed.sorted { (recency($0.element), $0.offset) < (recency($1.element), $1.offset) }.map(\.element)
        }
        let scored: [(offset: Int, action: PickerAction, score: Int)] = indexed.compactMap { offset, action in
            score(action, needle).map { (offset, action, $0) }
        }
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if recency($0.action) != recency($1.action) { return recency($0.action) < recency($1.action) }
            return $0.offset < $1.offset
        }.map(\.action)
    }

    /// nil when the letters do not appear in order in the title or a keyword.
    private static func score(_ action: PickerAction, _ needle: String) -> Int? {
        var best: Int?
        if let title = match(needle, in: action.title.lowercased()) { best = title + 1000 }
        for keyword in action.keywords {
            if let found = match(needle, in: keyword.lowercased()), found > (best ?? Int.min) { best = found }
        }
        return best
    }

    /// A subsequence match scored higher for letters that start words, run together, or start the text.
    private static func match(_ needle: String, in text: String) -> Int? {
        let hay = Array(text), letters = Array(needle)
        var score = 0, at = 0, previous = -2
        for letter in letters {
            guard let found = (at..<hay.count).first(where: { hay[$0] == letter }) else { return nil }
            let startsWord = found == 0 || !hay[found - 1].isLetter && !hay[found - 1].isNumber
            if startsWord { score += 10 }
            if found == previous + 1 { score += 5 }
            if found == 0 { score += 20 }
            score -= min(found - at, 5)
            previous = found
            at = found + 1
        }
        return score
    }

    /// The recents list after running `id`: newest first, no repeats, at most `recentsLimit`.
    package static func recording(_ id: String, in recents: [String]) -> [String] {
        Array(([id] + recents.filter { $0 != id }).prefix(recentsLimit))
    }
}
