import XCTest
@testable import IronPetCore
import IronPetKit

/// The saved API keys: the list the drop-downs read, adding, replacing, removing, the move from earlier versions' items.
/// Every value here is made up.
@MainActor
final class APIKeysTests: XCTestCase {
    /// A secret store that records what it was asked to do and can refuse writes to the key list.
    private final class FakeSecrets: SecretStore, @unchecked Sendable {
        private let inner = InMemorySecretStore()
        var refuseListWrites = false
        var dropListWrites = false
        /// Deletes of the items earlier versions saved are refused, as when the app dies before it removes them.
        var refuseLegacyDeletes = false
        func get(service: String, account: String) throws -> Data? { try inner.get(service: service, account: account) }
        func set(_ value: Data, service: String, account: String) throws {
            if service == APIKeys.service {
                if refuseListWrites { throw CocoaError(.fileWriteNoPermission) }
                if dropListWrites { return }
            }
            try inner.set(value, service: service, account: account)
        }
        func delete(service: String, account: String) throws {
            if refuseLegacyDeletes, service != APIKeys.service { throw CocoaError(.fileWriteNoPermission) }
            try inner.delete(service: service, account: account)
        }
    }

    private func make(_ secrets: SecretStore = FakeSecrets()) -> (APIKeys, ConfigStore, SecretStore) {
        let config = ConfigStore(memory: Config())
        return (APIKeys(secrets: secrets, config: config), config, secrets)
    }

    // MARK: S1, S2

    func testAnAddedKeyIsListedByTitleForEveryDropDown() async throws {
        let (keys, _, _) = make()
        try keys.add(title: "Work OpenAI", value: "sk-test-1111")
        XCTAssertEqual(keys.keys.map(\.title), ["Work OpenAI"])
        for use in APIKeyUse.allCases { XCTAssertNil(keys.selectedID(for: use), "adding alone selects nothing") }
    }

    func testAddingFromADropDownSelectsTheKeyThereAndListsIt() async throws {
        let (keys, _, _) = make()
        let entry = try keys.add(title: "Voice key", value: "sk-test-2222", use: .voice)
        XCTAssertEqual(keys.selectedID(for: .voice), entry.id)
        XCTAssertEqual(keys.selectedTitle(for: .voice), "Voice key")
        XCTAssertEqual(keys.value(for: .voice), "sk-test-2222")
        XCTAssertEqual(keys.keys.map(\.title), ["Voice key"])
        XCTAssertNil(keys.selectedID(for: .composio))
    }

    // MARK: S3

    func testReplacingAValueReachesEveryFeatureThatSharesTheKey() async throws {
        let (keys, _, _) = make()
        let entry = try keys.add(title: "Shared", value: "sk-test-old", use: .builtinOpenAI)
        keys.select(.desktopAgent, entry.id)
        XCTAssertEqual(keys.value(for: .builtinOpenAI), "sk-test-old")
        XCTAssertEqual(keys.value(for: .desktopAgent), "sk-test-old")
        try keys.replace(entry.id, value: "sk-test-new")
        XCTAssertEqual(keys.value(for: .builtinOpenAI), "sk-test-new")
        XCTAssertEqual(keys.value(for: .desktopAgent), "sk-test-new")
    }

    func testTheBuiltinAgentAndTheDesktopAgentReadTheSelectedKey() async throws {
        let secrets = FakeSecrets()
        let (keys, _, _) = make(secrets)
        let builtin = BuiltinAgentKeys(store: secrets, registry: keys)
        let entry = try keys.add(title: "Anthropic", value: "sk-ant-test-1", use: .builtinAnthropic)
        XCTAssertEqual(builtin.load(.anthropic), "sk-ant-test-1")
        XCTAssertEqual(builtin.desktopKey(.anthropic), "sk-ant-test-1", "no desktop key selected falls back to the built-in one")
        let own = try keys.add(title: "Desktop", value: "sk-ant-test-2", use: .desktopAgent)
        XCTAssertEqual(builtin.desktopKey(.anthropic), "sk-ant-test-2")
        XCTAssertEqual(builtin.load(.anthropic), "sk-ant-test-1")
        try keys.replace(own.id, value: "sk-ant-test-3")
        XCTAssertEqual(builtin.desktopKey(.anthropic), "sk-ant-test-3")
        _ = entry
    }

    func testComposioUsesTheSelectedKeyAsItsCredential() async throws {
        let secrets = FakeSecrets()
        let (keys, _, _) = make(secrets)
        let store = ComposioCredentialStore(store: secrets, keys: keys)
        XCTAssertNil(store.load())
        let entry = try keys.add(title: "Composio", value: "cmp-test-1", use: .composio)
        XCTAssertEqual(store.load()?.kind, .apiKey)
        XCTAssertEqual(store.load()?.secret, "cmp-test-1")
        try keys.replace(entry.id, value: "cmp-test-2")
        XCTAssertEqual(store.load()?.secret, "cmp-test-2")
    }

    // MARK: S4

    func testRemovingAKeyNamesTheFeaturesAndLeavesThemWithNoKey() async throws {
        let (keys, _, secrets) = make()
        let entry = try keys.add(title: "Shared", value: "sk-test-3333", use: .voice)
        keys.select(.builtinOpenAI, entry.id)
        XCTAssertEqual(keys.uses(of: entry.id), [.voice, .builtinOpenAI])
        let prompt = keys.removalPrompt(for: entry.id)
        XCTAssertTrue(prompt.contains("Voice transcription and spoken replies"), prompt)
        XCTAssertTrue(prompt.contains("Built-in agent (OpenAI)"), prompt)
        XCTAssertTrue(prompt.contains("\"Shared\""), prompt)
        XCTAssertFalse(prompt.contains("sk-test-3333"))
        XCTAssertEqual(keys.remove(entry.id), [.voice, .builtinOpenAI])
        XCTAssertNil(keys.selectedID(for: .voice))
        XCTAssertNil(keys.selectedID(for: .builtinOpenAI))
        XCTAssertNil(keys.value(for: .voice))
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertNil(try secrets.get(service: APIKeys.service, account: entry.id), "the value is deleted from the Keychain")
    }

    func testAKeyNothingUsesSaysSoWhenRemoved() async throws {
        let (keys, _, _) = make()
        let entry = try keys.add(title: "Spare", value: "sk-test-4444")
        XCTAssertTrue(keys.removalPrompt(for: entry.id).contains("No feature uses it"))
        XCTAssertEqual(keys.usage(of: entry.id), "Not used")
    }

    // MARK: S5

    func testMigrationMovesEveryEarlierKeyAndSelectsItWhereItWasUsed() async throws {
        let secrets = FakeSecrets()
        let legacyVoice = VoiceKey(store: secrets), legacyBuiltin = BuiltinAgentKeys(store: secrets)
        legacyVoice.save("sk-voice-test")
        legacyBuiltin.save("sk-ant-test", for: .anthropic)
        legacyBuiltin.save("sk-or-test", for: .openrouter)
        ComposioCredentialStore(store: secrets).save(ComposioCredential(kind: .apiKey, secret: "cmp-test"))
        let (keys, _, _) = make(secrets)
        let report = await keys.migrate()
        XCTAssertEqual(Set(report.migrated), [.voice, .builtinAnthropic, .builtinOpenRouter, .composio])
        XCTAssertTrue(report.failed.isEmpty)
        XCTAssertEqual(keys.value(for: .voice), "sk-voice-test")
        XCTAssertEqual(keys.selectedValue(for: .builtinAnthropic), "sk-ant-test")
        XCTAssertEqual(keys.selectedValue(for: .builtinOpenRouter), "sk-or-test")
        XCTAssertEqual(keys.selectedValue(for: .composio), "cmp-test")
        XCTAssertNil(keys.selectedID(for: .builtinOpenAI), "no earlier key, nothing selected")
        XCTAssertEqual(keys.keys.count, 4)
        XCTAssertEqual(keys.selectedTitle(for: .builtinAnthropic), "Anthropic (built-in agent)")
        XCTAssertNil(legacyVoice.load(), "the old items are gone once the new ones read back")
        XCTAssertNil(legacyBuiltin.load(.anthropic))
        XCTAssertNil(ComposioCredentialStore(store: secrets).load())
        // Through the wiring the app uses.
        XCTAssertEqual(BuiltinAgentKeys(store: secrets, registry: keys).load(.anthropic), "sk-ant-test")
        XCTAssertEqual(VoiceKey(store: secrets, keys: keys).load(), "sk-voice-test")
    }

    func testAFailedWriteKeepsTheEarlierKeyAndTheFeatureStillResolvesIt() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-test")
        secrets.refuseListWrites = true
        let (keys, config, _) = make(secrets)
        let report = await keys.migrate()
        XCTAssertEqual(report.failed, [.voice])
        XCTAssertTrue(report.migrated.isEmpty)
        XCTAssertEqual(secrets.text(service: VoiceKey.service, account: VoiceKey.account), "sk-voice-test", "the old item stays")
        XCTAssertTrue(config.config.apiKeys.keys.isEmpty)
        XCTAssertEqual(VoiceKey(store: secrets, keys: keys).load(), "sk-voice-test", "the feature falls back to the old item")
    }

    func testAWriteThatDoesNotReadBackKeepsTheEarlierKey() async throws {
        let secrets = FakeSecrets()
        BuiltinAgentKeys(store: secrets).save("sk-test-openai", for: .openai)
        secrets.dropListWrites = true
        let (keys, _, _) = make(secrets)
        let report = await keys.migrate()
        XCTAssertEqual(report.failed, [.builtinOpenAI])
        XCTAssertEqual(BuiltinAgentKeys(store: secrets).load(.openai), "sk-test-openai")
    }

    func testMigratingAgainAfterAFailureFinishesWithoutDuplicates() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-test")
        BuiltinAgentKeys(store: secrets).save("sk-ant-test", for: .anthropic)
        let (keys, _, _) = make(secrets)
        secrets.refuseListWrites = true
        let first = await keys.migrate()
        XCTAssertEqual(Set(first.failed), [.voice, .builtinAnthropic])
        secrets.refuseListWrites = false
        let second = await keys.migrate()
        XCTAssertEqual(Set(second.migrated), [.voice, .builtinAnthropic])
        let third = await keys.migrate()
        XCTAssertEqual(third, APIKeyMigration(), "a rerun finds nothing left")
        XCTAssertEqual(keys.keys.count, 2)
        XCTAssertEqual(Set(keys.keys.map(\.title)).count, 2)
        XCTAssertEqual(keys.value(for: .voice), "sk-voice-test")
    }

    func testARunThatCrashedBeforeDeletingTheOldItemFinishesAndAddsNothing() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-test")
        let (keys, _, _) = make(secrets)
        _ = await keys.migrate()
        // The earlier version's item comes back, as if the delete had failed.
        _ = secrets.save(text: "sk-voice-test", service: VoiceKey.service, account: VoiceKey.account)
        let report = await keys.migrate()
        XCTAssertTrue(report.migrated.isEmpty)
        XCTAssertEqual(keys.keys.count, 1)
        XCTAssertNil(secrets.text(service: VoiceKey.service, account: VoiceKey.account))
    }

    func testACrashBetweenTheConfigWriteAndTheOldItemDeleteLosesNothingAndAddsNothing() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-test")
        BuiltinAgentKeys(store: secrets).save("sk-ant-test", for: .anthropic)
        let (keys, config, _) = make(secrets)
        // The new copies are written, read back and recorded in the config. Then the process dies before it deletes the old items.
        secrets.refuseLegacyDeletes = true
        _ = await keys.migrate()
        XCTAssertEqual(secrets.text(service: VoiceKey.service, account: VoiceKey.account), "sk-voice-test", "the old item is still there")
        XCTAssertEqual(keys.selectedValue(for: .voice), "sk-voice-test")
        // The next run starts with the same config and Keychain.
        secrets.refuseLegacyDeletes = false
        let restarted = APIKeys(secrets: secrets, config: config)
        let report = await restarted.migrate()
        XCTAssertTrue(report.migrated.isEmpty, "the keys were recorded by the earlier run")
        XCTAssertTrue(report.failed.isEmpty)
        XCTAssertEqual(restarted.keys.count, 2, "nothing is added twice")
        XCTAssertNil(secrets.text(service: VoiceKey.service, account: VoiceKey.account), "the rerun finishes the delete")
        XCTAssertNil(BuiltinAgentKeys(store: secrets).load(.anthropic))
        XCTAssertEqual(restarted.value(for: .voice), "sk-voice-test")
        XCTAssertEqual(restarted.value(for: .builtinAnthropic), "sk-ant-test")
    }

    func testAMigratedKeyThatTheUserChangedKeepsTheOlderItem() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-test")
        let (keys, _, _) = make(secrets)
        _ = await keys.migrate()
        try keys.replace(try XCTUnwrap(keys.selectedID(for: .voice)), value: "sk-voice-newer")
        _ = secrets.save(text: "sk-voice-test", service: VoiceKey.service, account: VoiceKey.account)
        _ = await keys.migrate()
        XCTAssertEqual(secrets.text(service: VoiceKey.service, account: VoiceKey.account), "sk-voice-test", "a value that differs is never deleted")
        XCTAssertEqual(keys.value(for: .voice), "sk-voice-newer")
    }

    func testRemovingAKeyKeepsAnEarlierItemThatWasNeverMoved() async throws {
        let secrets = FakeSecrets()
        VoiceKey(store: secrets).save("sk-voice-old")
        let (keys, _, _) = make(secrets)
        let added = try keys.add(title: "Work", value: "sk-voice-work", use: .voice)
        keys.remove(added.id)
        XCTAssertEqual(secrets.text(service: VoiceKey.service, account: VoiceKey.account), "sk-voice-old", "a different earlier key is never deleted")
    }

    func testABrowserSignInIsNotMovedIntoTheList() async throws {
        let secrets = FakeSecrets()
        ComposioCredentialStore(store: secrets).save(ComposioCredential(kind: .signIn, secret: "access-test", refreshToken: "refresh-test"))
        let (keys, _, _) = make(secrets)
        let report = await keys.migrate()
        XCTAssertTrue(report.migrated.isEmpty)
        XCTAssertTrue(keys.keys.isEmpty)
        XCTAssertEqual(ComposioCredentialStore(store: secrets, keys: keys).load()?.kind, .signIn)
    }

    // MARK: S6

    func testTheConfigHoldsIdsAndTitlesNeverAValue() async throws {
        let (keys, config, _) = make()
        try keys.add(title: "Work", value: "sk-secret-value-9999", use: .voice)
        let json = String(decoding: try JSONEncoder().encode(config.config), as: UTF8.self)
        XCTAssertFalse(json.contains("sk-secret-value-9999"))
        XCTAssertTrue(json.contains("Work"))
        for error in [APIKeyError.emptyTitle, .emptyValue, .duplicateTitle("Work"), .unknownKey, .storeRefused] {
            XCTAssertFalse((error.errorDescription ?? "").contains("sk-secret"))
        }
        XCTAssertFalse(keys.removalPrompt(for: keys.keys[0].id).contains("sk-secret-value-9999"))
    }

    // MARK: S7

    func testValidationRefusesAnEmptyTitleAnEmptyValueAndADuplicateAndSavesNothing() async throws {
        let (keys, config, secrets) = make()
        try keys.add(title: "Work", value: "sk-test-5555")
        XCTAssertThrowsError(try keys.add(title: "  ", value: "sk-test-6666")) { XCTAssertEqual($0 as? APIKeyError, .emptyTitle) }
        XCTAssertThrowsError(try keys.add(title: "Home", value: " \n")) { XCTAssertEqual($0 as? APIKeyError, .emptyValue) }
        XCTAssertThrowsError(try keys.add(title: " work ", value: "sk-test-7777")) { XCTAssertEqual($0 as? APIKeyError, .duplicateTitle("work")) }
        XCTAssertEqual(keys.keys.map(\.title), ["Work"])
        XCTAssertEqual(config.config.apiKeys.keys.count, 1)
        XCTAssertEqual(APIKeyError.emptyTitle.errorDescription, "Give the key a title.")
        XCTAssertEqual(APIKeyError.duplicateTitle("work").errorDescription, "A key titled \"work\" already exists. Pick another title.")
        let id = try XCTUnwrap(keys.keys.first?.id)
        XCTAssertThrowsError(try keys.replace(id, value: "")) { XCTAssertEqual($0 as? APIKeyError, .emptyValue) }
        XCTAssertEqual(secrets.text(service: APIKeys.service, account: id), "sk-test-5555")
        try keys.rename(id, to: "Work")
    }

    func testAStoreThatRefusesSavesNothing() async throws {
        let secrets = FakeSecrets()
        secrets.refuseListWrites = true
        let (keys, _, _) = make(secrets)
        XCTAssertThrowsError(try keys.add(title: "Work", value: "sk-test-8888")) { XCTAssertEqual($0 as? APIKeyError, .storeRefused) }
        XCTAssertTrue(keys.keys.isEmpty)
    }

    // MARK: S8 and setting a key for one feature

    func testSettingAFeatureKeyReplacesItsOwnKeyAndNeverTheSharedOne() async throws {
        let (keys, _, _) = make()
        XCTAssertTrue(keys.save("sk-test-a", for: .voice))
        let first = try XCTUnwrap(keys.selectedID(for: .voice))
        XCTAssertTrue(keys.save("sk-test-b", for: .voice))
        XCTAssertEqual(keys.selectedID(for: .voice), first, "its own key is replaced")
        XCTAssertEqual(keys.keys.count, 1)
        keys.select(.builtinOpenAI, first)
        XCTAssertTrue(keys.save("sk-test-c", for: .voice))
        XCTAssertNotEqual(keys.selectedID(for: .voice), first, "a shared key is not changed under the other feature")
        XCTAssertEqual(keys.value(for: .builtinOpenAI), "sk-test-b")
        XCTAssertEqual(keys.value(for: .voice), "sk-test-c")
        XCTAssertEqual(Set(keys.keys.map(\.title)).count, keys.keys.count)
    }

    func testClearingAFeatureRemovesItsOwnKeyOnly() async throws {
        let (keys, _, _) = make()
        XCTAssertTrue(keys.save("sk-test-a", for: .voice))
        keys.clear(.voice)
        XCTAssertTrue(keys.keys.isEmpty)
        let shared = try keys.add(title: "Shared", value: "sk-test-d", use: .voice)
        keys.select(.builtinOpenAI, shared.id)
        keys.clear(.voice)
        XCTAssertEqual(keys.keys.count, 1)
        XCTAssertEqual(keys.value(for: .builtinOpenAI), "sk-test-d")
    }

    func testTheSettingsHandlersOfThePhoneKeepWorkingThroughTheStructs() async throws {
        let secrets = FakeSecrets()
        let (keys, _, _) = make(secrets)
        XCTAssertTrue(BuiltinAgentKeys(store: secrets, registry: keys).save("sk-test-e", for: .openai))
        XCTAssertTrue(BuiltinAgentKeys(store: secrets, registry: keys).isSet(.openai))
        XCTAssertEqual(keys.selectedTitle(for: .builtinOpenAI), "OpenAI (built-in agent)")
        BuiltinAgentKeys(store: secrets, registry: keys).delete(.openai)
        XCTAssertFalse(BuiltinAgentKeys(store: secrets, registry: keys).isSet(.openai))
        XCTAssertTrue(VoiceKey(store: secrets, keys: keys).save("sk-test-f"))
        XCTAssertTrue(VoiceKey(store: secrets, keys: keys).isSet)
    }

    func testConfigSanitizingDropsAChoiceThatNamesAMissingKeyOrFeature() async {
        var list = Config.APIKeyList(keys: [.init(id: "a", title: " One "), .init(id: "a", title: "Two"), .init(id: "b", title: "one"), .init(id: "c", title: "")],
                                     selected: ["voice": "a", "composio": "zzz", "unknown": "a"])
        list = list.sanitized()
        XCTAssertEqual(list.keys, [.init(id: "a", title: "One")])
        XCTAssertEqual(list.selected, ["voice": "a"])
    }

    // MARK: Telegram (S17)

    func testTheTelegramTokenIsListedWithTelegramAndOfferedOnlyToTelegram() async throws {
        let secrets = FakeSecrets()
        let (keys, _, _) = make(secrets)
        let token = TelegramToken(secrets: secrets, keys: keys)
        XCTAssertTrue(token.save("123:telegram-test"))
        let id = try XCTUnwrap(keys.selectedID(for: .telegram))
        XCTAssertEqual(keys.title(of: id), "Telegram bot")
        XCTAssertEqual(keys.usage(of: id), "Telegram")
        let other = try keys.add(title: "OpenAI", value: "sk-test-open", use: .builtinOpenAI)
        for use in APIKeyUse.allCases where use != .telegram {
            XCTAssertFalse(keys.choices(for: use).contains { $0.id == id }, "\(use) must not list the bot token")
        }
        XCTAssertEqual(keys.choices(for: .telegram).map(\.id), [id], "Telegram lists no key another feature uses")
        keys.select(.voice, id)
        XCTAssertNil(keys.selectedID(for: .voice), "the logic refuses it too, not only the drop-down")
        keys.select(.telegram, other.id)
        XCTAssertEqual(keys.selectedID(for: .telegram), id)
        guard case .found(let value) = token.read(allowingPrompt: false) else { return XCTFail("the token is found") }
        XCTAssertEqual(value, "123:telegram-test")
    }

    func testTheTelegramTokenOfAnEarlierVersionMovesAndStaysSelected() async throws {
        let secrets = FakeSecrets()
        XCTAssertTrue(secrets.save(text: "123:old-token", service: TelegramToken.service, account: TelegramToken.account))
        let (keys, _, _) = make(secrets)
        let token = TelegramToken(secrets: secrets, keys: keys)
        guard case .found(let before) = token.read(allowingPrompt: false) else { return XCTFail("found before the move") }
        XCTAssertEqual(before, "123:old-token")
        let report = await keys.migrate()
        XCTAssertEqual(report.migrated, [.telegram])
        XCTAssertEqual(keys.selectedTitle(for: .telegram), "Telegram bot")
        guard case .found(let after) = token.read(allowingPrompt: false) else { return XCTFail("found after the move") }
        XCTAssertEqual(after, "123:old-token")
        XCTAssertNil(secrets.text(service: TelegramToken.service, account: TelegramToken.account))
    }

    func testALockedKeychainIsNotNoTelegramToken() async throws {
        struct Locked: SecretStore {
            func get(service: String, account: String) throws -> Data? { throw SecretStoreError.interactionNeeded }
            func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? { throw SecretStoreError.interactionNeeded }
            func set(_ value: Data, service: String, account: String) throws {}
            func delete(service: String, account: String) throws {}
        }
        let (keys, _, _) = make(Locked())
        guard case .interactionNeeded = TelegramToken(secrets: Locked(), keys: keys).read(allowingPrompt: false) else { return XCTFail("locked, not missing") }
    }
}
