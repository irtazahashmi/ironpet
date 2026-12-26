import XCTest
@testable import IronPetCore

final class PetFrameClockTests: XCTestCase {
    func testSleepingPetTicksOncePerSecondAtMost() {
        // S1: 10 seconds of ticks at the returned delay is at most 10 ticks.
        let delay = PetFrameClock.nextDelay(.init(sleeping: true, pointer: .near))
        XCTAssertGreaterThanOrEqual(delay, 1)
        XCTAssertLessThanOrEqual(10 / delay, 10)
    }

    func testReduceMotionAndHiddenTickOncePerSecondAtMost() {
        XCTAssertEqual(PetFrameClock.nextDelay(.init(reduceMotion: true, untilNextFrame: 0.1, pointer: .near)), 1)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(hidden: true, untilNextFrame: 0.1)), 1)
    }

    func testIdleLoopWaitsForTheNextFrameBoundary() {
        // S2: a 6 frame row at 0.15 s a frame.
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0.1)), 0.1, accuracy: 1e-9)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0.15)), 0.15, accuracy: 1e-9)
    }

    func testDelayIsNeverBelowOneThirtieth() {
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0.001)), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0)), 1.0 / 30, accuracy: 1e-9)
    }

    func testDragAndOneShotAnimationStaySmooth() {
        XCTAssertEqual(PetFrameClock.nextDelay(.init(dragging: true, untilNextFrame: 0.12)), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(playingOnce: true, untilNextFrame: 0.14)), 1.0 / 30, accuracy: 1e-9)
    }

    func testEyeFollowPollsTheMouseWhileTheFrameHolds() {
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0.3, pointer: .near)), 0.1, accuracy: 1e-9)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(untilNextFrame: 0.3, pointer: .far)), 0.3, accuracy: 1e-9)
        XCTAssertEqual(PetFrameClock.nextDelay(.init(pointer: .far)), 0.5, accuracy: 1e-9)
    }

    func testAStillFrameWithNothingToWatchSleepsOneSecond() {
        XCTAssertEqual(PetFrameClock.nextDelay(.init()), 1)
    }

    func testFollowerMovesOnlyWhenTheAnchorChanges() {
        // S3: 30 ticks with a fixed anchor move once; a move moves once more.
        var follower = AnchorFollower()
        var moves = 0
        let frame = DesktopRect(x: 10, y: 20, width: 100, height: 100)
        for _ in 0..<30 { follower.update(frame, anchoredToMenuBar: false) { _, _ in moves += 1 } }
        XCTAssertEqual(moves, 1)
        let moved = DesktopRect(x: 40, y: 20, width: 100, height: 100)
        for _ in 0..<30 { follower.update(moved, anchoredToMenuBar: false) { _, _ in moves += 1 } }
        XCTAssertEqual(moves, 2)
        follower.update(moved, anchoredToMenuBar: true) { _, _ in moves += 1 }
        XCTAssertEqual(moves, 3)
    }
}
