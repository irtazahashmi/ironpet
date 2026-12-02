import XCTest
@testable import IronPetKit

final class VoiceTurnDetectorTests: XCTestCase {
    private func run(_ detector: inout VoiceTurnDetector, level: Float, seconds: Double) -> VoiceTurnDetector.Action? {
        var result: VoiceTurnDetector.Action?
        for _ in 0..<Int((seconds * 10).rounded()) { result = result ?? detector.feed(level: level, duration: 0.1) }
        return result
    }

    func testTheDefaultsMatchTheMac() {
        XCTAssertEqual(VoiceTurnDetector.defaultEndPause, 2.5)
        XCTAssertEqual(VoiceTurnDetector.defaultSilence, 20)
    }

    func testLoudSpeechOverPlaybackIsABargeInAfterTheHold() {
        var detector = VoiceTurnDetector()
        detector.playback = true
        XCTAssertNil(run(&detector, level: 0.8, seconds: 0.2), "shorter than the hold")
        XCTAssertEqual(run(&detector, level: 0.8, seconds: 0.2), .bargeIn)
        XCTAssertFalse(detector.playback)
        XCTAssertTrue(detector.hasSpeech, "the message counts as started")
        XCTAssertEqual(run(&detector, level: 0, seconds: 2.8), .endMessage, "and ends after the usual pause")
    }

    func testTheEchoOfThePetsOwnVoiceNeverInterrupts() {
        var detector = VoiceTurnDetector()
        detector.playback = true
        XCTAssertNil(run(&detector, level: 0.4, seconds: 60))
        XCTAssertTrue(detector.playback)
        XCTAssertFalse(detector.hasSpeech)
    }

    func testACoughOrADoorDuringPlaybackDoesNotInterrupt() {
        var detector = VoiceTurnDetector()
        detector.playback = true
        for _ in 0..<5 {
            XCTAssertNil(run(&detector, level: 0.9, seconds: 0.2))
            XCTAssertNil(run(&detector, level: 0.05, seconds: 0.3))
        }
        XCTAssertTrue(detector.playback)
    }

    func testTwentySecondsOfPlaybackDoNotGiveUpTheTurn() {
        var detector = VoiceTurnDetector()
        detector.playback = true
        XCTAssertNil(run(&detector, level: 0.05, seconds: 60))
        detector.playback = false
        XCTAssertNil(run(&detector, level: 0.05, seconds: 19), "the silence limit starts when the reply ends")
        XCTAssertEqual(run(&detector, level: 0.05, seconds: 2), .giveUp)
    }

    func testTheNoiseFloorDoesNotFollowThePetsEchoDuringPlayback() {
        var detector = VoiceTurnDetector()
        let before = detector.noiseFloor
        detector.playback = true
        _ = run(&detector, level: 0.45, seconds: 30)
        XCTAssertEqual(detector.noiseFloor, before)
    }

    func testAMessageEndsAfterTheEndPauseFollowingSpeech() {
        var detector = VoiceTurnDetector()
        XCTAssertNil(run(&detector, level: 0.7, seconds: 1))
        XCTAssertNil(run(&detector, level: 0, seconds: 2.3))
        XCTAssertEqual(run(&detector, level: 0, seconds: 0.4), .endMessage)
    }

    func testAShortPauseInsideASentenceDoesNotEndIt() {
        var detector = VoiceTurnDetector()
        XCTAssertNil(run(&detector, level: 0.7, seconds: 1))
        XCTAssertNil(run(&detector, level: 0, seconds: 1))
        XCTAssertNil(run(&detector, level: 0.7, seconds: 1))
        XCTAssertNil(run(&detector, level: 0, seconds: 2.3))
        XCTAssertEqual(run(&detector, level: 0, seconds: 0.4), .endMessage)
    }

    func testSilenceBeforeAnySpeechGivesUp() {
        var detector = VoiceTurnDetector()
        XCTAssertNil(run(&detector, level: 0, seconds: 19.5))
        XCTAssertEqual(run(&detector, level: 0, seconds: 1), .giveUp)
    }

    func testAClickDoesNotStartAMessage() {
        var detector = VoiceTurnDetector()
        _ = run(&detector, level: 0.7, seconds: 0.2)
        XCTAssertFalse(detector.hasSpeech)
        XCTAssertEqual(run(&detector, level: 0, seconds: 20), .giveUp)
    }

    func testItReportsAnActionOnlyOnce() {
        var detector = VoiceTurnDetector(endPause: 1, silence: 5)
        XCTAssertEqual(run(&detector, level: 0, seconds: 6), .giveUp)
        XCTAssertNil(run(&detector, level: 0, seconds: 6))
    }

    func testSteadyNoiseBelowTheThresholdCountsAsSilence() {
        var detector = VoiceTurnDetector()
        XCTAssertEqual(run(&detector, level: 0.1, seconds: 21), .giveUp)
    }
}
