import XCTest
@testable import IronPetCore

/// Part AQ, S413 and S418: the end bubble ends once, with one reason, and the log says why the flame went back.
final class DesktopEndBubbleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    func testItEndsExactlyOnceWithTheFirstReason() {
        var bubble = DesktopEndBubble()
        bubble.shown(hold: 6, at: t0)
        XCTAssertTrue(bubble.isShown)
        XCTAssertEqual(bubble.end(.closed), .closed)
        XCTAssertNil(bubble.end(.timedOut), "a second end is ignored")
        XCTAssertNil(bubble.end(.cleared))
        XCTAssertFalse(bubble.isShown)
    }

    func testABubbleThatNeverShowedEndsNothing() {
        var bubble = DesktopEndBubble()
        XCTAssertNil(bubble.end(.cleared))
    }

    func testItTimesOutWhenItsHoldPasses() {
        var bubble = DesktopEndBubble()
        bubble.shown(hold: 6, at: t0)
        XCTAssertFalse(bubble.isDue(at: t0.addingTimeInterval(5.9)))
        XCTAssertNil(bubble.endIfDue(at: t0.addingTimeInterval(5.9)))
        XCTAssertEqual(bubble.endIfDue(at: t0.addingTimeInterval(6)), .timedOut)
        XCTAssertNil(bubble.endIfDue(at: t0.addingTimeInterval(60)), "it timed out once")
    }

    func testAQuestionCardHasNoHoldAndNeverTimesOut() {
        var bubble = DesktopEndBubble()
        bubble.shown(hold: nil, at: t0)
        XCTAssertFalse(bubble.isDue(at: t0.addingTimeInterval(3_600)))
        XCTAssertEqual(bubble.end(.closed), .closed, "answered or closed, it ends")
    }

    func testANewCardEndsTheOldOneAsReplaced() {
        var bubble = DesktopEndBubble()
        XCTAssertNil(bubble.shown(hold: 4, at: t0), "the first card replaces nothing")
        XCTAssertEqual(bubble.shown(hold: 6, at: t0.addingTimeInterval(1)), .replaced)
        XCTAssertTrue(bubble.isShown)
        XCTAssertEqual(bubble.expiry, t0.addingTimeInterval(7), "the new card's hold counts")
    }

    func testEveryReasonEndsOnceInEverySequence() {
        for reason in [DesktopEndBubble.Reason.closed, .timedOut, .replaced, .cleared] {
            var bubble = DesktopEndBubble()
            bubble.shown(hold: 4, at: t0)
            XCTAssertEqual(bubble.end(reason), reason)
            XCTAssertNil(bubble.end(reason))
            bubble.shown(hold: 4, at: t0)
            XCTAssertEqual(bubble.end(.closed), .closed, "a later card has its own life")
        }
    }

    func testTheHelperLogNamesWhyTheFlameWentBack() {
        XCTAssertEqual(DesktopEndBubble.returnedLine(.closed), "Flame returned to the pet: bubble closed")
        XCTAssertEqual(DesktopEndBubble.returnedLine(.timedOut), "Flame returned to the pet: bubble timed out")
        XCTAssertEqual(DesktopEndBubble.returnedLine(nil), "Flame returned to the pet: no bubble")
    }
}
