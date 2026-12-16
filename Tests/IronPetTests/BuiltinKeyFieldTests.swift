import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// How a saved key is shown in the API keys list.
@MainActor
final class BuiltinKeyFieldTests: XCTestCase {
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
}
