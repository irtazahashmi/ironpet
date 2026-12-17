import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// A feature that takes an API key. Each one has at most one saved key selected, and several features may select the same key.
package enum APIKeyUse: String, CaseIterable, Identifiable, Sendable {
    /// Transcription, spoken replies, meeting summaries and Telegram voice notes: they all talk to the one voice server.
    case voice
    case builtinAnthropic, builtinOpenAI, builtinOpenRouter
    /// The desktop agent's own key. With none selected it uses the built-in agent's key for the same provider.
    case desktopAgent
    /// The desktop agent's speech-to-text server. With none selected it uses the Voice key.
    case desktopSpeech
    case composio
    /// The Telegram bot token. Only Telegram uses it: no other feature's drop-down lists it.
    case telegram

    package var id: String { rawValue }

    package static func builtin(_ provider: BuiltinAgentProvider) -> APIKeyUse {
        switch provider {
        case .anthropic: return .builtinAnthropic
        case .openai: return .builtinOpenAI
        case .openrouter: return .builtinOpenRouter
        }
    }

    /// A feature whose key no other feature may use, and that may use no other feature's key.
    package var isPrivate: Bool { self == .telegram }

    /// How the confirmation before a removal names the feature.
    package var featureName: String {
        switch self {
        case .voice: return "Voice transcription and spoken replies"
        case .builtinAnthropic: return "Built-in agent (Anthropic)"
        case .builtinOpenAI: return "Built-in agent (OpenAI)"
        case .builtinOpenRouter: return "Built-in agent (OpenRouter)"
        case .desktopAgent: return "Desktop agent"
        case .desktopSpeech: return "Desktop agent speech to text"
        case .composio: return "Composio"
        case .telegram: return "Telegram"
        }
    }

    /// The title a key gets when ironpet moves an older key into the list, and when a remote client sets a key for this feature.
    package var defaultTitle: String {
        switch self {
        case .voice: return "Voice server"
        case .builtinAnthropic: return "Anthropic (built-in agent)"
        case .builtinOpenAI: return "OpenAI (built-in agent)"
        case .builtinOpenRouter: return "OpenRouter (built-in agent)"
        case .desktopAgent: return "Desktop agent"
        case .desktopSpeech: return "Desktop agent speech to text"
        case .composio: return "Composio"
        case .telegram: return "Telegram bot"
        }
    }

    /// Where earlier versions kept this feature's key. Nil for a feature that had none.
    fileprivate var legacy: (service: String, account: String)? {
        switch self {
        case .voice: return (VoiceKey.service, VoiceKey.account)
        case .builtinAnthropic: return (BuiltinAgentKeys.service, BuiltinAgentProvider.anthropic.rawValue)
        case .builtinOpenAI: return (BuiltinAgentKeys.service, BuiltinAgentProvider.openai.rawValue)
        case .builtinOpenRouter: return (BuiltinAgentKeys.service, BuiltinAgentProvider.openrouter.rawValue)
        case .desktopAgent, .desktopSpeech: return nil
        case .composio: return (ComposioCredentialStore.service, ComposioCredentialStore.account)
        case .telegram: return (TelegramToken.service, TelegramToken.account)
        }
    }
}

extension Config {
    /// The saved keys' ids and titles, and each feature's choice. Never a value: those live in the secret store.
    package struct APIKeyList: Codable, Equatable, Sendable {
        package struct Entry: Codable, Equatable, Identifiable, Sendable {
            package init(id: String, title: String) {
                self.id = id
                self.title = title
            }

            package var id: String
            package var title: String
        }

        package init(keys: [Entry] = [], selected: [String: String] = [:]) {
            self.keys = keys
            self.selected = selected
        }

        package var keys: [Entry] = []
        /// `APIKeyUse.rawValue` to a key's id.
        package var selected: [String: String] = [:]

        /// Trims titles, drops entries with no id or title or a repeated id or title, and drops a choice that names an unknown
        /// feature or a key that is not in the list.
        package func sanitized() -> APIKeyList {
            var seenIDs = Set<String>(), seenTitles = Set<String>()
            var kept: [Entry] = []
            for entry in keys {
                let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !entry.id.isEmpty, !title.isEmpty, seenIDs.insert(entry.id).inserted, seenTitles.insert(title.lowercased()).inserted else { continue }
                kept.append(Entry(id: entry.id, title: title))
            }
            let uses = Set(APIKeyUse.allCases.map(\.rawValue))
            return APIKeyList(keys: kept, selected: selected.filter { uses.contains($0.key) && seenIDs.contains($0.value) })
        }
    }
}

/// Holds `Config.apiKeys` for readers that are not on the main actor. `ConfigStore` keeps it equal to its config.
package final class APIKeyMirror: @unchecked Sendable { // `list` is touched only under `lock`.
    package init() {}

    private let lock = NSLock()
    private var list = Config.APIKeyList()

    package func get() -> Config.APIKeyList { lock.withLock { list } }
    package func set(_ new: Config.APIKeyList) { lock.withLock { list = new } }
}

/// Why a key was not saved. Each message says what to fix and never contains a key value.
package enum APIKeyError: LocalizedError, Equatable {
    case emptyTitle
    case emptyValue
    case duplicateTitle(String)
    case unknownKey
    case storeRefused

    package var errorDescription: String? {
        switch self {
        case .emptyTitle: return "Give the key a title."
        case .emptyValue: return "Paste the key itself. The value is empty."
        case .duplicateTitle(let title): return "A key titled \"\(title)\" already exists. Pick another title."
        case .unknownKey: return "That key is no longer in the list."
        case .storeRefused: return "The Keychain refused the key, so nothing was saved."
        }
    }
}

/// The result of moving the keys of earlier versions into the list.
package struct APIKeyMigration: Equatable, Sendable {
    package var migrated: [APIKeyUse] = []
    /// Features whose earlier key stays where it was, because the new copy could not be written, read back or recorded.
    package var failed: [APIKeyUse] = []
}

/// The list of saved API keys and which feature uses which. Values are in the secret store (service `ironpet.api-keys`, one account
/// per key id). `Config.apiKeys` holds ids and titles only. Reads work on any thread. Changes run on the main actor, where
/// `ConfigStore` lives.
package final class APIKeys: @unchecked Sendable { // Its fields are immutable. Every mutable piece is behind a lock or the main actor.
    package static let service = "ironpet.api-keys"

    @MainActor package init(secrets: any SecretStore, config: ConfigStore) {
        self.secrets = secrets
        self.config = config
        changes = ChangeSignal()
    }

    /// The list the Mac app's views read. `AppDelegate` sets it before a window opens.
    @MainActor package static var live = APIKeys.unsupported

    /// A list that finds no value and refuses every change, for owners the app has not wired yet.
    @MainActor package static var unsupported: APIKeys { APIKeys(secrets: UnsupportedSecretStore(), config: ConfigStore(memory: Config())) }

    private let secrets: any SecretStore
    private let config: ConfigStore
    /// Sends before each change, for views.
    package let changes: ChangeSignal
    /// Called after each change, for owners that cache a key's value (Composio's signed-in state).
    @MainActor package var didChange: (@MainActor () -> Void)?

    // MARK: Reading

    package var list: Config.APIKeyList { config.apiKeyMirror.get() }
    package var keys: [Config.APIKeyList.Entry] { list.keys }

    package func selectedID(for use: APIKeyUse) -> String? { list.selected[use.rawValue] }

    package func title(of id: String) -> String? { list.keys.first { $0.id == id }?.title }

    package func selectedTitle(for use: APIKeyUse) -> String? { selectedID(for: use).flatMap(title(of:)) }

    /// The value of the key `use` has selected, with no fallback to an older Keychain item.
    package func selectedValue(for use: APIKeyUse) -> String? {
        guard let id = selectedID(for: use) else { return nil }
        return secrets.text(service: Self.service, account: id)
    }

    /// The key `use` takes now. A feature with no selection falls back to the item an earlier version saved that has not moved yet,
    /// so a migration that failed leaves the feature working.
    package func value(for use: APIKeyUse) -> String? { selectedValue(for: use) ?? legacyValue(use) }

    /// The keys `use` may pick: for Telegram those no other feature uses, for any other feature those Telegram does not use.
    package func choices(for use: APIKeyUse) -> [Config.APIKeyList.Entry] {
        keys.filter { entry in
            let users = uses(of: entry.id)
            return use.isPrivate ? users.allSatisfy { $0 == use } : !users.contains(where: \.isPrivate)
        }
    }

    /// The value of the key `use` has selected, or the older item, read with the Keychain's prompt policy. Nil is "no key". A store
    /// that needs the user throws `SecretStoreError.interactionNeeded`, which is not "no key".
    package func read(_ use: APIKeyUse, allowingPrompt: Bool) throws -> String? {
        let data: Data?
        if let id = selectedID(for: use) {
            data = try secrets.get(service: Self.service, account: id, allowingPrompt: allowingPrompt)
        } else if let legacy = use.legacy, use != .composio {
            data = try secrets.get(service: legacy.service, account: legacy.account, allowingPrompt: allowingPrompt)
        } else {
            data = nil
        }
        guard let data else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// A key for display: prefix, bullets and the last 4 characters.
    package func masked(_ id: String) -> String? {
        secrets.text(service: Self.service, account: id).map(BuiltinAgentKeys.masked)
    }

    package func uses(of id: String) -> [APIKeyUse] {
        APIKeyUse.allCases.filter { list.selected[$0.rawValue] == id }
    }

    /// "Not used" or the feature names, for the list.
    package func usage(of id: String) -> String {
        let names = uses(of: id).map(\.featureName)
        return names.isEmpty ? "Not used" : names.joined(separator: ", ")
    }

    /// What the confirmation before a removal says. It names the features that use the key.
    package func removalPrompt(for id: String) -> String {
        let title = title(of: id) ?? "this key"
        let names = uses(of: id).map(\.featureName)
        if names.isEmpty { return "Remove \"\(title)\"? No feature uses it. ironpet deletes it from the Keychain." }
        let list = names.joined(separator: ", ")
        return "Remove \"\(title)\"? \(list) \(names.count == 1 ? "uses" : "use") it and will have no key selected until you pick another. ironpet deletes it from the Keychain."
    }

    /// Checks a new key. `except` is the id of a key being renamed, which may keep its own title.
    package static func validate(title: String, value: String?, in list: Config.APIKeyList, except id: String? = nil) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { throw APIKeyError.emptyTitle }
        if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw APIKeyError.emptyValue }
        if list.keys.contains(where: { $0.id != id && $0.title.lowercased() == title.lowercased() }) { throw APIKeyError.duplicateTitle(title) }
    }

    /// `base`, or `base 2`, `base 3` when the title is taken.
    package func uniqueTitle(_ base: String) -> String {
        let taken = Set(list.keys.map { $0.title.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: Changing

    /// Saves a new key and, with `use`, selects it for that feature. Nothing is saved when it throws.
    @MainActor
    @discardableResult
    package func add(title: String, value: String, use: APIKeyUse? = nil) throws -> Config.APIKeyList.Entry {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines), value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validate(title: title, value: value, in: list)
        let entry = Config.APIKeyList.Entry(id: UUID().uuidString.lowercased(), title: title)
        try write(value, id: entry.id)
        changing {
            config.update {
                $0.apiKeys.keys.append(entry)
                if let use { $0.apiKeys.selected[use.rawValue] = entry.id }
            }
        }
        return entry
    }

    @MainActor
    package func select(_ use: APIKeyUse, _ id: String?) {
        if let id, !choices(for: use).contains(where: { $0.id == id }) { return }
        changing { config.update { if let id { $0.apiKeys.selected[use.rawValue] = id } else { $0.apiKeys.selected[use.rawValue] = nil } } }
    }

    /// Replaces a key's value. Every feature that selects it uses the new value from the next request on.
    @MainActor
    package func replace(_ id: String, value: String) throws {
        guard title(of: id) != nil else { throw APIKeyError.unknownKey }
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { throw APIKeyError.emptyValue }
        try write(value, id: id)
        changing {}
    }

    @MainActor
    package func rename(_ id: String, to title: String) throws {
        guard self.title(of: id) != nil else { throw APIKeyError.unknownKey }
        try Self.validate(title: title, value: nil, in: list, except: id)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        changing { config.update { for index in $0.apiKeys.keys.indices where $0.apiKeys.keys[index].id == id { $0.apiKeys.keys[index].title = trimmed } } }
    }

    /// Deletes the key and its value. The features that used it have no key selected afterwards. Answers those features.
    @MainActor
    @discardableResult
    package func remove(_ id: String) -> [APIKeyUse] {
        let affected = uses(of: id)
        let removed = secrets.text(service: Self.service, account: id)
        // A store that cannot be read or written keeps the value. The entry then stays in the list, so the key is not orphaned.
        do { try secrets.delete(service: Self.service, account: id) } catch { return [] }
        changing {
            config.update {
                $0.apiKeys.keys.removeAll { $0.id == id }
                $0.apiKeys.selected = $0.apiKeys.selected.filter { $0.value != id }
            }
        }
        // An earlier item goes with the key only when it is the same key. A different one was never moved and stays.
        for use in affected where removed != nil && legacyValue(use) == removed { deleteLegacy(use) }
        return affected
    }

    /// For a client that sets one feature's key (the iPhone through the remote API, onboarding): the feature's own key gets the new
    /// value when no other feature shares it, and any other case makes a new key with the feature's default title. A blank value
    /// clears the feature. Returns false when the Keychain refused.
    @MainActor
    @discardableResult
    package func save(_ value: String, for use: APIKeyUse) -> Bool {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            clear(use)
            return true
        }
        do {
            if let id = selectedID(for: use), uses(of: id) == [use] {
                try replace(id, value: value)
            } else {
                try add(title: uniqueTitle(use.defaultTitle), value: value, use: use)
            }
            return true
        } catch {
            return false
        }
    }

    /// Deselects the feature's key, and deletes the key too when nothing else uses it.
    @MainActor
    package func clear(_ use: APIKeyUse) {
        if let id = selectedID(for: use) {
            select(use, nil)
            if uses(of: id).isEmpty { remove(id) }
        }
        deleteLegacy(use)
    }

    /// The same as `save` and `clear` for code that may run off the main thread. It does nothing and answers false off it.
    package func saveOnMain(_ value: String, for use: APIKeyUse) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { save(value, for: use) }
    }

    package func clearOnMain(_ use: APIKeyUse) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { clear(use) }
    }

    @MainActor
    private func changing(_ change: () -> Void) {
        changes.send()
        change()
        didChange?()
    }

    private func write(_ value: String, id: String) throws {
        do {
            try secrets.set(Data(value.utf8), service: Self.service, account: id)
        } catch {
            throw APIKeyError.storeRefused
        }
        // The new item counts only once it reads back.
        guard secrets.text(service: Self.service, account: id) == value else { throw APIKeyError.storeRefused }
    }

    // MARK: Earlier versions

    private func legacyValue(_ use: APIKeyUse) -> String? {
        guard let legacy = use.legacy else { return nil }
        if use == .composio {
            // Only a Composio API key moves. A browser sign-in stays in its own item.
            guard let data = try? secrets.get(service: legacy.service, account: legacy.account),
                  let credential = try? JSONDecoder().decode(ComposioCredential.self, from: data), credential.kind == .apiKey else { return nil }
            let secret = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            return secret.isEmpty ? nil : secret
        }
        return secrets.text(service: legacy.service, account: legacy.account)
    }

    private func deleteLegacy(_ use: APIKeyUse) {
        guard let legacy = use.legacy, use != .composio || legacyValue(use) != nil else { return }
        try? secrets.delete(service: legacy.service, account: legacy.account)
    }

    /// Moves the keys of earlier versions into the list and selects each where it was used. An earlier item is deleted only after the
    /// new item is written, read back, and recorded in the config. A failure leaves the earlier item alone and the feature keeps using
    /// it. Running it again finishes what is left and adds nothing twice.
    @MainActor
    package func migrate() async -> APIKeyMigration {
        let found: [(APIKeyUse, String)] = await Task.detached { [self] in
            APIKeyUse.allCases.compactMap { use in legacyValue(use).map { (use, $0) } }
        }.value
        var report = APIKeyMigration()
        for (use, value) in found {
            if selectedID(for: use) != nil {
                // Recorded by an earlier run that did not get to delete the old item.
                if selectedValue(for: use) == value { deleteLegacy(use) }
                continue
            }
            let id = "migrated-\(use.rawValue)"
            do { try write(value, id: id) } catch {
                report.failed.append(use)
                continue
            }
            let title = self.title(of: id) ?? uniqueTitle(use.defaultTitle)
            changing {
                config.update {
                    if !$0.apiKeys.keys.contains(where: { $0.id == id }) { $0.apiKeys.keys.append(.init(id: id, title: title)) }
                    $0.apiKeys.selected[use.rawValue] = id
                }
            }
            guard selectedID(for: use) == id, config.error == nil else {
                report.failed.append(use)
                continue
            }
            deleteLegacy(use)
            report.migrated.append(use)
        }
        return report
    }
}

#if canImport(Combine)

extension APIKeys: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
