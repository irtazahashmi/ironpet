import XCTest
@testable import IronPetCore

/// S159-S162: the state machine that pauses a reply when the user starts to speak. These tests feed it numbers. They do not show
/// the real time to silence or whether the speakers make the reply pause itself, which need a Mac with a microphone.
final class DesktopVoiceCutTests: XCTestCase {
    private let loud: Float = 0.05
    private let quiet: Float = 0.001

    func testTheFirstLoudChunkWhilePlayingPausesAtOnce() {
        var cut = DesktopVoiceCut()
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .pause)
        XCTAssertTrue(cut.paused)
    }

    func testNothingHappensWhenNoReplyPlaysOrTheChunkIsQuiet() {
        var cut = DesktopVoiceCut()
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: false), .none)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.02, voicePlaying: true), .none)
        XCTAssertEqual(cut.feed(rms: DesktopVoiceCut.threshold, seconds: 0.02, voicePlaying: true), .none, "the level must be above the threshold")
        XCTAssertFalse(cut.paused)
    }

    func testTheReplyResumesAfterTheHoldOfQuiet() {
        var cut = DesktopVoiceCut()
        _ = cut.feed(rms: loud, seconds: 0.02, voicePlaying: true)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.4, voicePlaying: true), .none)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.3, voicePlaying: true), .resume)
        XCTAssertFalse(cut.paused)
    }

    func testSoundDuringThePauseRestartsTheHold() {
        var cut = DesktopVoiceCut()
        _ = cut.feed(rms: loud, seconds: 0.02, voicePlaying: true)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.5, voicePlaying: true), .none)
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .none)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.5, voicePlaying: true), .none, "the quiet starts again from zero")
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.2, voicePlaying: true), .resume)
    }

    func testThePauseEndsWhenTheReplyStopsPlaying() {
        var cut = DesktopVoiceCut()
        _ = cut.feed(rms: loud, seconds: 0.02, voicePlaying: true)
        XCTAssertEqual(cut.feed(rms: quiet, seconds: 0.02, voicePlaying: false), .none)
        XCTAssertFalse(cut.paused)
    }

    func testAfterThreePausesWithoutWordsTheCutGivesUpForTheReply() {
        var cut = DesktopVoiceCut()
        for _ in 0..<DesktopVoiceCut.selfPauseLimit {
            XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .pause)
            XCTAssertEqual(cut.feed(rms: quiet, seconds: 1, voicePlaying: true), .resume)
        }
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .none)
        XCTAssertTrue(cut.disabled)
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .none, "it stays off for the rest of the reply")
    }

    func testANewReplyStartsTheCountAgain() {
        var cut = DesktopVoiceCut()
        for _ in 0...DesktopVoiceCut.selfPauseLimit {
            _ = cut.feed(rms: loud, seconds: 0.02, voicePlaying: true)
            _ = cut.feed(rms: quiet, seconds: 1, voicePlaying: true)
        }
        XCTAssertTrue(cut.disabled)
        cut.newReply()
        XCTAssertFalse(cut.disabled)
        XCTAssertEqual(cut.pauses, 0)
        XCTAssertEqual(cut.feed(rms: loud, seconds: 0.02, voicePlaying: true), .pause)
    }

    func testConfirmedWordsClearThePauseState() {
        var cut = DesktopVoiceCut()
        _ = cut.feed(rms: loud, seconds: 0.02, voicePlaying: true)
        cut.confirmed()
        XCTAssertFalse(cut.paused)
        XCTAssertEqual(cut.pauses, 0)
    }
}
