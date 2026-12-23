import XCTest
@testable import IronPetCore

/// Part AR: with a saved spot the flame rests there and returns there (S425, S426, S433).
final class DesktopFlameRestTests: XCTestCase {
    private let beside = DesktopPoint(x: 100, y: 100)
    private let home = DesktopPoint(x: 900, y: 400)
    private let task = DesktopPoint(x: 400, y: 300)

    func testTheModeTurningOnShowsTheFlameAtTheSavedSpot() {
        var flame = DesktopFlamePosition()
        flame.setHome(home)
        flame.show(rest: beside)
        XCTAssertEqual(flame.state, .rest(home))
        XCTAssertEqual(flame.visibleFlames, 1)
    }

    func testTheReturnFlightGoesToTheSavedSpotNotBesideThePet() {
        var flame = DesktopFlamePosition()
        flame.setHome(home)
        flame.show(rest: beside)
        flame.fly(to: task)
        flame.arrived()
        flame.finished()
        XCTAssertTrue(flame.bubbleEnded(reason: .closed, rest: beside, taskRunning: false))
        XCTAssertEqual(flame.state, .flying(from: task, to: home))
        flame.arrived()
        XCTAssertEqual(flame.state, .rest(home))
    }

    func testNoBubbleReturnsToTheSavedSpotAtOnce() {
        var flame = DesktopFlamePosition()
        flame.setHome(home)
        flame.show(rest: beside)
        flame.fly(to: task)
        XCTAssertTrue(flame.finishedWithoutBubble(rest: beside))
        XCTAssertEqual(flame.state, .flying(from: task, to: home))
    }

    func testWithoutASavedSpotTheReturnStillGoesBesideThePet() {
        var flame = DesktopFlamePosition()
        flame.show(rest: beside)
        flame.fly(to: task)
        flame.finished()
        XCTAssertTrue(flame.bubbleEnded(reason: .timedOut, rest: beside, taskRunning: false))
        XCTAssertEqual(flame.state, .flying(from: task, to: beside))
    }

    func testDraggingThePetDoesNotMoveAFlameWithASavedSpot() {
        var flame = DesktopFlamePosition()
        flame.setHome(home)
        flame.show(rest: beside)
        flame.petMoved(rest: DesktopPoint(x: 700, y: 700))
        XCTAssertEqual(flame.state, .rest(home))
        var free = DesktopFlamePosition()
        free.show(rest: beside)
        free.petMoved(rest: DesktopPoint(x: 700, y: 700))
        XCTAssertEqual(free.state, .rest(DesktopPoint(x: 700, y: 700)), "without a spot it follows the pet, as before")
    }

    func testTheResetSendsTheFlameBesideThePet() {
        var flame = DesktopFlamePosition()
        flame.setHome(home)
        flame.show(rest: beside)
        flame.setHome(nil)
        XCTAssertTrue(flame.resetHome(rest: beside))
        XCTAssertEqual(flame.state, .flying(from: home, to: beside))
        flame.arrived()
        XCTAssertEqual(flame.state, .rest(beside))
    }

    func testADropAtTheSavedSpotMovesTheFlameThereWithoutAFlightAndEndsAnEndBubbleAsClosed() {
        var flame = DesktopFlamePosition()
        flame.show(rest: beside)
        flame.fly(to: task)
        flame.arrived()
        flame.finished()
        let dropped = DesktopPoint(x: 1000, y: 500)
        flame.moveHome(to: dropped)
        XCTAssertEqual(flame.state, .rest(dropped), "the flame stays at the new spot")
        XCTAssertFalse(flame.bubbleEnded(reason: .closed, rest: beside, taskRunning: false), "the closed bubble has nowhere to fly")
        XCTAssertEqual(flame.state, .rest(dropped))
    }

    func testTheCardSideStillFacesTheMiddleOfTheDisplayFromTheSavedSpot() {
        let display = DesktopRect(x: 0, y: 0, width: 1440, height: 875)
        XCTAssertEqual(DesktopFlamePosition.cardSide(at: DesktopPoint(x: 1400, y: 300), display: display), .left)
        XCTAssertEqual(DesktopFlamePosition.cardSide(at: DesktopPoint(x: 40, y: 300), display: display), .right)
    }

    func testTheReturnedLineSaysRestingSpotWhenOneIsSaved() {
        XCTAssertEqual(DesktopEndBubble.returnedLine(.closed, savedSpot: true), "Flame returned to its resting spot: bubble closed")
        XCTAssertEqual(DesktopEndBubble.returnedLine(nil, savedSpot: true), "Flame returned to its resting spot: no bubble")
        XCTAssertEqual(DesktopEndBubble.returnedLine(.timedOut, savedSpot: false), "Flame returned to the pet: bubble timed out")
    }
}
