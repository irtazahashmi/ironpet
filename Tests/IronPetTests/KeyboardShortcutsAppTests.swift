import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class KeyboardShortcutsAppTests: XCTestCase {
    private func api(_ change: (inout Config) -> Void = { _ in }) -> SettingsAPI {
        var config = Config()
        change(&config)
        return SettingsAPI(store: ConfigStore(memory: config))
    }

    // MARK: S7 sidebar modifiers

    func testTheSidebarRowShortcutFollowsTheConfiguredModifiers() {
        let rows: [IronPetSection] = [.chat, .agents, .alerts]
        let config = { () -> Config in var c = Config(); KeyboardShortcuts.set("window.sidebarRow", "ctrl+opt", in: &c); return c }()
        let configured = KeyboardShortcuts.sidebarModifiers(in: config)
        XCTAssertEqual(IronPetSection.forShortcut("2", pressed: [.control, .option], configured: configured, in: rows), .agents)
        XCTAssertNil(IronPetSection.forShortcut("2", pressed: .command, configured: configured, in: rows), "⌘2 does nothing")
        XCTAssertNil(IronPetSection.forShortcut("2", pressed: [.control, .option], configured: nil, in: rows), "off")
        XCTAssertEqual(IronPetSection.agents.shortcutLabel(in: rows, modifiers: configured), "⌃⌥2")
        XCTAssertEqual(IronPetSection.agents.hint(in: rows, modifiers: configured), "Agents (⌃⌥2)")
        XCTAssertNil(IronPetSection.agents.shortcutLabel(in: rows, modifiers: nil))
    }

    func testThePanelReadsTheConfiguredKeysForItsShortcuts() {
        var config = Config()
        KeyboardShortcuts.set("window.sidebarRow", "ctrl+opt", in: &config)
        KeyboardShortcuts.set("window.actionPicker", "cmd+k", in: &config)
        func action(_ chars: String, _ flags: NSEvent.ModifierFlags, onChat: Bool = false) -> PanelShortcut? {
            PanelShortcuts.action(characters: chars, flags: flags, config: config, onChat: onChat)
        }
        XCTAssertEqual(action("2", [.control, .option]), .sidebarRow(2))
        XCTAssertNil(action("2", .command))
        XCTAssertEqual(action("k", .command), .actionPicker, "S11: the rebound keys open the picker")
        XCTAssertNil(action("p", [.command, .shift]), "S11: the old keys do nothing")
        XCTAssertEqual(action("f", .command, onChat: true), .find)
        XCTAssertNil(action("f", .command), "Find only works on the chat")
        XCTAssertEqual(action("=", .command), .textBigger)
        XCTAssertEqual(action("v", .command), .paste)
        XCTAssertEqual(action("s", [.command, .control]), .toggleSidebar)
        KeyboardShortcuts.set("app.paste", "", in: &config)
        XCTAssertNil(action("v", .command), "an off shortcut does nothing")
    }

    func testTheDefaultPickerKeysAreShiftCommandP() {
        XCTAssertEqual(PanelShortcuts.action(characters: "p", flags: [.command, .shift], config: Config(), onChat: false), .actionPicker)
    }

    // MARK: S8 menus

    func testAMenuItemTakesItsKeysFromTheCatalogue() {
        var config = Config()
        KeyboardShortcuts.set("app.newChat", "cmd+shift+n", in: &config)
        let settings = SettingsAPI(store: ConfigStore(memory: config))
        let item = NSMenuItem(title: "New Chat", action: nil, keyEquivalent: "")
        ShortcutKeys.bind(item, to: "app.newChat", settings)
        XCTAssertEqual(item.keyEquivalent, "n")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertEqual(KeyboardShortcuts.display(for: "app.newChat", in: config), "⇧⌘N")
        XCTAssertTrue(KeyCombo("cmd+shift+n")!.matches(keyCode: 45, flags: [.command, .shift]))
        XCTAssertFalse(KeyCombo("cmd+shift+n")!.matches(keyCode: 45, flags: .command), "Cmd+N does nothing once it is rebound")
    }

    func testSyncUpdatesOnlyBoundItemsAndClearsOffShortcuts() {
        let menu = NSMenu()
        let bound = NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")
        let plain = NSMenuItem(title: "Other", action: nil, keyEquivalent: "x")
        let sub = NSMenu()
        sub.addItem(bound)
        let parent = NSMenuItem(title: "App", action: nil, keyEquivalent: "")
        parent.submenu = sub
        menu.addItem(parent)
        menu.addItem(plain)
        let settings = api()
        ShortcutKeys.bind(bound, to: "app.quit", settings)
        XCTAssertEqual(bound.keyEquivalent, "q")
        settings.update { KeyboardShortcuts.set("app.quit", "cmd+opt+q", in: &$0) }
        ShortcutKeys.sync(menu, settings)
        XCTAssertEqual(bound.keyEquivalentModifierMask, [.command, .option])
        settings.update { KeyboardShortcuts.set("app.quit", "", in: &$0) }
        ShortcutKeys.sync(menu, settings)
        XCTAssertEqual(bound.keyEquivalent, "")
        XCTAssertEqual(plain.keyEquivalent, "x", "items the catalogue does not own are left alone")
    }

    func testTheTextBiggerMenuItemKeepsItsPlusByDefault() {
        let item = NSMenuItem(title: "Bigger", action: nil, keyEquivalent: "")
        ShortcutKeys.bind(item, to: "app.textBigger", api())
        XCTAssertEqual(item.keyEquivalent, "+")
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
    }

    func testRecordingSuspendsEveryCatalogueShortcut() {
        let settings = api()
        let item = NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")
        ShortcutKeys.bind(item, to: "app.quit", settings)
        ShortcutKeys.suspend(true)
        defer { ShortcutKeys.suspend(false) }
        XCTAssertNil(ShortcutKeys.combo("app.newChat", settings))
        ShortcutKeys.apply("app.quit", to: item, settings)
        XCTAssertEqual(item.keyEquivalent, "")
        ShortcutKeys.suspend(false)
        ShortcutKeys.apply("app.quit", to: item, settings)
        XCTAssertEqual(item.keyEquivalent, "q")
    }

    // MARK: S2 global keys

    private final class Token {
        let onDeinit: () -> Void
        init(_ onDeinit: @escaping () -> Void) { self.onDeinit = onDeinit }
        deinit { onDeinit() }
    }

    func testChangingTheDictationKeysRegistersTheNewOnesAndReleasesTheOldOnes() async throws {
        let settings = api { $0.voice.enabled = true }
        var live: [String] = []
        var registered: [String] = []
        let registrar: GlobalHotKeys.Registrar = { shortcut, id, _, _ in
            registered.append(shortcut.text)
            live.append(shortcut.text)
            return Token { live.removeAll { $0 == shortcut.text } }
        }
        let keys = GlobalHotKeys(settings: settings, entries: [
            .init(name: "dictation", hotKeyID: 13, text: { DictationController.hotkey(in: $0) }, handler: {}),
        ], registrar: registrar)
        keys.refresh()
        keys.startObserving()
        XCTAssertEqual(live, ["ctrl+opt+space"])

        settings.update { KeyboardShortcuts.set("dictation", "ctrl+opt+k", in: &$0) }
        for _ in 0..<100 where live != ["ctrl+opt+k"] { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(live, ["ctrl+opt+k"], "the old keys are released, the new ones registered")
        XCTAssertEqual(registered, ["ctrl+opt+space", "ctrl+opt+k"])
        XCTAssertTrue(keys.failed.isEmpty)
    }

    func testSuspendingReleasesTheGlobalKeysAndResumingRegistersThem() {
        let settings = api()
        var live = 0
        let keys = GlobalHotKeys(settings: settings, entries: [
            .init(name: "chat", hotKeyID: 1, text: { $0.hotkeys.chat }, handler: {}),
        ], registrar: { _, _, _, _ in
            live += 1
            return Token { live -= 1 }
        })
        keys.refresh()
        XCTAssertEqual(live, 1)
        keys.suspend(true)
        XCTAssertEqual(live, 0)
        keys.suspend(false)
        XCTAssertEqual(live, 1)
    }

    func testAKeyTheSystemRefusesIsReportedAsFailed() {
        let keys = GlobalHotKeys(settings: api(), entries: [
            .init(name: "chat", hotKeyID: 1, text: { $0.hotkeys.chat }, handler: {}),
        ], registrar: { _, _, _, _ in nil })
        keys.refresh()
        XCTAssertEqual(keys.failed, [Config.Hotkeys().chat])
    }

    // MARK: The picker (S9, S10)

    private func commands(_ config: Config = { var c = Config(); c.voice.enabled = true; return c }(),
                          ran: @escaping (String) -> Void = { _ in }) -> [PickerCommand] {
        var actions = PickerAppActions()
        actions.voiceNote = { ran("voiceNote") }
        actions.dictation = { ran("dictation") }
        actions.openSettings = { ran("settings.\($0 ?? "")") }
        let rows = SidebarRow.rows(sections: [.chat, .agents, .memory], dashboards: [], count: { _ in 0 })
        return ActionPickerCommands.make(rows: rows, config: config, window: IronPetWindowModel(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                                         app: actions, chatOpen: true, find: {}, textSize: { _ in })
    }

    private func pickerModel(_ commands: [PickerCommand], defaults: UserDefaults, dismissed: @escaping () -> Void = {}) -> ActionPickerModel {
        ActionPickerModel(commands: commands, defaults: defaults, dismiss: dismissed)
    }

    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "picker-\(UUID().uuidString)")! }

    func testTypingVoiceListsTheVoiceActionsWithTheirShortcuts() {
        let model = pickerModel(commands(), defaults: freshDefaults())
        model.query = "voice"
        let titles = model.results.map(\.action.title)
        XCTAssertEqual(Set(titles), ["Voice note", "Spoken message", "Dictation", "Settings: Voice"])
        XCTAssertEqual(model.results.first { $0.id == "voiceNote" }?.action.shortcut, "⌥⌘V")
        XCTAssertEqual(model.results.first { $0.id == "dictation" }?.action.shortcut, "⌃⌥Space")
        XCTAssertNil(model.results.first { $0.id == "settings.voice" }?.action.shortcut)
    }

    func testUpDownMoveTheSelectionAndReturnRunsIt() {
        var ran: [String] = []
        var dismissed = 0
        let model = pickerModel(commands(ran: { ran.append($0) }), defaults: freshDefaults(), dismissed: { dismissed += 1 })
        model.query = "voice"
        XCTAssertEqual(model.selection, 0)
        model.move(1)
        XCTAssertEqual(model.selection, 1)
        model.move(-5)
        XCTAssertEqual(model.selection, 0, "stays on the first row")
        model.move(100)
        XCTAssertEqual(model.selection, model.results.count - 1, "stays on the last row")
        model.selection = 0
        model.run()
        XCTAssertEqual(ran, ["voiceNote"], "the best match runs")
        XCTAssertEqual(dismissed, 1)
    }

    func testEscClosesWithoutRunningAnything() {
        var ran: [String] = []
        var dismissed = 0
        let model = pickerModel(commands(ran: { ran.append($0) }), defaults: freshDefaults(), dismissed: { dismissed += 1 })
        model.query = "voice"
        model.cancel()
        XCTAssertEqual(dismissed, 1)
        XCTAssertTrue(ran.isEmpty)
    }

    func testActionsOfAFeatureThatIsOffAreHidden() {
        let off = Config()
        let ids = commands(off).map(\.id)
        XCTAssertFalse(ids.contains("voiceNote"))
        XCTAssertFalse(ids.contains("dictation"))
        XCTAssertFalse(ids.contains("meeting"))
        XCTAssertFalse(ids.contains("desktopAgent"))
        XCTAssertTrue(ids.contains("settings.voice"), "the Settings page is always there")
        XCTAssertTrue(ids.contains("settings.shortcuts"))
        XCTAssertEqual(commands().first { $0.id == "go.memory" }?.action.title, "Go to Memory")
        XCTAssertEqual(commands().first { $0.id == "go.memory" }?.action.shortcut, "⌘3")
    }

    func testTheLastRunActionComesFirstOnAnEmptyQueryAndBreaksTies() {
        let defaults = freshDefaults()
        let model = pickerModel(commands(), defaults: defaults)
        model.run(at: model.results.firstIndex { $0.id == "go.memory" })
        XCTAssertEqual(defaults.stringArray(forKey: ActionPickerModel.recentsKey), ["go.memory"])
        let again = pickerModel(commands(), defaults: defaults)
        XCTAssertEqual(again.results.first?.id, "go.memory", "S10: first on an empty query")
        again.query = "go to"
        XCTAssertEqual(again.results.first?.id, "go.memory", "S10: a recent match outranks one of equal score")
    }

    func testTheSettingsPagesAreListedAsActions() {
        let ids = Set(commands().map(\.id))
        for page in SettingsView.pages { XCTAssertTrue(ids.contains("settings.\(page.tag)"), page.tag) }
    }
}
