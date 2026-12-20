import AppKit
import IronPetCore

/// A shortcut the main window handles itself, before the menus and the views see the key.
enum PanelShortcut: Equatable {
    case paste, find, actionPicker, toggleSidebar, sidebarRow(Int), textBigger
}

/// Which window shortcut a key press is, from the keys in `config`. The panel acts on the answer, so a rebound shortcut works and the
/// old keys do nothing.
enum PanelShortcuts {
    static func action(characters: String?, flags: NSEvent.ModifierFlags, config: Config, onChat: Bool) -> PanelShortcut? {
        let pressed = KeyCombo.Modifiers(flags)
        func matches(_ id: String) -> Bool {
            guard let combo = KeyboardShortcuts.combo(for: id, in: config), let characters else { return false }
            return combo.modifiers == pressed && combo.menuKey == characters.lowercased()
        }
        if matches("app.paste") { return .paste }
        if onChat, matches("chat.find") { return .find }
        if matches("window.actionPicker") { return .actionPicker }
        if matches("window.toggleSidebar") { return .toggleSidebar }
        if let configured = KeyboardShortcuts.sidebarModifiers(in: config), configured == pressed, let characters,
           characters.count == 1, let digit = Int(characters), (1...9).contains(digit) {
            return .sidebarRow(digit)
        }
        if matches("app.textBigger") { return .textBigger }
        return nil
    }
}
