import XCTest
@testable import IronPetCore

final class DesktopListenRouteTests: XCTestCase {
    // S313
    func testWithTheModeOnThereIsAlwaysExactlyOneConsumer() {
        for running in [false, true] {
            XCTAssertEqual(DesktopMicRoute.consumer(modeOn: true, taskRunning: running, followUpOpen: true, liveOpen: false), .followUp)
            XCTAssertEqual(DesktopMicRoute.consumer(modeOn: true, taskRunning: running, followUpOpen: false, liveOpen: true), .live)
            XCTAssertEqual(DesktopMicRoute.consumer(modeOn: true, taskRunning: running, followUpOpen: false, liveOpen: false), .startLive,
                           "the end that is handled starts the next session in the same call")
            XCTAssertEqual(DesktopMicRoute.consumer(modeOn: true, taskRunning: running, followUpOpen: true, liveOpen: true), .followUp,
                           "never two consumers: no sentence is handled twice")
            XCTAssertEqual(DesktopMicRoute.consumer(modeOn: false, taskRunning: running, followUpOpen: false, liveOpen: false), .none)
        }
    }

    // S314
    func testTheMicAndTheRingFollowTheModeForEveryEnd() {
        for end in [DesktopListenState.End.done, .fastPath, .failed, .stopped] {
            for speaking in [false, true] {
                let on = DesktopListenState.after(end: end, modeOn: true, speaking: speaking)
                XCTAssertEqual(on, .init(micLive: true, ringOn: true, label: .listening), "\(end)")
                let off = DesktopListenState.after(end: end, modeOn: false, speaking: speaking)
                XCTAssertEqual(off, .init(micLive: false, ringOn: false, label: .endWord), "\(end)")
            }
        }
        for look in [DesktopAvatarLook.done, .failed, .stopped] {
            XCTAssertTrue(look.showsRing(micOpen: true, modeOn: true), "\(look): the listening sign never disappears with the mode on")
            XCTAssertFalse(look.showsRing(micOpen: true, modeOn: false))
        }
        XCTAssertFalse(DesktopAvatarLook.off.showsRing(micOpen: true, modeOn: true))
        XCTAssertFalse(DesktopAvatarLook.done.showsRing(micOpen: false, modeOn: true))
    }

    // S316, the after numbers. The old path (settle 0.7 s, then polling) started the session 700 ms after the end and the words that
    // arrived at 50 ms went to nobody. Now the end starts the session in the same call and feeds it the pre-roll.
    func testWordsSaidRightAfterAFastPathEndReachTheNewSession() {
        var preRoll = DesktopPreRoll()
        var timing = DesktopListenTiming()
        let end = Date(timeIntervalSince1970: 1_000)
        // The mic keeps sending 50 ms chunks (800 samples) for 1 s before the end and 50 ms after it.
        for _ in 0..<20 { preRoll.push([Float](repeating: 0.01, count: 800)) }
        timing.ended(at: end)
        let route = DesktopMicRoute.consumer(modeOn: true, taskRunning: false, followUpOpen: false, liveOpen: false)
        XCTAssertEqual(route, .startLive)
        let first = preRoll.take()
        XCTAssertEqual(first.count, 8_000, "0.5 s at 16 kHz")
        let log = timing.listening(at: end.addingTimeInterval(0.004))
        XCTAssertEqual(log?.ms, 4)
        XCTAssertEqual(log?.line, "Listening again after 4 ms")
        XCTAssertNil(timing.listening(at: end.addingTimeInterval(1)), "once per end")
    }

    func testThePreRollKeepsOnlyTheLastHalfSecond() {
        var preRoll = DesktopPreRoll()
        preRoll.push([Float](repeating: 1, count: 10_000))
        preRoll.push([Float](repeating: 2, count: 4_000))
        let taken = preRoll.take()
        XCTAssertEqual(taken.count, 8_000)
        XCTAssertEqual(taken.suffix(4_000).first, 2)
        XCTAssertEqual(taken.first, 1)
        XCTAssertTrue(preRoll.take().isEmpty)
    }
}
