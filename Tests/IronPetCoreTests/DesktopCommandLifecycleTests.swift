import XCTest
@testable import IronPetCore

/// Part AM, S331, S332, S336: a command shown as the user's words always ends, and the end is on the card and in the log.
final class DesktopCommandLifecycleTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 5_000)

    func testAShownCommandThatWasSentEndsSent() {
        var life = DesktopCommandLifecycle()
        let id = life.show("play music", at: t0)
        life.finalised(at: t0.addingTimeInterval(1))
        let done = life.resolve(.sent, at: t0.addingTimeInterval(1.1))
        XCTAssertEqual(done?.id, id)
        XCTAssertEqual(done?.outcome, .sent)
        XCTAssertFalse(life.hasOpen)
    }

    func testNewWordsOfTheSameCommandKeepTheIdAndAnEndedOneStartsANewId() {
        var life = DesktopCommandLifecycle()
        let first = life.show("play", at: t0)
        XCTAssertEqual(life.show("play music", at: t0.addingTimeInterval(0.2)), first)
        XCTAssertEqual(life.current?.text, "play music")
        life.resolve(.sent, at: t0.addingTimeInterval(1))
        XCTAssertNotEqual(life.show("pause it", at: t0.addingTimeInterval(5)), first)
    }

    func testEveryWayACommandCanBeDroppedHasItsOwnWords() {
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.noise), "Not sent: it sounded like noise.")
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.notAnswer), "Not sent: I was waiting for yes or no.")
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.busy), "Not sent: the helper was busy; say it again.")
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.keptTalking), "Not sent: you kept talking.")
    }

    /// S331 (a) to (h): whatever the path, a shown command is closed within a second of its final transcript.
    func testNoSequenceLeavesAShownCommandWithoutAnEndAfterOneSecond() {
        let endings: [(String, DesktopCommandLifecycle.Outcome?)] = [
            ("a sent request", .sent), ("a queued sentence", .queued), ("noise", .notSent(.noise)), ("an answer that was not yes or no", .notSent(.notAnswer)),
            ("a busy helper", .notSent(.busy)), ("he talked on", .notSent(.keptTalking)),
            ("a session that ended and told nobody", nil), ("a gate nobody released", nil),
        ]
        for (name, outcome) in endings {
            var life = DesktopCommandLifecycle()
            life.show("some words", at: t0)
            life.finalised(at: t0.addingTimeInterval(0.5))
            if let outcome { life.resolve(outcome, at: t0.addingTimeInterval(0.6)) }
            life.expire(at: t0.addingTimeInterval(1.6))
            XCTAssertFalse(life.hasOpen, "\(name): the command must have an end within 1 s")
            XCTAssertEqual(life.commands.last?.outcome == nil, false, name)
        }
    }

    func testACommandStillOpenOneSecondAfterItsFinalTranscriptIsClosedAsLost() {
        var life = DesktopCommandLifecycle()
        life.show("play music", at: t0)
        life.finalised(at: t0.addingTimeInterval(2))
        XCTAssertTrue(life.expire(at: t0.addingTimeInterval(2.9)).isEmpty, "not yet a second")
        let closed = life.expire(at: t0.addingTimeInterval(3))
        XCTAssertEqual(closed.first?.outcome, .notSent(.lost))
        XCTAssertEqual(DesktopCommandLifecycle.limit, 1)
    }

    func testACommandStillBeingSaidIsNotExpired() {
        var life = DesktopCommandLifecycle()
        life.show("play", at: t0)
        XCTAssertTrue(life.expire(at: t0.addingTimeInterval(30)).isEmpty, "the transcript is not final yet")
    }

    func testTheLogLineHoldsTheEndAndNeverTheWordsOfADroppedNoise() {
        var life = DesktopCommandLifecycle()
        life.show("what a lovely goal", at: t0)
        let noise = life.resolve(.notSent(.noise), at: t0)!
        let line = DesktopCommandLifecycle.logLine(noise)
        XCTAssertTrue(line.contains("Not sent: it sounded like noise."), line)
        XCTAssertFalse(line.contains("lovely"), line)
        life.show("pause the music", at: t0.addingTimeInterval(9))
        let sent = life.resolve(.sent, at: t0.addingTimeInterval(9.5))!
        XCTAssertEqual(DesktopCommandLifecycle.logLine(sent), "Command \"pause the music\": sent")
    }
}
