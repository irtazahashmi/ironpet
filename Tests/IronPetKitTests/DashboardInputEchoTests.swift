import XCTest
@testable import IronPetKit

/// A redraw must not replace the text the person is still typing.
final class DashboardInputEchoTests: XCTestCase {
    func testAStaleEchoDoesNotReplaceTheTextBeingTyped() {
        var echo = DashboardInputEcho()
        XCTAssertTrue(echo.typed("p"))
        XCTAssertTrue(echo.typed("pr"))
        // The view for "p" comes back after the person has typed "pr".
        XCTAssertNil(echo.shown("p", current: "pr"), "a stale echo replaced the field's text")
        XCTAssertNil(echo.shown("pr", current: "pr"))
    }

    func testAnEchoOfEarlierTextLeavesTheLaterTextAlone() {
        var echo = DashboardInputEcho()
        XCTAssertTrue(echo.typed("a"))
        XCTAssertTrue(echo.typed("ab"))
        XCTAssertTrue(echo.typed("abc"))
        XCTAssertNil(echo.shown("ab", current: "abc"))
        // "a" was sent before "ab", so it is gone from the list. Only "abc" can still come back.
        XCTAssertNil(echo.shown("abc", current: "abc"))
    }

    func testAValueTheFieldNeverSentReplacesTheText() {
        var echo = DashboardInputEcho()
        XCTAssertTrue(echo.typed("pr"))
        XCTAssertNil(echo.shown("pr", current: "pr"))
        // A Clear button in the script sets "".
        XCTAssertEqual(echo.shown("", current: "pr"), "")
        XCTAssertFalse(echo.typed(""), "the text the script set was sent straight back")
        XCTAssertTrue(echo.typed("x"), "the next change is the person's again")
    }

    func testAScriptValueEqualToTheTextNeedsNoChange() {
        var echo = DashboardInputEcho()
        XCTAssertNil(echo.shown("same", current: "same"))
        XCTAssertTrue(echo.typed("samey"))
    }
}
