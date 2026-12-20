import AppKit
import Carbon
import Combine
import IronPetCore
import SwiftUI

extension KeyCombo.Modifiers {
    /// The AppKit flags, for menu items and for comparing with an event.
    var appKit: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.control) { flags.insert(.control) }
        if contains(.option) { flags.insert(.option) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.command) { flags.insert(.command) }
        return flags
    }

    var swiftUI: SwiftUI.EventModifiers {
        var flags: SwiftUI.EventModifiers = []
        if contains(.control) { flags.insert(.control) }
        if contains(.option) { flags.insert(.option) }
        if contains(.shift) { flags.insert(.shift) }
        if contains(.command) { flags.insert(.command) }
        return flags
    }

    /// The modifiers held in `flags`, ignoring caps lock, the numeric pad and the function key bit that arrow keys carry.
    init(_ flags: NSEvent.ModifierFlags) {
        var result: KeyCombo.Modifiers = []
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.command) { result.insert(.command) }
        self = result
    }
}

extension KeyCombo.Modifiers {
    /// Carbon's flags, for registering a global key.
    var carbon: Int {
        var flags = 0
        if contains(.control) { flags |= controlKey }
        if contains(.option) { flags |= optionKey }
        if contains(.shift) { flags |= shiftKey }
        if contains(.command) { flags |= cmdKey }
        return flags
    }
}

extension KeyCombo {
    /// The key code and Carbon modifiers, for registering a global key. Unlike `Shortcut(text)` it takes bare keys like Esc.
    var carbon: Shortcut? { Shortcut.keyCode(named: key).map { Shortcut(keyCode: $0, modifiers: modifiers.carbon) } }

    /// The character a menu item's `keyEquivalent` takes: the letter, digit or punctuation itself, or the special key's character.
    var menuKey: String {
        switch key {
        case "return": return "\r"
        case "escape": return "\u{1b}"
        case "tab": return "\t"
        case "space": return " "
        case "up": return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "down": return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "left": return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "right": return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        default:
            if key.count > 1, key.hasPrefix("f"), let number = Int(key.dropFirst()), (1...12).contains(number) {
                return String(UnicodeScalar(NSF1FunctionKey + number - 1)!)
            }
            return key.count == 1 ? key : ""
        }
    }

    /// The SwiftUI key, or nil for a key SwiftUI cannot name (the ISO and JIS extras).
    var keyEquivalent: KeyEquivalent? {
        let text = menuKey
        guard let first = text.first, text.count == 1 else { return nil }
        return KeyEquivalent(first)
    }

    var keyboardShortcut: KeyboardShortcut? {
        keyEquivalent.map { KeyboardShortcut($0, modifiers: modifiers.swiftUI) }
    }

    /// Whether a key press is this combination. It compares the key code, so the keyboard layout does not matter.
    func matches(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard let code = Shortcut.keyCode(named: key) else { return false }
        return Int(keyCode) == code && Modifiers(flags) == modifiers
    }

    func matches(_ event: NSEvent) -> Bool { matches(keyCode: event.keyCode, flags: event.modifierFlags) }
}

/// Reads the keyboard shortcut catalogue (`KeyboardShortcuts`) for the handlers in the app. Every shortcut handler asks here for its keys
/// instead of holding a literal, so Settings → Keyboard shortcuts changes them. While a row records a new shortcut, every handler is
/// suspended, so the keys being recorded do not run their old action.
@MainActor
enum ShortcutKeys {
    /// True while Settings records a shortcut. Handlers that read the catalogue answer "no keys" while it is true.
    private(set) static var suspended = false {
        didSet { if suspended != oldValue { suspension.send(suspended) } }
    }

    static let suspension = PassthroughSubject<Bool, Never>()

    static func suspend(_ on: Bool) { suspended = on }

    static func combo(_ id: String, _ settings: SettingsAPI? = nil) -> KeyCombo? {
        if suspended { return nil }
        return KeyboardShortcuts.combo(for: id, in: (settings ?? .live).config)
    }

    static func matches(_ id: String, _ event: NSEvent, _ settings: SettingsAPI? = nil) -> Bool {
        combo(id, settings)?.matches(event) ?? false
    }

    /// How the keys print in a tooltip or a row: "⌘N", or "Off".
    static func display(_ id: String, _ settings: SettingsAPI? = nil) -> String {
        KeyboardShortcuts.display(for: id, in: (settings ?? .live).config)
    }

    /// A global key for catalogue row `id`, held while it lives, or nil when the row is off. The While listening keys use this: they are
    /// registered only for as long as something is listening, so no other app loses them the rest of the time.
    static func hotKey(_ id: String, hotKeyID: UInt32, _ settings: SettingsAPI? = nil, handler: @escaping () -> Void) -> HotKey? {
        guard let shortcut = KeyboardShortcuts.combo(for: id, in: (settings ?? .live).config)?.carbon else { return nil }
        return HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, id: hotKeyID, handler: handler)
    }

    /// The keys for a tooltip or label, or nil when the shortcut is off.
    static func label(_ id: String, _ settings: SettingsAPI? = nil) -> String? {
        let text = display(id, settings)
        return text == "Off" ? nil : text
    }

    /// Sets a menu item's keys from the catalogue. An off shortcut, or one being recorded, leaves the item without keys.
    static func apply(_ id: String, to item: NSMenuItem, _ settings: SettingsAPI? = nil) {
        guard let combo = combo(id, settings) else {
            if !item.keyEquivalent.isEmpty { item.keyEquivalent = "" }
            if !item.keyEquivalentModifierMask.isEmpty { item.keyEquivalentModifierMask = [] }
            item.identifier = NSUserInterfaceItemIdentifier(id)
            return
        }
        let key = id == "app.textBigger" ? textBiggerKey(combo) : combo.menuKey
        if item.keyEquivalent != key { item.keyEquivalent = key }
        if item.keyEquivalentModifierMask != combo.modifiers.appKit { item.keyEquivalentModifierMask = combo.modifiers.appKit }
        item.identifier = NSUserInterfaceItemIdentifier(id)
    }

    /// A menu item that follows catalogue row `id`: it gets the row's keys now and in every `sync`.
    static func bind(_ item: NSMenuItem, to id: String, _ settings: SettingsAPI? = nil) {
        item.identifier = NSUserInterfaceItemIdentifier(id)
        apply(id, to: item, settings)
    }

    /// Updates the keys of every bound item in the menu and its submenus. Items that already have the right keys are not touched.
    static func sync(_ menu: NSMenu, _ settings: SettingsAPI? = nil) {
        for item in menu.items {
            if let id = item.identifier?.rawValue, KeyboardShortcuts.row(id) != nil { apply(id, to: item, settings) }
            if let submenu = item.submenu { sync(submenu, settings) }
        }
    }

    /// The menu key for the Make Text Bigger row. A plus on the menu shows ⌘+ and takes ⌘= too, so the default keeps its "+".
    static func textBiggerKey(_ combo: KeyCombo) -> String {
        combo.text == "cmd+=" ? "+" : combo.menuKey
    }
}

/// Applies the catalogue's keys to a view as a SwiftUI keyboard shortcut, and updates when they change.
private struct CatalogShortcut: ViewModifier {
    let id: String
    @ObservedObject private var settings = SettingsAPI.live
    @State private var suspended = ShortcutKeys.suspended

    func body(content: Content) -> some View {
        Group {
            if !suspended, let shortcut = KeyboardShortcuts.combo(for: id, in: settings.config)?.keyboardShortcut {
                content.keyboardShortcut(shortcut)
            } else {
                content
            }
        }
        .onReceive(ShortcutKeys.suspension) { suspended = $0 }
    }
}

extension View {
    /// The keyboard shortcut of a catalogue row. No shortcut while the row is off.
    func catalogShortcut(_ id: String) -> some View { modifier(CatalogShortcut(id: id)) }
}
