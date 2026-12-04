import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// The saved-key row: what the field shows, and what Replace, Remove and a refusing Keychain do to it.
@MainActor
final class BuiltinKeyFieldTests: XCTestCase {
    private struct RefusingStore: SecretStore {
        func get(service: String, account: String) throws -> Data? { nil }
        func set(_ value: Data, service: String, account: String) throws { throw CocoaError(.fileWriteNoPermission) }
        func delete(service: String, account: String) throws {}
    }

    private func model(_ store: SecretStore = InMemorySecretStore(), provider: BuiltinAgentProvider = .anthropic) -> (BuiltinKeyModel, BuiltinAgentKeys) {
        let keys = BuiltinAgentKeys(store: store)
        return (BuiltinKeyModel(provider: provider, keys: { keys }), keys)
    }

    // MARK: masking

    func testMaskKeepsThePrefixAndTheLastFour() {
        XCTAssertEqual(BuiltinAgentKeys.masked("sk-ant-api03-abcdefgh3f9a"), "sk-ant-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}3f9a")
        XCTAssertEqual(BuiltinAgentKeys.masked("sk-or-v1-0123456789abcd"), "sk-or-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}abcd")
        XCTAssertEqual(BuiltinAgentKeys.masked("sk-proj-Zx9Zx9Zx9Zx9Q1w2"), "sk-proj-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}Q1w2")
    }

    func testMaskWithoutAPrefixIsBulletsAndTheLastFour() {
        XCTAssertEqual(BuiltinAgentKeys.masked("0123456789abcdef"), String(repeating: "\u{2022}", count: 8) + "cdef")
    }

    func testShortKeysShowOnlyBullets() {
        let bullets = String(repeating: "\u{2022}", count: 8)
        XCTAssertEqual(BuiltinAgentKeys.masked("abc1234"), bullets)
        XCTAssertEqual(BuiltinAgentKeys.masked("ab"), bullets)
    }

    func testMaskNeverRevealsMoreThanPrefixAndLastFour() {
        let key = "sk-ant-api03-SECRETMIDDLEPART-3f9a"
        let masked = BuiltinAgentKeys.masked(key)
        XCTAssertFalse(masked.contains("SECRET"))
        XCTAssertFalse(masked.contains("api03"))
        XCTAssertTrue(masked.hasSuffix("3f9a"))
        // A key that is only a prefix and four characters must not repeat itself.
        XCTAssertEqual(BuiltinAgentKeys.masked("sk-ant-1234"), String(repeating: "\u{2022}", count: 8) + "1234")
    }

    // MARK: S1, S2

    func testPastingAKeySwitchesToTheSavedRow() {
        let (model, keys) = model()
        XCTAssertNil(model.saved)
        XCTAssertFalse(model.showsSavedRow)
        model.draft = " sk-ant-api03-abcdefgh3f9a \n"
        model.commit()
        XCTAssertEqual(keys.load(.anthropic), "sk-ant-api03-abcdefgh3f9a")
        XCTAssertEqual(model.saved, "sk-ant-\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}3f9a")
        XCTAssertTrue(model.showsSavedRow)
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.refused)
    }

    func testASavedKeyShowsTheRowWhenTheFieldOpens() {
        let store = InMemorySecretStore()
        BuiltinAgentKeys(store: store).save("sk-ant-api03-abcdefgh3f9a", for: .anthropic)
        let (model, _) = model(store)
        XCTAssertTrue(model.showsSavedRow)
        XCTAssertEqual(model.saved?.suffix(4), "3f9a")
    }

    func testEachProviderShowsItsOwnState() {
        let store = InMemorySecretStore()
        BuiltinAgentKeys(store: store).save("sk-ant-api03-abcdefgh3f9a", for: .anthropic)
        let (model, _) = model(store)
        model.load(.openai)
        XCTAssertFalse(model.showsSavedRow)
        model.load(.anthropic)
        XCTAssertTrue(model.showsSavedRow)
    }

    // MARK: S3

    func testReplaceEmptiesTheFieldAndTheNewKeyReplacesTheRow() {
        let store = InMemorySecretStore()
        BuiltinAgentKeys(store: store).save("sk-ant-api03-abcdefgh3f9a", for: .anthropic)
        let (model, keys) = model(store)
        model.beginReplace()
        XCTAssertFalse(model.showsSavedRow)
        XCTAssertEqual(model.draft, "")
        model.draft = "sk-ant-api03-zzzzzzzz7777"
        model.commit()
        XCTAssertTrue(model.showsSavedRow)
        XCTAssertEqual(model.saved?.suffix(4), "7777")
        XCTAssertEqual(keys.load(.anthropic), "sk-ant-api03-zzzzzzzz7777")
    }

    func testCancellingReplaceKeepsTheOldKey() {
        let store = InMemorySecretStore()
        BuiltinAgentKeys(store: store).save("sk-ant-api03-abcdefgh3f9a", for: .anthropic)
        let (model, keys) = model(store)
        model.beginReplace()
        model.cancelReplace()
        XCTAssertTrue(model.showsSavedRow)
        XCTAssertEqual(keys.load(.anthropic), "sk-ant-api03-abcdefgh3f9a")
    }

    // MARK: S4

    func testRemoveDeletesTheKeyAndShowsThePasteField() {
        let store = InMemorySecretStore()
        BuiltinAgentKeys(store: store).save("sk-ant-api03-abcdefgh3f9a", for: .anthropic)
        let (model, keys) = model(store)
        model.remove()
        XCTAssertNil(keys.load(.anthropic))
        XCTAssertNil(model.saved)
        XCTAssertFalse(model.showsSavedRow)
    }

    // MARK: S5

    func testARefusedKeyStaysInTheFieldWithTheError() {
        let (model, _) = model(RefusingStore())
        model.draft = "sk-ant-api03-abcdefgh3f9a"
        model.commit()
        XCTAssertTrue(model.refused)
        XCTAssertEqual(model.draft, "sk-ant-api03-abcdefgh3f9a")
        XCTAssertNil(model.saved)
        XCTAssertFalse(model.showsSavedRow)
    }
}
