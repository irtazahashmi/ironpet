import Foundation
import IronPetCore

/// The ten global shortcuts of `Config.Hotkeys`, registered with the system. `refresh()` releases every key and registers the ones the
/// config asks for now, so a changed shortcut takes effect at once and the old keys stop working.
@MainActor
final class GlobalHotKeys {
    /// Registers one key. The returned object unregisters it when released; nil when the system refused.
    typealias Registrar = (_ shortcut: Shortcut, _ id: UInt32, _ onRelease: (() -> Void)?, _ handler: @escaping () -> Void) -> AnyObject?

    static let systemRegistrar: Registrar = { shortcut, id, onRelease, handler in
        let hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, id: id, onRelease: onRelease.map { release in
            { MainActor.assumeIsolated { release() } }
        }, handler: { MainActor.assumeIsolated { handler() } })
        return hotKey.isRegistered ? hotKey : nil
    }

    struct Entry {
        /// The catalogue id, which is the `Config.Hotkeys` field name.
        let name: String
        let hotKeyID: UInt32
        /// The shortcut text to register for this config, or nil when its feature is off or the shortcut is cleared.
        let text: (Config) -> String?
        var onRelease: (() -> Void)?
        let handler: () -> Void
    }

    private let registrar: Registrar
    private let settings: SettingsAPI
    private let entries: [Entry]
    private var held: [AnyObject] = []
    private var token: ChangeToken?
    private var applied: Config?
    /// The texts of shortcuts the system would not register (taken by another app) or that do not parse.
    private(set) var failed: Set<String> = []
    /// Runs after each refresh with the Fn choice for dictation, which is read by the key detector rather than registered.
    var onRefresh: ((_ failed: Set<String>, _ config: Config?) -> Void)?

    init(settings: SettingsAPI, entries: [Entry], registrar: @escaping Registrar = GlobalHotKeys.systemRegistrar) {
        self.settings = settings
        self.entries = entries
        self.registrar = registrar
    }

    /// Registers again whenever a shortcut, or a switch that gates one, changes.
    func startObserving() {
        token = settings.changes.observe { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshIfChanged() } }
        }
    }

    private func refreshIfChanged() {
        let config = settings.config
        guard !isSuspended, let applied else { return refresh() }
        if config.hotkeys != applied.hotkeys || config.voice.enabled != applied.voice.enabled
            || config.meetings.enabled != applied.meetings.enabled || config.desktopControl.enabled != applied.desktopControl.enabled {
            refresh()
        }
    }

    private(set) var isSuspended = false

    /// Releases every key while a shortcut is recorded, so pressing the current one records it. `false` registers them again.
    func suspend(_ on: Bool) {
        isSuspended = on
        if on {
            held = []
            applied = nil
            onRefresh?([], nil)
        } else {
            refresh()
        }
    }

    func refresh() {
        held = [] // Unregister first: the same combination can't be registered twice.
        let config = settings.config
        applied = config
        guard !isSuspended else { return }
        var failed: Set<String> = []
        for entry in entries {
            guard let text = entry.text(config) else { continue }
            guard let shortcut = Shortcut(text) else {
                // "fn" is the dictation key detector's, not a key to register.
                if text.lowercased() != FnDictationTrigger.configValue { failed.insert(text) }
                continue
            }
            if let key = registrar(shortcut, entry.hotKeyID, entry.onRelease, entry.handler) { held.append(key) } else { failed.insert(text) }
        }
        self.failed = failed
        onRefresh?(failed, config)
    }
}
