import Foundation
#if canImport(Combine)
import Combine
#endif

/// A JSON merge patch (RFC 7386) over the settings: objects merge, any other value replaces, `null` restores the default.
package struct PatchSettingsRequest: Codable, Equatable {
    package init(patch: String) {
        self.patch = patch
    }

    package var patch: String
}

/// The settings in `config.json`: get, patch, and the `settings.changed` event. Every client changes settings through
/// the one validation path (`Config.sanitized`), so no client can store a value another would reject.
///
/// This is an `ObservableObject` on Apple platforms, so the Settings pages redraw when a setting changes, here or by a hand edit of the file.
@MainActor
package final class SettingsAPI {
    /// Fires before anything this API reads changes.
    package let changes = ChangeSignal()
    /// The running app's settings, for views deep in the tree that read one value. `IronPetAPI` sets it to its own, so there is
    /// one instance.
    package static var live = SettingsAPI(store: .shared)

    private let store: ConfigStore
    private var forwarding: [ChangeToken] = []

    package init(store: ConfigStore) {
        self.store = store
        forwarding = [
            store.changes.observe { [weak self] in self?.changes.send() },
        ]
    }

    package var config: Config { store.config }
    /// Why `config.json` could not be read or saved, when it could not.
    package var error: String? { store.error }

    package func get() -> Config { store.config }

    /// Applies a merge patch. The whole patch is checked first: a key that is not a setting, or a value of the wrong type, changes nothing.
    @discardableResult
    package func patch(_ request: PatchSettingsRequest) throws -> Config {
        guard let patch = (try? JSONSerialization.jsonObject(with: Data(request.patch.utf8))) as? [String: Any] else {
            throw APIError.invalid("the patch must be a JSON object")
        }
        let current: [String: Any]
        let defaults: [String: Any]
        do {
            current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.config)) as? [String: Any] ?? [:]
            defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any] ?? [:]
        } catch {
            throw APIError.failed(error.localizedDescription)
        }
        if let unknown = Self.unknownKey(patch, in: current) { throw APIError.invalid("\"\(unknown)\" is not a setting") }
        let merged = Self.apply(patch, to: current, defaults: defaults)
        let next: Config
        do {
            next = try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: merged)).sanitized()
        } catch {
            throw APIError.invalid(Config.describe(error))
        }
        store.update { $0 = next }
        if let reason = store.error, store.config != next { throw APIError.failed(reason) }
        return store.config
    }

    /// The same change as `patch`, written as Swift for the Settings pages. It takes the same validation and event.
    package func update(_ change: (inout Config) -> Void) { store.update(change) }

    /// Strictly validates and applies one dotted setting key (e.g. `desktopControl.agentEndPauseSeconds`).
    /// Rejects invalid types, out-of-range numbers, unknown enums, and unknown keys without changing anything.
    @discardableResult
    package func set(key: String, value: Any) throws -> Config {
        try set([(key, value)])
    }

    /// Validates each change in order, each on top of the one before, and saves them together. One that fails changes nothing, and its
    /// error is the validator's message.
    @discardableResult
    package func set(_ changes: [(key: String, value: Any)]) throws -> Config {
        var next = store.config
        for change in changes { next = try SettingsCatalog.validate(key: change.key, value: change.value, current: next) }
        guard next != store.config else { return store.config }
        store.update { $0 = next }
        if let reason = store.error, store.config != next { throw APIError.failed(reason) }
        return store.config
    }

    /// Picks up a hand edit of `config.json` now instead of at the next check.
    package func reloadIfChanged() { store.reloadIfChanged() }

    // MARK: Merge patch

    /// The first path in `patch` that names no setting, such as `voice.nope`.
    private static func unknownKey(_ patch: [String: Any], in current: [String: Any], prefix: String = "") -> String? {
        for (key, value) in patch {
            guard let existing = current[key] else {
                // A key the encoder left out: an optional setting that is unset. It is valid only if it is one the config declares.
                if Config.optionalKeys.contains(prefix + key) { continue }
                return prefix + key
            }
            if let nested = value as? [String: Any], let base = existing as? [String: Any],
               let unknown = unknownKey(nested, in: base, prefix: prefix + key + ".") { return unknown }
        }
        return nil
    }

    private static func apply(_ patch: [String: Any], to base: [String: Any], defaults: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in patch {
            if value is NSNull {
                result[key] = defaults[key]
            } else if let nested = value as? [String: Any], let old = base[key] as? [String: Any] {
                result[key] = apply(nested, to: old, defaults: defaults[key] as? [String: Any] ?? [:])
            } else {
                result[key] = value
            }
        }
        return result
    }
}

#if canImport(Combine)

extension SettingsAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
