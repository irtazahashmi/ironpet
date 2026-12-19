import XCTest
@testable import IronPetCore

/// Part AO: what a heard sentence does in every state (S349, S351, S352, S353, S372).
final class DesktopHeardRouteTests: XCTestCase {
    private let words = VoiceGateVerdict(basis: .noModel)
    private let noise = VoiceGateVerdict(basis: .model, label: .noise, confidence: 0.99)
    private let running: [DesktopHeardState] = [.requestInFlight, .acting, .checkTurn, .speaking]

    // MARK: S349

    func testRealWordsAreNeverIgnoredInAnyState() {
        for state in DesktopHeardState.allCases {
            let outcome = DesktopHeardRoute.outcome(transcript: "also open Calendar", verdict: words, state: state)
            XCTAssertNotEqual(outcome, .drop, "\(state)")
        }
    }

    func testEachStateRoutesRealWords() {
        let expected: [DesktopHeardState: DesktopHeardRoute.Outcome] = [
            .idle: .start, .requestInFlight: .queue, .acting: .queue, .checkTurn: .queue, .speaking: .queue,
            .waiting: .wakeWait, .fastPath: .queueNext, .approvalPending: .notSent(DesktopHeardRoute.waitingForAnswer),
        ]
        for state in DesktopHeardState.allCases {
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "also open Calendar", verdict: words, state: state), expected[state], "\(state)")
        }
    }

    func testStopAndWaitWordsActAtOnceInEveryRunningStateWithNoVerdict() {
        for state in DesktopHeardState.allCases where state != .idle {
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "stop", verdict: noise, state: state), .stop(rest: ""), "\(state)")
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "wait", verdict: noise, state: state), .pause, "\(state)")
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "stop, open Calendar instead", verdict: words, state: state), .stop(rest: "open Calendar instead"))
        }
    }

    // MARK: Part AU, S473 and S474

    func testWithNothingRunningTheWholeSentenceStartsARequest() {
        for text in ["pause it", "stop it", "stop the music", "pause the video", "stop", "pause", "halt"] {
            for verdict in [words, noise] {
                XCTAssertEqual(DesktopHeardRoute.outcome(transcript: text, verdict: verdict, state: .idle), .start, text)
            }
        }
    }

    func testALoneHoldOnWordWithNothingRunningIsIgnored() {
        for text in ["wait", "Wait.", "hold on", "hang on", "one second", "never mind", "forget it", "cancel", "please wait"] {
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: text, verdict: noise, state: .idle), .ignoredIdle, text)
        }
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "wait, open Calendar", verdict: words, state: .idle), .start)
    }

    func testASpokenReplyWithNoTaskIsTheSameAsIdle() {
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "pause it", verdict: words, state: .speaking, taskRunning: false), .start)
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "wait", verdict: words, state: .speaking, taskRunning: false), .ignoredIdle)
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "pause it", verdict: words, state: .speaking, taskRunning: true), .pause)
    }

    func testEveryRunningStateKeepsTheInterrupt() {
        let states: [DesktopHeardState] = [.requestInFlight, .acting, .waiting, .checkTurn, .speaking, .fastPath, .approvalPending]
        for state in states {
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "pause it", verdict: words, state: state), .pause, "\(state)")
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "stop", verdict: words, state: state), .stop(rest: ""), "\(state)")
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "stop, open Calendar instead", verdict: words, state: state), .stop(rest: "open Calendar instead"), "\(state)")
        }
    }

    func testTheRedirectTableStartsTheFullTranscriptWhenIdle() {
        XCTAssertEqual(DesktopRedirectRoute.action(state: .idle, transcript: "stop the music", verdict: words, decision: nil), .newRequest("stop the music"))
        XCTAssertEqual(DesktopRedirectRoute.action(state: .idle, transcript: "pause it", verdict: words, decision: nil), .newRequest("pause it"))
        XCTAssertEqual(DesktopRedirectRoute.action(state: .idle, transcript: "wait", verdict: words, decision: nil), .nothingToWaitFor)
    }

    func testAnApprovalTakesOnlyYesOrNo() {
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "yes", verdict: words, state: .approvalPending), .answer(true))
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "no", verdict: words, state: .approvalPending), .answer(false))
        XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "open Safari", verdict: words, state: .approvalPending), .notSent("I was waiting for yes or no."))
    }

    func testNoiseIsDroppedInEveryState() {
        for state in DesktopHeardState.allCases {
            XCTAssertEqual(DesktopHeardRoute.outcome(transcript: "uh huh yeah", verdict: noise, state: state), .drop, "\(state)")
        }
    }

    // MARK: S372, the redirect table

    func testRedirectTableHasACellForEveryState() {
        func action(_ state: DesktopHeardState, _ text: String = "actually open my calendar", decision: DesktopRedirectRoute.Decision? = nil,
                    verdict: VoiceGateVerdict? = nil) -> DesktopRedirectRoute.Action {
            DesktopRedirectRoute.action(state: state, transcript: text, verdict: verdict ?? words, decision: decision)
        }
        let replace = DesktopRedirectRoute.Decision.replace(task: "open my calendar")
        // Listening and idle: a new request.
        XCTAssertEqual(action(.idle), .newRequest("actually open my calendar"))
        for state in running + [.waiting, .approvalPending] {
            // A stop or wait word acts at once, with no decision call.
            XCTAssertEqual(action(state, "stop"), .stopNow(rest: ""), "\(state)")
            XCTAssertEqual(action(state, "wait"), .pause, "\(state)")
            // Other real words ask the decider first.
            XCTAssertEqual(action(state), .askDecider, "\(state)")
            XCTAssertEqual(action(state, decision: replace), .replace("open my calendar"), "\(state)")
            // Noise changes nothing.
            XCTAssertEqual(action(state, "uh", verdict: noise), .drop, "\(state)")
        }
        for state in running { XCTAssertEqual(action(state, decision: .add), .add, "\(state)") }
        XCTAssertEqual(action(.waiting, decision: .add), .wakeWait, "an add wakes the wait")
        XCTAssertEqual(action(.approvalPending, decision: .add), .notSent(DesktopHeardRoute.waitingForAnswer))
        XCTAssertEqual(action(.approvalPending, "yes"), .answer(true), "a yes answers with no decision call")
        XCTAssertEqual(action(.fastPath), .queueNext)
        XCTAssertTrue(DesktopRedirectRoute.stopsSpeech(state: .speaking))
        XCTAssertFalse(DesktopRedirectRoute.stopsSpeech(state: .acting))
    }

    // MARK: S350 and S352, the queue

    func testEachItemEndsExactlyOnce() {
        var queue = DesktopHeardQueue()
        let start = Date(timeIntervalSince1970: 0)
        for number in 1...3 { XCTAssertEqual(queue.add("say \(number)", arrived: start.addingTimeInterval(Double(number))), .queued(id: number)) }
        XCTAssertEqual(queue.deliver().map(\.text), ["say 1", "say 2", "say 3"], "three sentences are delivered together in order")
        XCTAssertTrue(queue.deliver().isEmpty, "never delivered twice")
        XCTAssertNil(queue.startNext(), "and never run as well")
        _ = queue.add("later", arrived: start)
        XCTAssertEqual(queue.startNext(), "later")
        XCTAssertNil(queue.startNext())
        queue.drop("dropped by the stop")
        XCTAssertEqual(queue.items.compactMap(\.end).count, 4)
    }

    func testTheQueueHoldsFiveAndAnItemEndsOnceWhateverComesNext() {
        var queue = DesktopHeardQueue()
        for number in 1...5 { queue.add("n\(number)", arrived: Date()) }
        XCTAssertEqual(queue.add("n6", arrived: Date()), .tooMany)
        XCTAssertEqual(queue.count, 5)
        queue.drop(id: 2, "replaced")
        queue.drop(id: 2, "again")
        XCTAssertEqual(queue.items.first { $0.id == 2 }?.end, .notSent("replaced"), "a second end is ignored")
        XCTAssertEqual(queue.deliver().count, 4)
        XCTAssertEqual(queue.items.first { $0.id == 6 }?.end, .notSent(DesktopHeardQueue.tooManyText))
    }

    // MARK: S353, the label

    func testTheLabelSaysHeardAndCutsLongWords() {
        XCTAssertEqual(DesktopStatusLabel.text(for: .heard("also open Calendar")), "Heard: also open Calendar")
        let long = DesktopStatusLabel.text(for: .heard("also open the calendar and add a meeting with the whole team"))
        XCTAssertLessThanOrEqual(long?.count ?? 99, DesktopStatusLabel.maxLength)
        XCTAssertTrue(long?.hasPrefix("Heard: also open the") == true)
    }

    func testTheLabelNeverShowsTypedText() {
        let text = DesktopStatusLabel.text(for: .heard("type my password is hunter2"))
        XCTAssertEqual(text, "Heard: typing text")
    }

    func testAHeardStepWinsOverTheLooksWordAndTheLookWordReturns() {
        XCTAssertEqual(DesktopStatusModel.make(look: .thinking, step: .heard("also open Calendar"), modeOn: true, setting: true), "Heard: also open Calendar")
        XCTAssertEqual(DesktopStatusModel.make(look: .thinking, step: .thinking, modeOn: true, setting: true), "Thinking")
    }

    // MARK: S351, every way a request starts

    func testEveryRequestKindGetsTheFollowUpListenerWhileTheModeIsOn() {
        // `desktop_do`, a shortcut on the recorder path, a follow-up or leftover request, a fast path: all `.other`.
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: true, micOpen: true, followUpOpen: false, liveOpen: false, start: .other), .open)
        // A live session that waits for a first sentence is put aside.
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: true, micOpen: true, followUpOpen: false, liveOpen: true, start: .other), .replaceLive)
        // A request the live session sent early keeps the live session until its speech ends.
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: true, micOpen: true, followUpOpen: false, liveOpen: true, start: .liveEarly), .keep)
        // The listener already open, no mode, or no microphone: nothing to open.
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: true, micOpen: true, followUpOpen: true, liveOpen: false, start: .other), .keep)
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: false, micOpen: true, followUpOpen: false, liveOpen: false, start: .other), .keep)
        XCTAssertEqual(DesktopMicRoute.followUp(modeOn: true, micOpen: false, followUpOpen: false, liveOpen: false, start: .other), .keep)
    }

    // MARK: Decisions carry no words into the log

    func testTheNotSentReasonsHaveText() {
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.tooMany), "Not sent: too many at once; say it again.")
        XCTAssertEqual(DesktopCommandLifecycle.notSentText(.replaced), "Not sent: replaced by your new request.")
    }

    func testTheReplacedEndingHasItsOwnWordAndNotice() {
        XCTAssertEqual(DesktopStatusLabel.endingWord(.stopped(by: .replaced("open Calendar")), check: .notRun), "Replaced")
        let replaced = DesktopRequestOutcome(reason: .stopped(by: .replaced("open Calendar")), check: .notRun, summary: "")
        XCTAssertEqual(DesktopEndNotice.make(for: replaced).text, "Replaced by your new request: open Calendar.", "the Helper log keeps the words")
        XCTAssertNil(DesktopEndNotice.notice(for: replaced), "part BB: a redirect shows no card")
    }
}
