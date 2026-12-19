import XCTest
@testable import IronPetCore

final class DesktopFlamePositionTests: XCTestCase {
    private let rest = DesktopPoint(x: 100, y: 200)
    private let display = DesktopRect(x: 0, y: 0, width: 1440, height: 900)

    private func shown() -> DesktopFlamePosition {
        var flame = DesktopFlamePosition()
        flame.show(rest: rest)
        return flame
    }

    func testEveryStateHasAtMostOneVisibleFlame() {
        var flame = DesktopFlamePosition()
        XCTAssertEqual(flame.visibleFlames, 0)
        flame.show(rest: rest)
        XCTAssertEqual(flame.visibleFlames, 1)
        flame.fly(to: DesktopPoint(x: 700, y: 500))
        XCTAssertEqual(flame.visibleFlames, 1)
        flame.arrived()
        XCTAssertEqual(flame.visibleFlames, 1)
        flame.finished()
        XCTAssertEqual(flame.visibleFlames, 1)
        flame.hide()
        XCTAssertEqual(flame.visibleFlames, 0)
    }

    func testTheModeOnRestsBesideThePet() {
        XCTAssertEqual(shown().state, .rest(rest))
        XCTAssertFalse(shown().isAway)
    }

    func testAnActionFliesThenSitsAtTheTarget() {
        var flame = shown()
        let target = DesktopPoint(x: 700, y: 500)
        flame.fly(to: target)
        XCTAssertEqual(flame.state, .flying(from: rest, to: target))
        XCTAssertEqual(flame.point, target)
        flame.arrived()
        XCTAssertEqual(flame.state, .at(target))
    }

    func testATaskEndLeavesTheFlameWhereItIsWhileItsBubbleShows() {
        var flame = shown()
        let target = DesktopPoint(x: 700, y: 500)
        flame.fly(to: target)
        flame.arrived()
        flame.finished()
        XCTAssertEqual(flame.state, .stayed(target))
        flame.finished()
        XCTAssertEqual(flame.state, .stayed(target), "a second end changes nothing")
    }

    func testAnEndInFlightStaysAtTheTarget() {
        var flame = shown()
        let target = DesktopPoint(x: 700, y: 500)
        flame.fly(to: target)
        flame.finished()
        XCTAssertEqual(flame.state, .stayed(target))
    }

    func testAnEndAtRestStaysAtRest() {
        var flame = shown()
        flame.finished()
        XCTAssertEqual(flame.state, .rest(rest))
    }

    func testTheNextRequestFliesFromWhereTheFlameWaitedForItsBubble() {
        var flame = shown()
        let first = DesktopPoint(x: 700, y: 500), second = DesktopPoint(x: 300, y: 400)
        flame.fly(to: first)
        flame.finished()
        flame.fly(to: second)
        XCTAssertEqual(flame.state, .flying(from: first, to: second))
    }

    func testAFlightToTheSamePointIsAlreadyThere() {
        var flame = shown()
        flame.fly(to: rest)
        XCTAssertEqual(flame.state, .at(rest))
    }

    func testAFlightFromNothingStartsAtTheTarget() {
        var flame = DesktopFlamePosition()
        let target = DesktopPoint(x: 700, y: 500)
        flame.fly(to: target)
        XCTAssertEqual(flame.state, .at(target))
        XCTAssertEqual(flame.visibleFlames, 1)
    }

    func testTheModeOffAndCloseHideItWhereverItIs() {
        var atRest = shown()
        var flying = shown()
        flying.fly(to: DesktopPoint(x: 5, y: 5))
        var stayed = shown()
        stayed.fly(to: DesktopPoint(x: 5, y: 5))
        stayed.finished()
        atRest.hide()
        flying.hide()
        stayed.hide()
        for flame in [atRest, flying, stayed] {
            XCTAssertEqual(flame.state, .hidden)
            XCTAssertNil(flame.point)
        }
    }

    func testTheModeBackOnRestsBesideThePetAgain() {
        var flame = shown()
        flame.fly(to: DesktopPoint(x: 700, y: 500))
        flame.finished()
        flame.hide()
        let newRest = DesktopPoint(x: 120, y: 210)
        flame.show(rest: newRest)
        XCTAssertEqual(flame.state, .rest(newRest))
    }

    func testADragFollowsOnlyWhileTheFlameRests() {
        var resting = shown()
        let moved = DesktopPoint(x: 400, y: 260)
        resting.petMoved(rest: moved)
        XCTAssertEqual(resting.state, .rest(moved), "at rest it follows the pet")

        var away = shown()
        let target = DesktopPoint(x: 700, y: 500)
        away.fly(to: target)
        away.finished()
        away.petMoved(rest: moved)
        XCTAssertEqual(away.state, .stayed(target), "away from the pet it stays")
        XCTAssertEqual(away.restPoint, moved, "and the rest spot is kept up to date")
    }

    func testADisplayThatGoesAwayBringsItBesideThePet() {
        var flame = shown()
        let target = DesktopPoint(x: 2000, y: 500)
        flame.fly(to: target)
        flame.finished()
        flame.displaysChanged([display, DesktopRect(x: 1440, y: 0, width: 1200, height: 900)], rest: rest)
        XCTAssertEqual(flame.state, .stayed(target), "its display is still there")
        flame.displaysChanged([display], rest: rest)
        XCTAssertEqual(flame.state, .rest(rest))
    }

    func testADisplayChangeLeavesAHiddenFlameHidden() {
        var flame = DesktopFlamePosition()
        flame.displaysChanged([display], rest: rest)
        XCTAssertEqual(flame.state, .hidden)
    }

    func testTheClampKeepsTheFlameInsideTheDisplay() {
        let left = DesktopFlamePosition.clamp(DesktopPoint(x: -50, y: 450), in: display)
        XCTAssertEqual(left.x, 16)
        let right = DesktopFlamePosition.clamp(DesktopPoint(x: 5000, y: 450), in: display)
        XCTAssertEqual(right.x, 1440 - 16)
        let top = DesktopFlamePosition.clamp(DesktopPoint(x: 700, y: 5000), in: display)
        XCTAssertEqual(top.y, 900 - 18)
        let bottom = DesktopFlamePosition.clamp(DesktopPoint(x: 700, y: -20), in: display)
        XCTAssertEqual(bottom.y, DesktopStatusPlacement.labelRoom + 14, "the label fits under it")
        let inside = DesktopPoint(x: 700, y: 450)
        XCTAssertEqual(DesktopFlamePosition.clamp(inside, in: display), inside)
    }

    func testTheClampOnASecondDisplayUsesItsOwnEdges() {
        let second = DesktopRect(x: 1440, y: 100, width: 1200, height: 800)
        let point = DesktopFlamePosition.clamp(DesktopPoint(x: 1400, y: 50), in: second)
        XCTAssertEqual(point.x, 1440 + 16)
        XCTAssertEqual(point.y, 100 + DesktopStatusPlacement.labelRoom + 14)
    }

    func testTheCardSideFacesTheMiddleOfTheDisplay() {
        XCTAssertEqual(DesktopFlamePosition.cardSide(at: DesktopPoint(x: 200, y: 400), display: display), .right)
        XCTAssertEqual(DesktopFlamePosition.cardSide(at: DesktopPoint(x: 1300, y: 400), display: display), .left)
    }

    // MARK: Part AQ: the flame goes back to the pet when its bubble ends (S414, S417, S421)

    private func stayed(at target: DesktopPoint = DesktopPoint(x: 700, y: 500)) -> DesktopFlamePosition {
        var flame = shown()
        flame.fly(to: target)
        flame.arrived()
        flame.finished()
        return flame
    }

    func testABubbleThatTimesOutOrIsClosedFliesTheSameFlameBack() {
        for reason in [DesktopEndBubble.Reason.timedOut, .closed] {
            var flame = stayed()
            XCTAssertTrue(flame.bubbleEnded(reason: reason, rest: rest, taskRunning: false), "\(reason)")
            XCTAssertEqual(flame.state, .flying(from: DesktopPoint(x: 700, y: 500), to: rest))
            XCTAssertEqual(flame.visibleFlames, 1, "one flame during the flight")
            flame.arrived()
            XCTAssertEqual(flame.state, .rest(rest), "the flight ends at rest, not at a target")
            XCTAssertFalse(flame.isAway)
        }
    }

    func testAReplacedBubbleKeepsTheFlameWhereItIsAndANewTaskFliesFromThere() {
        var flame = stayed()
        XCTAssertFalse(flame.bubbleEnded(reason: .replaced, rest: rest, taskRunning: true))
        XCTAssertEqual(flame.state, .stayed(DesktopPoint(x: 700, y: 500)))
        let next = DesktopPoint(x: 300, y: 200)
        flame.fly(to: next)
        XCTAssertEqual(flame.state, .flying(from: DesktopPoint(x: 700, y: 500), to: next), "no flight back first")
    }

    func testAClearedBubbleHidesTheFlame() {
        var flame = stayed()
        XCTAssertFalse(flame.bubbleEnded(reason: .cleared, rest: rest, taskRunning: false))
        XCTAssertEqual(flame.state, .hidden)
        XCTAssertEqual(flame.visibleFlames, 0)
    }

    func testABubbleThatEndsWhileATaskRunsDoesNotFlyTheFlameBack() {
        var flame = stayed()
        XCTAssertFalse(flame.bubbleEnded(reason: .timedOut, rest: rest, taskRunning: true))
        XCTAssertEqual(flame.state, .stayed(DesktopPoint(x: 700, y: 500)))
    }

    func testATaskThatEndsWithNoBubbleFliesBackAtOnce() {
        var flame = shown()
        flame.fly(to: DesktopPoint(x: 700, y: 500))
        flame.arrived()
        XCTAssertTrue(flame.finishedWithoutBubble(rest: rest))
        XCTAssertEqual(flame.state, .flying(from: DesktopPoint(x: 700, y: 500), to: rest))
        XCTAssertFalse(shown().isAway)
        var atRest = shown()
        XCTAssertFalse(atRest.finishedWithoutBubble(rest: rest), "a flame at rest has nowhere to fly")
        XCTAssertEqual(atRest.state, .rest(rest))
    }

    func testAnEndInFlightWithNoBubbleFliesBackFromTheTarget() {
        var flame = shown()
        flame.fly(to: DesktopPoint(x: 700, y: 500))
        XCTAssertTrue(flame.finishedWithoutBubble(rest: rest))
        XCTAssertEqual(flame.state, .flying(from: DesktopPoint(x: 700, y: 500), to: rest))
        XCTAssertEqual(flame.visibleFlames, 1)
    }

    func testThePetDraggedWhileTheFlameWaitsIsTheSpotItReturnsTo() {
        var flame = stayed()
        let moved = DesktopPoint(x: 500, y: 600)
        flame.petMoved(rest: moved)
        XCTAssertEqual(flame.state, .stayed(DesktopPoint(x: 700, y: 500)), "it stays until the bubble ends")
        XCTAssertTrue(flame.bubbleEnded(reason: .timedOut, rest: moved, taskRunning: false))
        XCTAssertEqual(flame.point, moved)
        flame.petMoved(rest: DesktopPoint(x: 520, y: 620))
        XCTAssertEqual(flame.point, DesktopPoint(x: 520, y: 620), "a flight back follows the pet")
    }

    func testANewRequestCancelsAFlightBack() {
        var flame = stayed()
        XCTAssertTrue(flame.bubbleEnded(reason: .closed, rest: rest, taskRunning: false))
        flame.fly(to: DesktopPoint(x: 300, y: 200))
        XCTAssertFalse(flame.returning)
        flame.arrived()
        XCTAssertEqual(flame.state, .at(DesktopPoint(x: 300, y: 200)), "it arrives at the new target, not at rest")
    }

    func testEveryBubbleTransitionKeepsAtMostOneFlame() {
        for reason in [DesktopEndBubble.Reason.closed, .timedOut, .replaced, .cleared] {
            for running in [true, false] {
                var flame = stayed()
                flame.bubbleEnded(reason: reason, rest: rest, taskRunning: running)
                XCTAssertLessThanOrEqual(flame.visibleFlames, 1, "\(reason) \(running)")
            }
        }
    }
}
