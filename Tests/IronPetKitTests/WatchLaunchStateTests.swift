import XCTest
@testable import IronPetKit

final class WatchLaunchStateTests: XCTestCase {
    func testNoTokenIsNotPaired() {
        XCTAssertEqual(WatchLaunchState.resolve(token: nil), .notPaired)
        XCTAssertEqual(WatchLaunchState.resolve(token: nil).title, "Not paired")
    }

    func testEmptyOrBlankTokenIsNotPaired() {
        XCTAssertEqual(WatchLaunchState.resolve(token: ""), .notPaired)
        XCTAssertEqual(WatchLaunchState.resolve(token: "  \n"), .notPaired)
    }

    func testStoredTokenIsPaired() {
        XCTAssertEqual(WatchLaunchState.resolve(token: "abc123"), .paired)
    }
}
