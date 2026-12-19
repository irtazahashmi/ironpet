import XCTest
@testable import IronPetCore

/// Part BB: what an end shows him (S642, S643, S646). A message only for an answer he asked for, his input or a failure.
final class DesktopEndPresentationCoreTests: XCTestCase {
    private enum Expected { case none, answer, input, failure }

    private func outcome(_ reason: DesktopEndReason, _ check: DesktopEndCheck.Result = .passed, summary: String = "Did it.", answer: String = "") -> DesktopRequestOutcome {
        DesktopRequestOutcome(reason: reason, check: check, summary: summary, answer: answer)
    }

    private func kind(_ presentation: DesktopEndPresentation) -> Expected {
        switch presentation {
        case .none: return .none
        case .answer: return .answer
        case .input: return .input
        case .failure: return .failure
        }
    }

    /// The map of decision 2. The switch has no default, so a new `DesktopEndReason` or `Stopper` does not compile until it is listed.
    private func expected(_ reason: DesktopEndReason) -> Expected {
        switch reason {
        case .done(let how):
            switch how {
            case .done: return .none
            case .partial, .wrongResult, .notFound, .failed: return .failure
            }
        case .fastCommand: return .none
        case .moneyLimit, .noProgress, .error, .modelStalled: return .failure
        case .declined: return .none
        case .stopped(let by):
            switch by {
            case .voice, .esc, .shortcut, .helperX, .taskX, .replaced: return .none
            case .mainAgent, .moneyLimit, .modeOff: return .failure
            }
        case .modeOff(let off, _): return off.notifies ? .failure : .none
        case .handedOver: return .none
        case .question: return .input
        }
    }

    // S642
    func testEveryEndReasonMapsAsDecision2SaysWithACheckThatPassed() {
        for example in DesktopRequestOutcome.examples where example.check == .passed || example.check == .notRun && !isSuccess(example.reason) {
            let reason = example.reason
            if case .fastCommand = reason { continue }
            if case .stopped(let by) = reason, case .modeOff = by { continue }
            XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(reason, .passed))), expected(reason), "\(reason)")
        }
        // The three stoppers the examples do not list.
        for off in [DesktopModeOffReason.shortcut, .call(apps: ["x"])] {
            XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.stopped(by: .modeOff(off))))), off.notifies ? .failure : .none)
        }
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.stopped(by: .moneyLimit(3))))), .failure)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.stopped(by: .replaced("open Mail"))))), .none)
    }

    private func isSuccess(_ reason: DesktopEndReason) -> Bool {
        if case .done(.done) = reason { return true }
        if case .fastCommand = reason { return true }
        return false
    }

    func testASuccessShowsNothingWithoutAnAnswerWhateverItsSummaryReadsLike() {
        XCTAssertEqual(DesktopEndPresentation.decide(outcome(.done(.done))), .none)
        let report = outcome(.done(.done), summary: "I opened Calendar and clicked the Gym event. It shows Tuesday at 18:00.")
        XCTAssertEqual(DesktopEndPresentation.decide(report), .none, "a summary that reads like an answer is not one: the field decides")
        XCTAssertNil(DesktopEndNotice.notice(for: report), "no notice, so no bubble")
    }

    func testAnAnswerIsShownAndSpokenAndHoldsLongerThanANotice() throws {
        let asked = outcome(.done(.done), summary: "Read the calendar.", answer: "Your next gym session is Tuesday at 18:00.")
        XCTAssertEqual(DesktopEndPresentation.decide(asked), .answer("Your next gym session is Tuesday at 18:00."))
        let notice = try XCTUnwrap(DesktopEndNotice.notice(for: asked))
        XCTAssertEqual(notice.text, "Your next gym session is Tuesday at 18:00.")
        XCTAssertEqual(notice.spoken, notice.text)
        XCTAssertGreaterThan(notice.hold(spokenSeconds: 0), DesktopEndNotice.noticeSeconds, "he has to read it")
        XCTAssertEqual(DesktopEndPresentation.decide(outcome(.done(.done), answer: "  ")), .none, "a blank answer is no answer")
    }

    func testACheckThatDidNotRunOrFailedIsAFailureEvenWithAnAnswerOnlyWhenItFailed() {
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.done(.done), .failed))), .failure)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.done(.done), .notRun))), .failure)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.done(.done), .notRun, answer: "Tuesday."))), .answer, "the answer is what he asked for")
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.done(.done), .failed, answer: "Tuesday."))), .failure)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.fastCommand, .passed))), .none)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.fastCommand, .notRun))), .failure)
        XCTAssertEqual(kind(DesktopEndPresentation.decide(outcome(.fastCommand, .failed))), .failure)
    }

    func testAFailureKeepsItsPlainTextWithTheReason() {
        XCTAssertEqual(DesktopEndPresentation.decide(outcome(.done(.partial), summary: "2 of 5 done.")), .failure("Partly done: 2 of 5 done."))
        XCTAssertEqual(DesktopEndPresentation.decide(outcome(.noProgress(why: "the same action ran three times"), summary: "")),
                       .failure("Stopped because nothing changed on screen: the same action ran three times"))
        XCTAssertEqual(DesktopEndPresentation.decide(outcome(.error(message: "The key is missing."), summary: "")), .failure("Stopped because of an error: The key is missing."))
    }

    func testAnAcceptedNeedsUserBlockerEndsAsAQuestionToHim() throws {
        var result = DesktopAgentResult(kind: .failed, path: "model", summary: "Partly done: stopped at the sign in.", resumable: true, shortfall: .partial)
        result.blocker = DesktopEndGuard.Blocker(kind: "needs_user", reason: "Type your password in Safari, then say go on.")
        let ended = try XCTUnwrap(DesktopRequestOutcome(result: result, targetName: "Ghost"))
        XCTAssertEqual(DesktopEndPresentation.decide(ended), .input("Type your password in Safari, then say go on."))
        var other = result
        other.blocker = DesktopEndGuard.Blocker(kind: "app_closed", reason: "Chrome closed")
        let closed = try XCTUnwrap(DesktopRequestOutcome(result: other, targetName: "Ghost"))
        XCTAssertEqual(kind(DesktopEndPresentation.decide(closed)), .failure, "an accepted partial of another kind is a failure card")
    }

    // S721: a permission prompt that waits for the user is a question card, which does not time out.
    func testAPermissionPromptBlockerEndsAsAQuestionCardThatStays() throws {
        var result = DesktopAgentResult(kind: .failed, path: "model", summary: "Partly done: waiting for a permission prompt.", resumable: true, shortfall: .partial)
        result.blocker = DesktopEndGuard.Blocker(kind: "needs_user", reason: "Bench Fixture asks for access to your files. Answer it, then say go on.")
        let ended = try XCTUnwrap(DesktopRequestOutcome(result: result, targetName: "Ghost"))
        let notice = DesktopEndNotice.make(for: ended)
        XCTAssertEqual(notice.kind, .question)
        XCTAssertEqual(notice.text, "Bench Fixture asks for access to your files. Answer it, then say go on.")
        XCTAssertNil(DesktopCard.question(notice.text).lifetime, "a question stays until it is answered")
    }

    func testTheResultCarriesTheAnswerIntoTheOutcomeOnlyForASuccess() throws {
        var result = DesktopAgentResult(kind: .done, path: "model", summary: "Read it.")
        result.check = .passed
        result.answer = "Tuesday at 18:00."
        XCTAssertEqual(try XCTUnwrap(DesktopRequestOutcome(result: result, targetName: "Ghost")).answer, "Tuesday at 18:00.")
        var handed = result
        handed.handedOver = true
        XCTAssertEqual(DesktopEndPresentation.decide(try XCTUnwrap(DesktopRequestOutcome(result: handed, targetName: "Ghost"))), .none, "no Passed to card")
    }

    func testTheReasonLineAndTheReturnWordNameEachEnd() {
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .voice)), "Stopped by the user (voice)")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .esc)), "Stopped by the user (Esc)")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .shortcut)), "Stopped by the user (shortcut)")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .helperX)), "Stopped by the user (the x)")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .taskX)), "Stopped by the user (the task chip's x)")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .moneyLimit(10)), "Stopped: money limit")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .noProgress(why: "x")), "Stopped: no progress")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .modelStalled), "Stopped: the model stalled")
        XCTAssertEqual(DesktopEndPresentation.reasonLine(for: .stopped(by: .replaced("x"))), "Stopped: replaced by a new request")
        XCTAssertNil(DesktopEndPresentation.reasonLine(for: .done(.done)))
        XCTAssertEqual(DesktopEndPresentation.returnWord(for: .stopped(by: .voice)), "stop")
        XCTAssertEqual(DesktopEndPresentation.returnWord(for: .done(.done)), "done")
        XCTAssertEqual(DesktopEndPresentation.returnWord(for: .handedOver("Ghost")), "no message")
    }

    // S644
    func testAnAnswerIsSpokenWhenSpeakingIsOnAndAnEndWithNoMessageHasNothingToSpeak() throws {
        let context = DesktopEndNotice.SpeakContext(speechOn: true, quiet: false, voiceModeActive: false, chatReading: false, startedByChat: false, speakReplies: true)
        let answer = try XCTUnwrap(DesktopEndNotice.notice(for: outcome(.done(.done), answer: "Tuesday at 18:00.")))
        XCTAssertTrue(DesktopEndNotice.speaks(answer, context: context))
        for none in [outcome(.done(.done)), outcome(.stopped(by: .voice)), outcome(.fastCommand), outcome(.declined), outcome(.handedOver("Ghost"))] {
            XCTAssertNil(DesktopEndNotice.notice(for: none), "nothing to say aloud: \(none.reason)")
        }
    }

    // S643
    func testTheEndedReasonFliesTheFlameHomeFromWhereverItStandsAndEveryOtherEndHasItsLine() {
        var flame = DesktopFlamePosition()
        let rest = DesktopPoint(x: 100, y: 100)
        flame.show(rest: rest)
        flame.fly(to: DesktopPoint(x: 700, y: 500))
        flame.finished()
        XCTAssertTrue(flame.bubbleEnded(reason: .ended, rest: rest, taskRunning: true), "a stop reaches here while the task unwinds")
        XCTAssertTrue(flame.returning)
        guard case .flying(_, let to) = flame.state else { return XCTFail("\(flame.state)") }
        XCTAssertEqual(to, rest)

        var bubble = DesktopEndBubble()
        XCTAssertNil(bubble.end(.ended), "a bubble that never started has nothing to end, so none end starts one")
        XCTAssertFalse(bubble.isShown)
        XCTAssertEqual(DesktopEndBubble.returnedLine(.ended), "Flame returned to the pet: no message")
        XCTAssertEqual(DesktopEndBubble.returnedLine(.ended, savedSpot: true, because: "stop"), "Flame returned to its resting spot: stop")
    }

    // S646
    @MainActor
    func testDoneHasTheOptionalAnswerTheProviderSendsAndThePromptAndSkillSayWhenToUseIt() async throws {
        let finish = try XCTUnwrap(DesktopAgentTools.all.first { $0.name == "done" })
        let props = try XCTUnwrap(finish.schema["properties"] as? [String: Any])
        let answer = try XCTUnwrap(props["answer"] as? [String: Any])
        XCTAssertEqual(answer["description"] as? String, "The information the user asked for, such as the time of an event or what a text says. Leave it out when you only did something.")
        XCTAssertFalse(finish.required.contains("answer"), "it is optional")
        let line = "- When the user asked for information, put it in done's answer. When you only did something, leave answer out: the user sees nothing and the helper listens again."
        XCTAssertTrue(DesktopAgentPrompt.system.contains(line))
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("When the user asked for information, the helper puts it in done's answer and the user sees it. When it only did something, it leaves answer out"), skill)
        let anthropic = try AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all)
        XCTAssertTrue(String(decoding: anthropic, as: UTF8.self).contains("The information the user asked for"))
        let openAI = try OpenAIDesktopProvider(model: "gpt-test", key: { "k" }, transport: FakeTransport())
            .body(history: [.user("hi")], screen: DesktopScreenBlock(text: ""), system: "s", tools: DesktopAgentTools.all)
        XCTAssertTrue(String(decoding: openAI, as: UTF8.self).contains("The information the user asked for"))
    }
}

/// The agent's side: `done`'s answer reaches the result, and the log keeps the summary of a page that is not storable out of the row.
@MainActor
final class DesktopEndPresentationAgentTests: XCTestCase {
    private func run(_ args: [String: Any], screen: FakeScreen? = nil) async -> (DesktopAgentResult, DesktopAgent) {
        let screen = screen ?? FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "done", args: args)]]) }
        let result = await agent.run(transcript: "when is my next gym appointment", timing: DesktopTiming(), gate: nil)
        return (result, agent)
    }

    func testTheAnswerOfDoneReachesTheResultAndOnlyThere() async {
        let (result, _) = await run(["summary": "Read the calendar.", "check": "Calendar shows the event.", "outcome": "done", "answer": "  Tuesday at 18:00.  "])
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.answer, "Tuesday at 18:00.", "trimmed")
        XCTAssertEqual(result.summary, "Read the calendar.", "the summary stays for the log")
    }

    func testADoneWithNoAnswerHasNone() async {
        let (result, _) = await run(["summary": "Opened Calendar.", "check": "Calendar is in front.", "outcome": "done"])
        XCTAssertNil(result.answer)
        let (blank, _) = await run(["summary": "Opened Calendar.", "check": "Calendar is in front.", "outcome": "done", "answer": "   "])
        XCTAssertNil(blank.answer)
    }

    // S645
    func testThePageThatIsNotStorableKeepsOnlyTheFactThatASummaryExisted() async throws {
        let screen = FakeScreen()
        var frame = DesktopFrameFacts(app: "Google Chrome", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
        frame.pageNotStorable = true
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nGoogle Chrome", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800),
                               log: [frame.logLine], frame: frame)
        }
        let (_, agent) = await run(["summary": "Played file:///Users/me/Projects/tetris.html", "check": "The board shows it.", "outcome": "done"], screen: screen)
        let entry = try XCTUnwrap(agent.activity.entries(at: Date()).first)
        XCTAssertEqual(entry.summary, "summary not stored (page not storable)")
        XCTAssertFalse(entry.summary.contains("/Users/") || entry.summary.contains("file://"))
    }

    func testAnEndedTaskWithAStorablePageKeepsItsSummaryInTheRow() async throws {
        let (_, agent) = await run(["summary": "Opened Calendar.", "check": "Calendar is in front.", "outcome": "done"])
        let entry = try XCTUnwrap(agent.activity.entries(at: Date()).first)
        XCTAssertEqual(entry.summary, "Opened Calendar.", "the log keeps the model's summary for an end that shows nothing")
    }
}
