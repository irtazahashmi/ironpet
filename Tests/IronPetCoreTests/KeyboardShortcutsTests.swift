import XCTest
@testable import IronPetCore

final class KeyboardShortcutsTests: XCTestCase {
    private let rows = KeyboardShortcuts.rows

    // MARK: Catalogue (S1)

    func testEveryRowHasAUniqueIDATitleAndADefault() {
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "ids are unique")
        for row in rows {
            XCTAssertFalse(row.title.isEmpty, row.id)
            XCTAssertFalse(row.detail.isEmpty, row.id)
            if row.kind == .combo, !row.defaultValue.isEmpty {
                XCTAssertNotNil(KeyCombo(row.defaultValue), "\(row.id) default \(row.defaultValue) parses")
                XCTAssertNil(KeyCombo(row.defaultValue)?.rejection(in: row.scope), "\(row.id) default is allowed in its scope")
            }
        }
    }

    func testEveryGlobalShortcutIsInTheCatalogueWithItsConfigDefault() {
        let defaults = Config.Hotkeys()
        let fields = Mirror(reflecting: defaults).children.compactMap { $0.label }
        XCTAssertEqual(fields.count, 10)
        for field in fields {
            let row = KeyboardShortcuts.row(field)
            XCTAssertEqual(row?.scope, .anywhere, field)
            XCTAssertNotNil(KeyboardShortcuts.hotkeyIDs[field], field)
        }
        XCTAssertEqual(Set(KeyboardShortcuts.hotkeyIDs.keys), Set(fields))
        XCTAssertEqual(KeyboardShortcuts.value(for: "chat", in: Config()), defaults.chat)
        XCTAssertEqual(KeyboardShortcuts.display(for: "chat", in: Config()), "⌥⌘G")
        XCTAssertEqual(KeyboardShortcuts.display(for: "copyVersion", in: Config()), "Off")
    }

    func testTheCatalogueListsTheDocumentedRowsPerGroup() {
        func ids(_ scope: ShortcutScope) -> [String] { rows.filter { $0.scope == scope }.map(\.id) }
        XCTAssertEqual(ids(.anywhere), ["chat", "captureWindow", "captureRegion", "replyDraft", "copyVersion", "voice", "dictation",
                                        "voiceMode", "meeting", "desktopAgent"])
        XCTAssertEqual(ids(.listening), ["listening.stopVoiceNote", "listening.cancelVoiceNote", "listening.cancelSpokenMessage",
                                         "listening.stopDesktopAgent", "listening.cancelReplyDraft"])
        XCTAssertEqual(ids(.app), ["app.settings", "app.quit", "app.close", "app.newChat", "app.textBigger", "app.textSmaller",
                                   "app.textActualSize", "app.undo", "app.redo", "app.cut", "app.copy", "app.paste",
                                   "app.pasteMatchStyle", "app.selectAll"])
        XCTAssertEqual(ids(.mainWindow), ["window.actionPicker", "window.sidebarRow", "window.toggleSidebar", "window.closePage"])
        XCTAssertEqual(ids(.chat).prefix(4), ["chat.find", "chat.allow", "chat.previousQuestion", "chat.nextQuestion"])
        XCTAssertEqual(ids(.memory).prefix(2), ["memory.search", "memory.back"])
        XCTAssertEqual(ids(.dashboard), ["dashboard.back"])
        XCTAssertEqual(ids(.editors), ["editors.save"])
        XCTAssertEqual(ScopeCoverage.all, Set(ShortcutScope.allCases))
        XCTAssertEqual(KeyboardShortcuts.display(KeyboardShortcuts.row("app.textBigger")!, value: "cmd+="), "⌘+")
        XCTAssertEqual(KeyboardShortcuts.display(for: "window.sidebarRow", in: Config()), "⌘1 to ⌘9")
        XCTAssertEqual(KeyboardShortcuts.display(for: "chat.send", in: Config()), "Return")
    }

    private enum ScopeCoverage {
        static var all: Set<ShortcutScope> { Set(KeyboardShortcuts.rows.map(\.scope)) }
    }

    func testNoDefaultsConflictExceptWithTheKeysOfAnotherListeningMode() {
        let config = Config()
        for row in rows where !row.isReadOnly {
            guard let other = KeyboardShortcuts.conflict(for: row.id, value: KeyboardShortcuts.value(for: row.id, in: config), in: config)
            else { continue }
            XCTAssertTrue(row.scope == .listening || other.scope == .listening, "\(row.id) clashes with \(other.id)")
        }
    }

    // MARK: Key combinations

    func testCombosParseInAnyOrderAndPrintTheSameWay() throws {
        let a = try XCTUnwrap(KeyCombo("cmd+opt+g")), b = try XCTUnwrap(KeyCombo("Option+Command+G"))
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.text, "opt+cmd+g")
        XCTAssertEqual(a.display, "⌥⌘G")
        XCTAssertNil(KeyCombo(""))
        XCTAssertNil(KeyCombo("cmd+nope"))
        XCTAssertEqual(KeyCombo("cmd+shift+return")?.display, "⇧⌘↩")
    }

    func testBareKeysNeedAModifierExceptWhereTheScopeAllowsThem() {
        XCTAssertNotNil(KeyCombo("g")?.rejection(in: .chat))
        XCTAssertNotNil(KeyCombo("shift+g")?.rejection(in: .chat))
        XCTAssertNil(KeyCombo("return")?.rejection(in: .chat))
        XCTAssertNil(KeyCombo("escape")?.rejection(in: .listening))
        XCTAssertNotNil(KeyCombo("escape")?.rejection(in: .anywhere))
        XCTAssertNil(KeyCombo("f5")?.rejection(in: .anywhere))
        XCTAssertNil(KeyCombo("cmd+g")?.rejection(in: .anywhere))
    }

    // MARK: Overlap and conflicts (S3, S4)

    func testScopesOverlapAsDocumented() {
        let all = ShortcutScope.allCases
        for scope in all {
            XCTAssertTrue(ShortcutScope.anywhere.overlaps(scope))
            XCTAssertTrue(ShortcutScope.listening.overlaps(scope))
        }
        for scope in [ShortcutScope.mainWindow, .chat, .memory, .dashboard, .editors] { XCTAssertTrue(ShortcutScope.app.overlaps(scope)) }
        for scope in [ShortcutScope.chat, .memory, .dashboard] { XCTAssertTrue(ShortcutScope.mainWindow.overlaps(scope)) }
        XCTAssertFalse(ShortcutScope.chat.overlaps(.memory))
        XCTAssertFalse(ShortcutScope.chat.overlaps(.dashboard))
        XCTAssertFalse(ShortcutScope.memory.overlaps(.dashboard))
        XCTAssertTrue(ShortcutScope.editors.overlaps(.mainWindow))
        XCTAssertFalse(ShortcutScope.editors.overlaps(.chat))
        XCTAssertFalse(ShortcutScope.editors.overlaps(.memory))
        for a in all { for b in all { XCTAssertEqual(a.overlaps(b), b.overlaps(a), "\(a) \(b)") } }
    }

    func testTheOpenChatKeysAreRefusedForFindInChat() {
        let config = Config()
        XCTAssertEqual(KeyboardShortcuts.conflict(for: "chat.find", value: "cmd+opt+g", in: config)?.id, "chat")
        XCTAssertEqual(KeyboardShortcuts.conflictMessage(for: "chat.find", value: "opt+cmd+g", in: config), "⌥⌘G is already used by Open chat")
    }

    func testTheSameKeysInChatAndMemoryDoNotConflict() {
        let config = Config()
        XCTAssertNil(KeyboardShortcuts.conflict(for: "memory.search", value: "cmd+f", in: config), "stays free of chat.find")
        var changed = config
        KeyboardShortcuts.set("memory.search", "cmd+k", in: &changed)
        XCTAssertNil(KeyboardShortcuts.conflict(for: "chat.find", value: "cmd+k", in: changed), "Chat does not see Memory")
        XCTAssertEqual(KeyboardShortcuts.conflict(for: "app.newChat", value: "cmd+k", in: changed)?.id, "memory.search")
    }

    func testTheSidebarModifiersConflictThroughTheirDigits() {
        var config = Config()
        KeyboardShortcuts.set("app.textActualSize", "cmd+3", in: &config)
        XCTAssertEqual(KeyboardShortcuts.conflict(for: "window.sidebarRow", value: "cmd", in: config)?.id, "app.textActualSize")
        XCTAssertNil(KeyboardShortcuts.conflict(for: "window.sidebarRow", value: "ctrl+opt", in: config))
        XCTAssertEqual(KeyboardShortcuts.conflict(for: "app.settings", value: "cmd+1", in: Config())?.id, "window.sidebarRow")
    }

    func testTheTypingKeysOfChatAreTaken() {
        XCTAssertEqual(KeyboardShortcuts.conflict(for: "chat.find", value: "tab", in: Config())?.id, "chat.slashComplete")
    }

    func testListeningModesDoNotConflictWithEachOther() {
        let other = KeyboardShortcuts.conflict(for: "listening.cancelSpokenMessage", value: "escape", in: Config())
        XCTAssertEqual(other?.id, "chat.stopOrClose", "Esc in the other listening rows is not a conflict, Esc in Chat is")
    }

    func testEmptyKeysNeverConflict() {
        XCTAssertNil(KeyboardShortcuts.conflict(for: "chat.find", value: "", in: Config()))
    }

    // MARK: macOS shortcuts (S5)

    func testCommandSpaceWarnsAboutSpotlightForAGlobalShortcut() {
        XCTAssertEqual(KeyboardShortcuts.systemShortcutWarning(for: "chat", value: "cmd+space"), "macOS uses ⌘Space for Spotlight. Both may react.")
        XCTAssertNotNil(KeyboardShortcuts.systemShortcutWarning(for: "dictation", value: "ctrl+opt+space"))
        XCTAssertNil(KeyboardShortcuts.systemShortcutWarning(for: "app.quit", value: "cmd+h"), "app rows may match the system")
        XCTAssertNil(KeyboardShortcuts.systemShortcutWarning(for: "chat", value: "cmd+opt+g"))
        for keys in ["cmd+shift+4", "cmd+opt+escape", "cmd+ctrl+q", "cmd+ctrl+f", "cmd+opt+d"] {
            XCTAssertNotNil(KeyboardShortcuts.systemShortcutWarning(for: "captureRegion", value: keys), keys)
        }
        var config = Config()
        KeyboardShortcuts.set("captureWindow", "cmd+space", in: &config)
        XCTAssertEqual(config.hotkeys.captureWindow, "cmd+space", "saved, not refused")
    }

    // MARK: Reset (S6)

    func testResetReturnsOnlyThatRow() {
        var config = Config()
        KeyboardShortcuts.set("app.newChat", "cmd+shift+n", in: &config)
        KeyboardShortcuts.set("chat", "ctrl+opt+k", in: &config)
        KeyboardShortcuts.set("memory.back", "", in: &config)
        XCTAssertEqual(config.shortcuts, ["app.newChat": "shift+cmd+n", "memory.back": ""])
        KeyboardShortcuts.reset("app.newChat", in: &config)
        XCTAssertEqual(config.shortcuts, ["memory.back": ""])
        XCTAssertEqual(config.hotkeys.chat, "ctrl+opt+k")
        KeyboardShortcuts.reset("chat", in: &config)
        XCTAssertEqual(config.hotkeys.chat, Config.Hotkeys().chat)
    }

    func testResetAllEmptiesShortcutsAndRestoresTheGlobalKeys() {
        var config = Config()
        KeyboardShortcuts.set("app.newChat", "cmd+shift+n", in: &config)
        KeyboardShortcuts.set("dictation", "fn", in: &config)
        KeyboardShortcuts.set("voice", "", in: &config)
        KeyboardShortcuts.resetAll(in: &config)
        XCTAssertEqual(config.shortcuts, [:])
        XCTAssertEqual(config.hotkeys, Config.Hotkeys())
    }

    func testSettingTheDefaultRemovesTheEntry() {
        var config = Config()
        KeyboardShortcuts.set("app.newChat", "cmd+k", in: &config)
        KeyboardShortcuts.set("app.newChat", "cmd+n", in: &config)
        XCTAssertEqual(config.shortcuts, [:])
        XCTAssertTrue(KeyboardShortcuts.isDefault("app.newChat", in: config))
    }

    func testTheSidebarModifiersAreStoredWithoutADigit() {
        var config = Config()
        KeyboardShortcuts.set("window.sidebarRow", "opt+ctrl", in: &config)
        XCTAssertEqual(config.shortcuts["window.sidebarRow"], "ctrl+opt")
        XCTAssertEqual(KeyboardShortcuts.sidebarModifiers(in: config), [.control, .option])
        XCTAssertEqual(KeyboardShortcuts.display(for: "window.sidebarRow", in: config), "⌃⌥1 to ⌃⌥9")
        KeyboardShortcuts.set("window.sidebarRow", "cmd+1", in: &config)
        XCTAssertEqual(config.shortcuts["window.sidebarRow"], "ctrl+opt", "a combo is not a modifier set")
        XCTAssertNil(KeyboardShortcuts.modifiers("shift"), "shift alone would hijack typing")
    }

    func testFnIsAcceptedForDictationOnly() {
        var config = Config()
        KeyboardShortcuts.set("dictation", "fn", in: &config)
        XCTAssertEqual(config.hotkeys.dictation, "fn")
        KeyboardShortcuts.set("chat", "fn", in: &config)
        XCTAssertEqual(config.hotkeys.chat, Config.Hotkeys().chat)
    }

    // MARK: Storage (S13)

    func testAConfigFromBeforeShortcutsKeepsItsGlobalKeysAndDefaults() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("old-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"pet":{"name":"Mochi"},"hotkeys":{"chat":"cmd+opt+h","meeting":"cmd+opt+m"}}"#.write(to: file, atomically: true, encoding: .utf8)
        let (config, error) = Config.load(from: file)
        XCTAssertNil(error)
        XCTAssertEqual(config.shortcuts, [:])
        XCTAssertEqual(config.hotkeys.chat, "cmd+opt+h")
        XCTAssertEqual(config.hotkeys.meeting, "cmd+opt+m")
        XCTAssertEqual(config.hotkeys.voice, "cmd+opt+v")
        for row in rows { XCTAssertEqual(KeyboardShortcuts.isDefault(row.id, in: config), !["chat", "meeting"].contains(row.id), row.id) }
    }

    func testLoadingDropsUnknownIDsAndTextThatDoesNotParse() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shortcuts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let json = #"{"shortcuts":{"app.newChat":"cmd+shift+n","nope":"cmd+x","app.quit":"banana","chat":"cmd+x","chat.send":"cmd+x","memory.back":"","chat.find":"g"}}"#
        try json.write(to: file, atomically: true, encoding: .utf8)
        let config = Config.load(from: file).config
        XCTAssertEqual(config.shortcuts, ["app.newChat": "shift+cmd+n", "memory.back": ""])
        XCTAssertEqual(KeyboardShortcuts.display(for: "memory.back", in: config), "Off")
    }

    func testChangedShortcutsRoundTripThroughTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("roundtrip-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var config = Config()
        KeyboardShortcuts.set("app.newChat", "cmd+shift+n", in: &config)
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config.shortcuts, config.shortcuts)
    }

    // MARK: Ranking (S9, S10)

    private let actions: [PickerAction] = [
        PickerAction(id: "go.chat", title: "Go to Chat", keywords: ["conversation"]),
        PickerAction(id: "go.memory", title: "Go to Memory", keywords: ["notes"]),
        PickerAction(id: "voice", title: "Voice note", keywords: ["voice", "record"], shortcut: "⌥⌘V"),
        PickerAction(id: "spoken", title: "Spoken message", keywords: ["voice"], shortcut: "⌃⇧V"),
        PickerAction(id: "dictation", title: "Dictation", keywords: ["voice", "type"], shortcut: "⌃⌥Space"),
        PickerAction(id: "settings.voice", title: "Settings: Voice", keywords: ["voice"]),
        PickerAction(id: "newChat", title: "New chat"),
        PickerAction(id: "version", title: "Copy version"),
    ]

    func testVoiceFindsTheVoiceActionsTitleMatchesFirst() {
        let ids = ActionPickerRanking.rank(actions, query: "voice", recents: []).map(\.id)
        XCTAssertEqual(Set(ids), ["voice", "spoken", "dictation", "settings.voice"])
        XCTAssertEqual(ids.first, "voice", "the title prefix wins")
        XCTAssertEqual(ids[1], "settings.voice", "a title match beats a keyword match")
    }

    func testTheQueryIsCaseInsensitiveAndMatchesLettersInOrder() {
        XCTAssertEqual(ActionPickerRanking.rank(actions, query: "GOMEM", recents: []).first?.id, "go.memory")
        XCTAssertEqual(ActionPickerRanking.rank(actions, query: "nc", recents: []).first?.id, "newChat")
        XCTAssertTrue(ActionPickerRanking.rank(actions, query: "zzz", recents: []).isEmpty)
    }

    func testAnEmptyQueryListsRecentsFirstThenTheRestInOrder() {
        let ids = ActionPickerRanking.rank(actions, query: "", recents: ["go.memory", "version", "gone"]).map(\.id)
        XCTAssertEqual(Array(ids.prefix(2)), ["go.memory", "version"])
        XCTAssertEqual(Array(ids.dropFirst(2)), ["go.chat", "voice", "spoken", "dictation", "settings.voice", "newChat"])
    }

    func testARecentMatchBeatsAnotherMatchOfEqualScore() {
        let tied = [PickerAction(id: "a", title: "Open alpha"), PickerAction(id: "b", title: "Open beta")]
        XCTAssertEqual(ActionPickerRanking.rank(tied, query: "open", recents: []).map(\.id), ["a", "b"])
        XCTAssertEqual(ActionPickerRanking.rank(tied, query: "open", recents: ["b"]).map(\.id), ["b", "a"])
    }

    func testRecentsKeepTenNewestFirstWithoutRepeats() {
        var recents: [String] = []
        for id in (1...12).map(String.init) { recents = ActionPickerRanking.recording(id, in: recents) }
        XCTAssertEqual(recents.count, 10)
        XCTAssertEqual(recents.first, "12")
        XCTAssertEqual(ActionPickerRanking.recording("5", in: recents).first, "5")
        XCTAssertEqual(ActionPickerRanking.recording("5", in: recents).count, 10)
    }
}
