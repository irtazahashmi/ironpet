import XCTest
@testable import IronPetCore

/// S293, S297, S384 to S387 and S390: the shared barge-in policy, fed numbers and partial transcripts.
final class VoiceBargeInTests: XCTestCase {
    private let loud: Float = 0.05
    private let quiet: Float = 0.001

    func testSoundWhilePlayingPausesAndQuietResumes() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.sound(rms: loud, seconds: 0.02, playing: true), .pause)
        XCTAssertEqual(policy.sound(rms: quiet, seconds: 0.5, playing: true), .none)
        XCTAssertEqual(policy.sound(rms: quiet, seconds: 0.2, playing: true), .resume)
    }

    func testNoiseAFillerAndTheEchoNeverStop() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.partial(residual: "", echoLikely: false, playing: true), .none)
        XCTAssertEqual(policy.partial(residual: "um", echoLikely: false, playing: true), .none)
        XCTAssertEqual(policy.partial(residual: "uh", echoLikely: false, playing: true), .none)
        XCTAssertFalse(policy.stopped)
    }

    func testTheFirstRealWordStopsForGoodAndTheFinalWordsBecomeTheCommand() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.sound(rms: loud, seconds: 0.02, playing: true), .pause)
        XCTAssertEqual(policy.partial(residual: "actually", echoLikely: false, playing: false), .stop(.words), "paused counts as playing")
        XCTAssertEqual(policy.sound(rms: quiet, seconds: 2, playing: true), .none, "it never resumes")
        XCTAssertEqual(policy.final("actually open Calendar"), .command("actually open Calendar"))
    }

    func testAStopOrWaitWordStopsAtOnce() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.partial(residual: "stop", echoLikely: true, playing: true), .stop(.stopWord))
        var wait = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(wait.partial(residual: "wait", echoLikely: false, playing: true), .stop(.stopWord))
    }

    func testASingleWordTheVoiceJustSaidWaitsForOnePartial() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.partial(residual: "open", echoLikely: true, playing: true), .none)
        XCTAssertEqual(policy.partial(residual: "open calendar", echoLikely: false, playing: true), .stop(.words))
    }

    func testAnEchoLikelyWordThatStaysStopsAtTheSecondPartial() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        XCTAssertEqual(policy.partial(residual: "open", echoLikely: true, playing: true), .none)
        XCTAssertEqual(policy.partial(residual: "open", echoLikely: true, playing: true), .stop(.words))
    }

    func testAfterThreeEmptyPausesItStillStopsOnRealWords() {
        var policy = VoiceBargeIn(stopOn: .firstWord)
        for _ in 0..<VoiceBargeIn.selfPauseLimit {
            XCTAssertEqual(policy.sound(rms: loud, seconds: 0.02, playing: true), .pause)
            XCTAssertEqual(policy.sound(rms: quiet, seconds: 1, playing: true), .resume)
        }
        XCTAssertEqual(policy.sound(rms: loud, seconds: 0.02, playing: true), .none)
        XCTAssertTrue(policy.disabled)
        XCTAssertEqual(policy.partial(residual: "actually open Calendar", echoLikely: false, playing: true), .stop(.words))
    }

    func testVoiceModeKeepsItsGatedRuleAndPartialWordsNeverStop() {
        var policy = VoiceBargeIn(stopOn: .gatedSentence)
        XCTAssertEqual(policy.partial(residual: "actually open Calendar", echoLikely: false, playing: true), .none)
        XCTAssertEqual(policy.final("hmm", gateStops: false), .none)
        XCTAssertEqual(policy.final("open Calendar", gateStops: true), .stop(.words))
        XCTAssertEqual(policy.final("open Calendar"), .command("open Calendar"))
        XCTAssertTrue(VoiceBargeIn.gatedStops(verdictStopsReply: true))
        XCTAssertTrue(VoiceBargeIn.mayHold(pauses: 2, holding: false))
        XCTAssertFalse(VoiceBargeIn.mayHold(pauses: 3, holding: false))
        XCTAssertFalse(VoiceBargeIn.mayHold(pauses: 0, holding: true))
    }
}
