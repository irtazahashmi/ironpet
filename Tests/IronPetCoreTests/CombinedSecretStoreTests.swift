import XCTest
@testable import IronPetCore
import IronPetKit

/// The one Keychain item behind every secret: read once, one prompt, no write without a read, and a migration that cannot lose a
/// secret. Every value is made up.
final class CombinedSecretStoreTests: XCTestCase {
    /// A fake Keychain. `needsUser` makes a read that forbids a prompt throw `interactionNeeded`, as after an update. A read that
    /// allows a prompt then asks the fake user, who answers `userAllows`.
    private final class FakeKeychain: SecretStore, @unchecked Sendable { // Everything is touched only under `lock`.
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        private var reads: [String: Int] = [:]
        private var promptCount = 0
        private var sets = 0
        var needsUser = false
        var userAllows = true
        var failSets = false
        /// Writes from this many accepted writes on are refused, as when the app dies between two writes.
        var failSetsFrom: Int?
        /// Writes are accepted but never stored, so a read back differs.
        var dropWrites = false
        var failDeletes = false
        var readDelay: TimeInterval = 0

        func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }

        func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
            let key = "\(service)\u{0}\(account)"
            if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
            return try lock.withLock {
                reads[key, default: 0] += 1
                if needsUser {
                    if !allowingPrompt { throw SecretStoreError.interactionNeeded }
                    promptCount += 1
                    if !userAllows { throw SecretStoreError.denied }
                }
                return items[key]
            }
        }

        func set(_ value: Data, service: String, account: String) throws {
            try lock.withLock {
                if failSets || (failSetsFrom.map { sets >= $0 } ?? false) { throw CocoaError(.fileWriteNoPermission) }
                sets += 1
                if !dropWrites { items["\(service)\u{0}\(account)"] = value }
            }
        }

        func delete(service: String, account: String) throws {
            try lock.withLock {
                if failDeletes { throw CocoaError(.fileWriteNoPermission) }
                items["\(service)\u{0}\(account)"] = nil
            }
        }

        func accounts(service: String) throws -> [String] {
            lock.withLock { items.keys.compactMap { k in
                let p = k.components(separatedBy: "\u{0}")
                return p[0] == service ? p[1] : nil
            }.sorted() }
        }

        func put(_ text: String, _ service: String, _ account: String) { lock.withLock { items["\(service)\u{0}\(account)"] = Data(text.utf8) } }
        func raw(_ service: String, _ account: String) -> Data? { lock.withLock { items["\(service)\u{0}\(account)"] } }
        func readCount(_ service: String, _ account: String) -> Int { lock.withLock { reads["\(service)\u{0}\(account)", default: 0] } }
        var prompts: Int { lock.withLock { promptCount } }
        var setCount: Int { lock.withLock { sets } }
    }

    private let item = (CombinedSecretStore.service, CombinedSecretStore.account)

    private func store(_ keychain: FakeKeychain, legacy: FakeKeychain? = nil) -> CombinedSecretStore {
        CombinedSecretStore(backing: keychain, legacy: legacy, onMainThread: { false })
    }

    private func text(_ store: CombinedSecretStore, _ service: String, _ account: String) -> String? {
        (try? store.get(service: service, account: account, allowingPrompt: false)).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: S9

    func testManySecretsAreReadFromTheKeychainOnce() throws {
        let keychain = FakeKeychain()
        let first = store(keychain)
        for n in 0..<8 { try first.set(Data("value-\(n)".utf8), service: "ironpet.test", account: "a\(n)") }
        let readsBefore = keychain.readCount(item.0, item.1)
        let second = store(keychain)
        for n in 0..<8 { XCTAssertEqual(text(second, "ironpet.test", "a\(n)"), "value-\(n)") }
        XCTAssertEqual(keychain.readCount(item.0, item.1) - readsBefore, 1, "eight secrets cost one read of the item")
    }

    // MARK: S10

    func testReadsThatStartTogetherShareOneReadAndOnePrompt() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("shared".utf8), service: "ironpet.test", account: "key")
        keychain.needsUser = true
        keychain.readDelay = 0.05
        let combined = store(keychain)
        let group = DispatchGroup()
        let results = LockedList()
        for _ in 0..<12 {
            DispatchQueue.global().async(group: group) {
                results.add((try? combined.get(service: "ironpet.test", account: "key")).flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) })
            }
        }
        group.wait()
        XCTAssertEqual(keychain.prompts, 1)
        XCTAssertEqual(results.values, Array(repeating: "shared", count: 12))
        XCTAssertEqual(keychain.readCount(item.0, item.1), 2, "the setup read, then one prompting read for all twelve")
    }

    func testAReadOnTheMainThreadNeverPrompts() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("v".utf8), service: "ironpet.test", account: "k")
        keychain.needsUser = true
        let combined = CombinedSecretStore(backing: keychain, onMainThread: { true })
        XCTAssertThrowsError(try combined.get(service: "ironpet.test", account: "k")) { XCTAssertEqual($0 as? SecretStoreError, .interactionNeeded) }
        XCTAssertEqual(keychain.prompts, 0)
        XCTAssertEqual(combined.access, .needsUnlock)
    }

    // MARK: S11

    func testARefusedPromptIsNotRepeatedAndTheUnlockAsksOnce() throws {
        let keychain = FakeKeychain()
        let setup = store(keychain)
        try setup.set(Data("one".utf8), service: "ironpet.test", account: "a")
        try setup.set(Data("two".utf8), service: "ironpet.test", account: "b")
        keychain.needsUser = true
        keychain.userAllows = false
        let combined = store(keychain)
        for account in ["a", "b", "a", "b", "a"] {
            XCTAssertThrowsError(try combined.get(service: "ironpet.test", account: account)) { XCTAssertEqual($0 as? SecretStoreError, .interactionNeeded) }
        }
        XCTAssertEqual(keychain.prompts, 1, "the user was asked once")
        XCTAssertEqual(combined.access, .needsUnlock)
        keychain.userAllows = true
        XCTAssertEqual(combined.unlock(), .ready)
        XCTAssertEqual(keychain.prompts, 2, "the one button asked again")
        XCTAssertEqual(text(combined, "ironpet.test", "a"), "one")
        XCTAssertEqual(text(combined, "ironpet.test", "b"), "two")
    }

    func testTheAccessChangeIsReported() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("v".utf8), service: "ironpet.test", account: "k")
        keychain.needsUser = true
        let combined = store(keychain)
        let seen = LockedList()
        combined.didChangeAccess = { seen.add("\($0)") }
        _ = try? combined.get(service: "ironpet.test", account: "k", allowingPrompt: false)
        combined.unlock()
        XCTAssertEqual(seen.values, ["needsUnlock", "ready"])
    }

    // MARK: S12

    func testNothingIsWrittenWhileTheItemIsLockedOrUnreadable() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("keep".utf8), service: "ironpet.test", account: "k")
        let before = keychain.raw(item.0, item.1)
        let writesBefore = keychain.setCount
        keychain.needsUser = true
        keychain.userAllows = false
        let locked = store(keychain)
        XCTAssertThrowsError(try locked.set(Data("new".utf8), service: "ironpet.test", account: "other"))
        XCTAssertThrowsError(try locked.delete(service: "ironpet.test", account: "k"))
        XCTAssertEqual(keychain.setCount, writesBefore)
        XCTAssertEqual(keychain.raw(item.0, item.1), before)

        keychain.needsUser = false
        keychain.put("{not json", item.0, item.1)
        let broken = Data("{not json".utf8)
        let unreadable = store(keychain)
        XCTAssertThrowsError(try unreadable.set(Data("new".utf8), service: "ironpet.test", account: "other"))
        XCTAssertEqual(unreadable.access, .unreadable)
        XCTAssertEqual(keychain.raw(item.0, item.1), broken, "an item that could not be read is never replaced")
    }

    func testAWriteThatTheKeychainRefusesLeavesTheItemAndTheMemoryAsTheyWere() throws {
        let keychain = FakeKeychain()
        let combined = store(keychain)
        try combined.set(Data("old".utf8), service: "ironpet.test", account: "k")
        keychain.failSets = true
        XCTAssertThrowsError(try combined.set(Data("new".utf8), service: "ironpet.test", account: "k"))
        XCTAssertEqual(text(combined, "ironpet.test", "k"), "old")
        XCTAssertEqual(text(store(keychain), "ironpet.test", "k"), "old")
    }

    func testAnEmptyItemIsEmptyOnlyWhenTheKeychainSaidSo() throws {
        let keychain = FakeKeychain()
        let combined = store(keychain)
        XCTAssertNil(try combined.get(service: "ironpet.test", account: "k"))
        XCTAssertEqual(combined.access, .ready)
        try combined.set(Data("v".utf8), service: "ironpet.test", account: "k")
        XCTAssertEqual(text(combined, "ironpet.test", "k"), "v")
    }

    // MARK: S15

    func testTwoSavesAtTheSameTimeBothLand() throws {
        for round in 0..<30 {
            let keychain = FakeKeychain()
            let combined = store(keychain)
            _ = try combined.get(service: "ironpet.test", account: "warm")
            let group = DispatchGroup()
            for name in ["first", "second"] {
                DispatchQueue.global().async(group: group) {
                    try? combined.set(Data("\(name)-\(round)".utf8), service: "ironpet.test", account: name)
                }
            }
            group.wait()
            let fresh = store(keychain)
            XCTAssertEqual(text(fresh, "ironpet.test", "first"), "first-\(round)")
            XCTAssertEqual(text(fresh, "ironpet.test", "second"), "second-\(round)")
        }
    }

    // MARK: Migration (S13, S14)

    private func legacyKeychain() -> FakeKeychain {
        let legacy = FakeKeychain()
        legacy.put("voice-secret", "ironpet.voice", "api-key")
        legacy.put("telegram-secret", "ironpet.telegram", "bot-token")
        legacy.put("peer-secret", "ironpet.sync-peer", "node_a")
        return legacy
    }

    func testTheMigrationMovesEveryOldItemAfterItReadsBack() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        let combined = store(keychain, legacy: legacy)
        let result = combined.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(result, CombinedSecretStore.Migration(moved: 3, kept: 0, completed: true))
        XCTAssertNil(legacy.raw("ironpet.voice", "api-key"))
        let fresh = store(keychain, legacy: legacy)
        XCTAssertEqual(text(fresh, "ironpet.voice", "api-key"), "voice-secret")
        XCTAssertEqual(text(fresh, "ironpet.telegram", "bot-token"), "telegram-secret")
        XCTAssertEqual(text(fresh, "ironpet.sync-peer", "node_a"), "peer-secret")
    }

    func testAnOldItemIsStillReadBeforeItMoves() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        let combined = store(keychain, legacy: legacy)
        XCTAssertEqual(text(combined, "ironpet.voice", "api-key"), "voice-secret", "a feature resolves its key before the migration ran")
    }

    func testARefusedOldItemIsKeptAndALaterRunFinishesIt() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        legacy.needsUser = true
        legacy.userAllows = false
        let combined = store(keychain, legacy: legacy)
        let first = combined.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(first.kept, 3, "every old item needs the user, and none was read")
        XCTAssertNotNil(legacy.raw("ironpet.voice", "api-key"))
        legacy.userAllows = true
        legacy.needsUser = false
        let second = combined.migrateLegacy(allowingPrompt: true)
        XCTAssertEqual(second, CombinedSecretStore.Migration(moved: 3, kept: 0, completed: true))
        XCTAssertNil(legacy.raw("ironpet.telegram", "bot-token"))
        XCTAssertEqual(text(combined, "ironpet.telegram", "bot-token"), "telegram-secret")
    }

    func testOneRefusedItemDoesNotStopTheOthers() throws {
        let keychain = FakeKeychain(), legacy = FakeKeychain()
        legacy.put("a", "ironpet.voice", "api-key")
        legacy.put("b", "ironpet.telegram", "bot-token")
        let flaky = SelectiveRefusal(legacy, refusing: "ironpet.telegram")
        let combined = CombinedSecretStore(backing: keychain, legacy: flaky, onMainThread: { false })
        let result = combined.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(result, CombinedSecretStore.Migration(moved: 1, kept: 1, completed: true))
        XCTAssertNil(legacy.raw("ironpet.voice", "api-key"))
        XCTAssertEqual(legacy.raw("ironpet.telegram", "bot-token"), Data("b".utf8))
        flaky.refusing = nil
        XCTAssertEqual(combined.migrateLegacy(allowingPrompt: true).moved, 1)
        XCTAssertEqual(text(combined, "ironpet.telegram", "bot-token"), "b")
    }

    func testAFailedCombinedWriteDeletesNothing() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        keychain.failSets = true
        let result = store(keychain, legacy: legacy).migrateLegacy(allowingPrompt: false)
        XCTAssertFalse(result.completed)
        XCTAssertNotNil(legacy.raw("ironpet.voice", "api-key"))
        XCTAssertNotNil(legacy.raw("ironpet.sync-peer", "node_a"))
    }

    func testAWriteThatDoesNotReadBackDeletesNothing() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        keychain.dropWrites = true
        let result = store(keychain, legacy: legacy).migrateLegacy(allowingPrompt: false)
        XCTAssertFalse(result.completed)
        XCTAssertNotNil(legacy.raw("ironpet.voice", "api-key"))
    }

    func testACrashAfterTheWriteBeforeTheDeletesLosesNothingAndDuplicatesNothing() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        legacy.failDeletes = true
        let first = store(keychain, legacy: legacy).migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(first.moved, 0)
        XCTAssertEqual(first.kept, 3)
        XCTAssertNotNil(legacy.raw("ironpet.voice", "api-key"), "the old item is still there")
        legacy.failDeletes = false
        // A new run, as after a restart.
        let restarted = store(keychain, legacy: legacy)
        XCTAssertEqual(text(restarted, "ironpet.voice", "api-key"), "voice-secret")
        let second = restarted.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(second.moved, 3)
        XCTAssertNil(legacy.raw("ironpet.voice", "api-key"))
        let third = store(keychain, legacy: legacy).migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(third, CombinedSecretStore.Migration(moved: 0, kept: 0, completed: true), "nothing is left to move and nothing is added twice")
        let payload = try XCTUnwrap(keychain.raw(item.0, item.1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual((object["items"] as? [String: Any])?.count, 3)
    }

    func testASecretSavedAfterTheOldItemExistedIsNotReplacedByTheOldValue() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        let combined = store(keychain, legacy: legacy)
        try combined.set(Data("newer".utf8), service: "ironpet.voice", account: "api-key")
        XCTAssertEqual(text(combined, "ironpet.voice", "api-key"), "newer")
        combined.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(text(store(keychain, legacy: legacy), "ironpet.voice", "api-key"), "newer")
        XCTAssertNil(legacy.raw("ironpet.voice", "api-key"), "the stale old item is removed")
    }

    func testADeletedSecretDoesNotComeBackFromAnOldItem() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        let combined = store(keychain, legacy: legacy)
        try combined.delete(service: "ironpet.telegram", account: "bot-token")
        XCTAssertNil(text(combined, "ironpet.telegram", "bot-token"))
        XCTAssertNil(text(store(keychain, legacy: legacy), "ironpet.telegram", "bot-token"))
        combined.migrateLegacy(allowingPrompt: false)
        XCTAssertNil(legacy.raw("ironpet.telegram", "bot-token"))
    }

    func testReadingAnOldItemThatNeedsTheUserNeverPromptsUntilTheUnlock() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        legacy.needsUser = true
        let combined = store(keychain, legacy: legacy)
        XCTAssertNil(text(combined, "ironpet.voice", "api-key"))
        XCTAssertThrowsError(try combined.get(service: "ironpet.voice", account: "api-key"))
        XCTAssertEqual(combined.migrateLegacy(allowingPrompt: false).kept, 3)
        XCTAssertEqual(legacy.prompts, 0, "launch never asks for an old item")
        XCTAssertEqual(combined.access, .needsUnlock, "the one button is offered, though the combined item itself read fine")
        XCTAssertEqual(combined.unlock(), .ready)
        XCTAssertEqual(legacy.prompts, 3, "the unlock asks for the old items in one go")
        XCTAssertEqual(text(combined, "ironpet.voice", "api-key"), "voice-secret")
    }

    func testAMainThreadCallDoesNotWaitForAThreadThatHoldsTheItem() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("v".utf8), service: "ironpet.test", account: "k")
        keychain.needsUser = true
        keychain.readDelay = 0.4
        // One store, and the test body is the main thread, so the background read and the main call share the item lock.
        let shared = CombinedSecretStore(backing: keychain, legacy: nil, onMainThread: { Thread.isMainThread })
        try XCTSkipUnless(Thread.isMainThread)
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { _ = try? shared.get(service: "ironpet.test", account: "k") }
        Thread.sleep(forTimeInterval: 0.1)
        let started = Date()
        XCTAssertThrowsError(try shared.get(service: "ironpet.test", account: "k"))
        XCTAssertThrowsError(try shared.set(Data("w".utf8), service: "ironpet.test", account: "k"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        group.wait()
    }

    func testABackgroundReadOpensNoDialogOnceTheItemNeededTheUser() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("v".utf8), service: "ironpet.test", account: "k")
        keychain.needsUser = true
        let combined = store(keychain)
        // The launch read is not allowed to prompt and finds that the item needs the user.
        XCTAssertThrowsError(try combined.get(service: "ironpet.test", account: "k", allowingPrompt: false))
        // A feature that reads later, in the background and with the dialog allowed, does not open one before the button.
        XCTAssertThrowsError(try combined.get(service: "ironpet.test", account: "k")) { XCTAssertEqual($0 as? SecretStoreError, .interactionNeeded) }
        XCTAssertThrowsError(try combined.set(Data("w".utf8), service: "ironpet.test", account: "k"))
        XCTAssertEqual(keychain.prompts, 0)
        XCTAssertEqual(combined.unlock(), .ready)
        XCTAssertEqual(keychain.prompts, 1, "the one button asked once")
        XCTAssertEqual(text(combined, "ironpet.test", "k"), "v")
    }

    // MARK: S14, the follow-up rewrite

    func testACrashAfterTheOldItemsWereDeletedBeforeTheFollowUpRewriteLosesNothing() throws {
        let keychain = FakeKeychain(), legacy = legacyKeychain()
        let combined = store(keychain, legacy: legacy)
        // The user saved a newer voice key, so the old voice item is stale and the combined item lists it as superseded.
        try combined.set(Data("newer".utf8), service: "ironpet.voice", account: "api-key")
        // The migration's one write is accepted. The rewrite that clears the superseded list never happens.
        keychain.failSetsFrom = keychain.setCount + 1
        let first = combined.migrateLegacy(allowingPrompt: false)
        XCTAssertEqual(first.moved, 3)
        XCTAssertNil(legacy.raw("ironpet.voice", "api-key"))
        XCTAssertNil(legacy.raw("ironpet.telegram", "bot-token"))
        XCTAssertNil(legacy.raw("ironpet.sync-peer", "node_a"))
        keychain.failSetsFrom = nil
        // The next run starts from what the Keychain holds.
        let restarted = store(keychain, legacy: legacy)
        XCTAssertEqual(text(restarted, "ironpet.voice", "api-key"), "newer")
        XCTAssertEqual(text(restarted, "ironpet.telegram", "bot-token"), "telegram-secret")
        XCTAssertEqual(text(restarted, "ironpet.sync-peer", "node_a"), "peer-secret")
        XCTAssertEqual(restarted.migrateLegacy(allowingPrompt: false), CombinedSecretStore.Migration(moved: 0, kept: 0, completed: true))
        let payload = try XCTUnwrap(keychain.raw(item.0, item.1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual((object["items"] as? [String: Any])?.count, 3, "nothing is duplicated")
        // A later save and delete still behave.
        try restarted.delete(service: "ironpet.voice", account: "api-key")
        XCTAssertNil(text(store(keychain, legacy: legacy), "ironpet.voice", "api-key"))
    }

    func testTheAccountsOfAServiceAreListed() throws {
        let keychain = FakeKeychain()
        let combined = store(keychain)
        try combined.set(Data("1".utf8), service: "ironpet.sync-peer", account: "b")
        try combined.set(Data("2".utf8), service: "ironpet.sync-peer", account: "a")
        try combined.set(Data("3".utf8), service: "ironpet.voice", account: "x")
        XCTAssertEqual(try combined.accounts(service: "ironpet.sync-peer"), ["a", "b"])
    }

    func testTheCombinedItemNeverHoldsAValueInItsName() throws {
        let keychain = FakeKeychain()
        try store(keychain).set(Data("sk-plain-value".utf8), service: "ironpet.test", account: "k")
        let payload = String(decoding: try XCTUnwrap(keychain.raw(item.0, item.1)), as: UTF8.self)
        XCTAssertFalse(payload.contains("sk-plain-value"), "values are base64 inside the one item, and nothing logs them")
    }

    // MARK: helpers

    private final class LockedList: @unchecked Sendable { // `list` is touched only under `lock`.
        private let lock = NSLock()
        private var list: [String?] = []
        func add(_ value: String?) { lock.withLock { list.append(value) } }
        var values: [String?] { lock.withLock { list } }
    }

    /// A legacy store that refuses to read the items of one service.
    private final class SelectiveRefusal: SecretStore, @unchecked Sendable {
        let inner: FakeKeychain
        var refusing: String?
        init(_ inner: FakeKeychain, refusing: String) {
            self.inner = inner
            self.refusing = refusing
        }
        func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }
        func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
            if service == refusing { throw allowingPrompt ? SecretStoreError.denied : SecretStoreError.interactionNeeded }
            return try inner.get(service: service, account: account, allowingPrompt: allowingPrompt)
        }
        func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
        func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
        func accounts(service: String) throws -> [String] { try inner.accounts(service: service) }
    }
}
