#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// Voices that came from another computer without their key are counted and kept, a key entered later opens them, and a server that holds
/// such voices never makes a key of its own (item 4 of #1377).
final class VoiceStoreUnreadableTests: XCTestCase {
    private func embedding(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        return vector
    }

    private func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

    private func text(_ key: SymmetricKey) -> String { bytes(key).base64EncodedString() }

    /// Two computers' worth of voices in one database: Ana and Ben under the old key, the current key made later.
    private func twoKeys() throws -> (database: Database, old: SymmetricKey, current: SymmetricKey, store: VoiceStore) {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let old = SymmetricKey(size: .bits256), current = SymmetricKey(size: .bits256)
        let other = VoiceStore(database: database, key: { old })
        other.enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        other.enroll(name: "Ben", embedding: embedding(1), seconds: 30)
        return (database, old, current, VoiceStore(database: database, key: { current }))
    }

    // S7: the count.
    func testVoicesUnderAnotherKeyAreCountedAndTheOthersStillShow() throws {
        let (database, _, current, store) = try twoKeys()
        XCTAssertEqual(store.voices(), [], "the key here opens none of them")
        XCTAssertEqual(store.unreadableCount, 2)
        XCTAssertTrue(store.hasFile)
        // A voice taught here keeps working, and one bad row does not hide it.
        store.enroll(name: "Cy", embedding: embedding(2), seconds: 30)
        XCTAssertEqual(store.voices().map(\.name), ["Cy"])
        XCTAssertEqual(store.unreadableCount, 2, "teaching a voice leaves the unreadable rows as they are")
        let rows = try database.read { try $0.rows("SELECT name FROM known_voices ORDER BY name") }.compactMap { $0[0] as? String }
        XCTAssertEqual(rows, ["Ana", "Ben", "Cy"])
        _ = current
    }

    // S7: another model's rows are skipped on purpose and not counted.
    func testRowsOfAnotherModelAreNotCounted() throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let old = SymmetricKey(size: .bits256), current = SymmetricKey(size: .bits256)
        VoiceStore(database: database, key: { old }, modelId: "other-model").enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        let store = VoiceStore(database: database, key: { current }, modelId: "this-model")
        XCTAssertEqual(store.unreadableCount, 0)
    }

    // S8: the old key opens the old voices, the newer ones stay.
    func testEnteringTheOldKeyOpensTheOldVoicesAndKeepsTheNewOnes() throws {
        let (database, old, current, store) = try twoKeys()
        store.enroll(name: "Cy", embedding: embedding(2), seconds: 30)
        XCTAssertEqual(store.enterKey(text(old)), .opened(voices: 2, terms: 0))
        XCTAssertEqual(Set(store.voices().map(\.name)), ["Ana", "Ben", "Cy"])
        XCTAssertEqual(store.unreadableCount, 0)
        // Everything is sealed under the current key now, so the old key is no longer needed.
        XCTAssertEqual(VoiceStore(database: database, key: { current }).voices().count, 3)
        XCTAssertEqual(VoiceStore(database: database, key: { old }).voices().count, 0)
    }

    func testAVoiceWithTheNameOfANewerOneJoinsIt() throws {
        let (_, old, _, store) = try twoKeys()
        store.enroll(name: "Ana", embedding: embedding(5), seconds: 40)
        XCTAssertEqual(store.enterKey(text(old)), .opened(voices: 2, terms: 0))
        let voices = store.voices()
        XCTAssertEqual(voices.filter { $0.name == "Ana" }.count, 1, "one Ana")
        XCTAssertEqual(try XCTUnwrap(voices.first { $0.name == "Ana" }).seconds, 70, accuracy: 0.001)
    }

    func testAKeyThatOpensNothingChangesNothing() throws {
        let (_, old, _, store) = try twoKeys()
        let wrong = SymmetricKey(size: .bits256)
        XCTAssertEqual(store.enterKey(text(wrong)), .wrongKey)
        XCTAssertEqual(store.unreadableCount, 2)
        XCTAssertEqual(store.enterKey("not base64 !!"), .notAKey)
        XCTAssertEqual(store.enterKey(Data(repeating: 1, count: 16).base64EncodedString()), .notAKey, "a key is 32 bytes")
        XCTAssertEqual(store.enterKey(text(try XCTUnwrap(store.sealingKey()))), .sameKey)
        XCTAssertEqual(store.enterKey("  \(text(old))\n"), .opened(voices: 2, terms: 0), "whitespace around a pasted key is fine")
    }

    /// The word list terms and the voiceprints of the change log are sealed under the same key.
    func testEnteringTheKeyAlsoSealsTheChangeLogAgainUnderTheCurrentKey() throws {
        let (database, old, current, store) = try twoKeys()
        let sealedOld = try SyncSeal.seal(#"{"wrong":"right"}"#, key: old)
        try database.write { db in
            try db.execute("INSERT INTO sync_versions(record_type, record_id, field, version, value) VALUES (?, ?, ?, ?, ?)",
                           [SyncLog.wordTerm, "term-1", WordTerms.field, "v1", sealedOld])
        }
        XCTAssertEqual(store.enterKey(text(old)), .opened(voices: 2, terms: 1))
        let value = try XCTUnwrap(try database.read { try $0.rows("SELECT value FROM sync_versions WHERE record_id = 'term-1'") }.first?[0] as? String)
        XCTAssertNoThrow(try SyncSeal.open(value, key: current))
        XCTAssertThrowsError(try SyncSeal.open(value, key: old))
    }

    func testForgettingAllVoicesAlsoDeletesTheUnreadableOnes() throws {
        let (database, _, _, store) = try twoKeys()
        store.enroll(name: "Cy", embedding: embedding(2), seconds: 30)
        store.forgetAll()
        XCTAssertEqual(try database.read { try $0.rows("SELECT id FROM known_voices") }.count, 0)
        XCTAssertEqual(store.unreadableCount, 0)
    }

    // The words.
    func testTheWordsNameTheCountAndTheSteps() {
        XCTAssertEqual(VoiceKeyCopy.unreadable(3), "3 voices from another computer can't be read. Their key stayed on that computer.")
        XCTAssertEqual(VoiceKeyCopy.unreadable(1), "1 voice from another computer can't be read. Their key stayed on that computer.")
        XCTAssertEqual(VoiceKeyCopy.steps, "On that computer, open Settings > Meetings and choose Copy voice key. Here, choose Enter voice key and paste it.")
        XCTAssertTrue(VoiceKeyCopy.forgetAll(unreadable: 3).contains("deletes the 3 voices from another computer that cannot be read"))
        XCTAssertFalse(VoiceKeyCopy.forgetAll(unreadable: 0).contains("another computer"))
    }

    // S10: a server with voices and no key makes none.
    func testAServerWithVoicesAndNoKeyDoesNotMakeAKeyAndShowsLocked() throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let old = SymmetricKey(size: .bits256)
        VoiceStore(database: database, key: { old }).enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        let secrets = InMemorySecretStore()
        let holds = true
        let keys = VoiceKeyProvider(key: VoiceStoreKey(store: secrets, mayCreate: { !holds }), isMainThread: { false })
        let store = VoiceStore(database: database, key: { keys.current() })
        store.keyReady = { keys.isLoaded }
        store.keyProvider = keys
        XCTAssertNil(keys.current())
        XCTAssertNil(try secrets.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account), "no key was written")
        XCTAssertTrue(keys.isMissing)
        XCTAssertTrue(store.isLocked, "the locked state shows")
        XCTAssertTrue(store.keyMissing)
        XCTAssertEqual(store.unreadableCount, 1, "every voice is unreadable while there is no key")
        // Entering the key of the other computer makes it this computer's key.
        XCTAssertEqual(store.enterKey(text(SymmetricKey(size: .bits256))), .wrongKey, "a key that opens nothing is not installed")
        XCTAssertNil(try secrets.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account))
        XCTAssertEqual(store.enterKey(text(old)), .installed(voices: 1))
        XCTAssertEqual(try secrets.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account), bytes(old))
        XCTAssertFalse(keys.isMissing)
        XCTAssertFalse(store.isLocked)
        XCTAssertEqual(store.voices().map(\.name), ["Ana"])
    }

    func testAServerWithoutVoicesStillMakesItsKey() {
        let secrets = InMemorySecretStore()
        let key = VoiceStoreKey(store: secrets, mayCreate: { true })
        if case .key = key.read(allowingPrompt: true) {} else { XCTFail("a server with no voices makes a key") }
        XCTAssertNotNil(try? secrets.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account))
        let held = VoiceStoreKey(store: InMemorySecretStore(), mayCreate: { false })
        if case .missing = held.read(allowingPrompt: true) {} else { XCTFail("no key is made while voices wait for one") }
    }
}
