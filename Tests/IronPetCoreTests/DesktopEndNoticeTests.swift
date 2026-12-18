import XCTest
@testable import IronPetCore

/// S81 to S87: the notice at every end of a request, the `done` outcome, and how the endings read in the logs.
@MainActor
final class DesktopEndNoticeTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func notice(_ reason: DesktopEndReason, _ check: DesktopEndCheck.Result = .passed, _ summary: String = "") -> DesktopEndNotice {
        DesktopEndNotice.make(reason: reason, check: check, summary: summary)
    }

    // S81 and S218
    func testEveryReasonGivesTheCardAndTheSpokenLineOfTheTable() async {
        let summary = "Opened YouTube in the default profile, not Work."
        XCTAssertEqual(notice(.done(.done), .passed, "Opened YouTube."),
                       DesktopEndNotice(text: "Opened YouTube.", spoken: "Opened YouTube.", kind: .notice, closable: true))
        let unchecked = "Finished, but I could not check the result on screen. Opened YouTube."
        XCTAssertEqual(notice(.done(.done), .notRun, "Opened YouTube."), DesktopEndNotice(text: unchecked, spoken: unchecked, kind: .failure, closable: true))
        XCTAssertEqual(notice(.done(.done), .failed, "The page did not open.").text, "Not done: The page did not open.")
        XCTAssertEqual(notice(.done(.partial), .failed, summary).text, "Partly done: " + summary)
        XCTAssertEqual(notice(.done(.wrongResult), .failed, summary).text, "Wrong result: " + summary)
        XCTAssertEqual(notice(.done(.notFound), .passed, summary).text, "Not found: " + summary)
        XCTAssertEqual(notice(.done(.failed), .notRun, summary).text, "Failed: " + summary)
        XCTAssertEqual(notice(.done(.failed), .notRun, summary).spoken, "Failed: " + summary)
        XCTAssertEqual(notice(.moneyLimit(10)).text, "Stopped at the $10.00 limit for one task. Change it in Settings.")
        XCTAssertEqual(notice(.noProgress(why: "the same click ran three times."), .notRun, "2 of 5 done.").text,
                       "Stopped because nothing changed on screen: the same click ran three times. 2 of 5 done.")
        XCTAssertEqual(notice(.error(message: "The key is missing.")).text, "Stopped because of an error: The key is missing.")
        XCTAssertEqual(notice(.modelStalled), DesktopEndNotice(text: "The model stopped answering. Say continue to try again.", spoken: "The model stopped answering. Say continue to try again.", kind: .failure, closable: true))
        XCTAssertEqual(notice(.declined), DesktopEndNotice(text: "Cancelled: you said no.", spoken: nil, kind: .notice, closable: true))
        XCTAssertEqual(notice(.handedOver("Ghost")), DesktopEndNotice(text: "Passed to Ghost.", spoken: nil, kind: .notice, closable: true))
        XCTAssertEqual(notice(.question("Which one?")), DesktopEndNotice(text: "Which one?", spoken: "Which one?", kind: .question, closable: true))
        let stops: [(DesktopTask.Stopper, String, Bool)] = [(.voice, "Stopped: you said stop.", false), (.esc, "Stopped with Esc.", false),
            (.shortcut, "Stopped with the shortcut.", false), (.helperX, "Stopped with the x.", false), (.taskX, "Stopped with the x.", false),
            (.mainAgent, "Stopped by the main assistant.", true)]
        for (by, text, said) in stops {
            let made = notice(.stopped(by: by))
            XCTAssertEqual(made.text, text)
            XCTAssertEqual(made.spoken, said ? text : nil, "a stop the user caused is written and not said")
        }
        XCTAssertEqual(notice(.modeOff(.shortcut, taskRunning: true)).text, "Stopped: desktop mode turned off.")
        XCTAssertNil(notice(.modeOff(.shortcut, taskRunning: true)).spoken)
        XCTAssertEqual(notice(.modeOff(.lockedScreen, taskRunning: true)).text, DesktopModeOffReason.lockedScreen.text)
        XCTAssertEqual(notice(.modeOff(.lockedScreen, taskRunning: true)).spoken, DesktopModeOffReason.lockedScreen.text)
    }

    func testTheSpokenLineOfASuccessIsItsFirstSentenceOrDoneWhenLong() async {
        XCTAssertEqual(DesktopEndNotice.spokenLine("Opened Safari. It is on the second display."), "Opened Safari.")
        XCTAssertEqual(DesktopEndNotice.spokenLine("Opened version 1.2 of Safari"), "Opened version 1.2 of Safari")
        let long = (1...25).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertEqual(DesktopEndNotice.spokenLine(long), "Done.")
        XCTAssertEqual(DesktopEndNotice.spokenLine("  "), "Done.")
    }

    // S82 and S218: every pair has a written reason, and only a passed done reads like a bare done line
    func testEveryPairIsListedHasAWrittenReasonAndOnlyAPassedDoneIsTheSummaryAlone() async {
        // The exhaustive switch stops compiling when a reason is added without an example.
        func covered(_ reason: DesktopEndReason) -> String {
            switch reason {
            case .done: return "done"
            case .fastCommand: return "fast"
            case .moneyLimit: return "moneyLimit"
            case .noProgress: return "noProgress"
            case .error: return "error"
            case .modelStalled: return "modelStalled"
            case .declined: return "declined"
            case .stopped: return "stopped"
            case .modeOff: return "modeOff"
            case .handedOver: return "handedOver"
            case .question: return "question"
            }
        }
        XCTAssertEqual(Set(DesktopRequestOutcome.examples.map { covered($0.reason) }).count, 11)
        for example in DesktopRequestOutcome.examples {
            let made = DesktopEndNotice.make(for: example)
            XCTAssertFalse(made.text.isEmpty)
            XCTAssertTrue(made.closable)
            let bare = ["Done.", "Done", "Opened YouTube.", "Scrolled down."]
            if case .done(.done) = example.reason, example.check == .passed { continue }
            if case .fastCommand = example.reason, example.check == .passed { continue }
            if case .question = example.reason { continue }
            XCTAssertFalse(bare.contains(made.text), "\(example.reason) \(example.check) reads like a bare done line: \(made.text)")
        }
    }

    func testOnlyIgnoredGivesNoOutcomeAndEachResultMapsToItsReason() async {
        func result(_ kind: DesktopAgentResult.Kind, summary: String = "Text.", handedOver: Bool = false,
                    shortfall: DesktopAgentResult.Shortfall? = nil, check: DesktopEndCheck.Result = .passed) -> DesktopAgentResult {
            var made = DesktopAgentResult(kind: kind, path: "p", summary: summary, handedOver: handedOver, shortfall: shortfall)
            made.check = check
            return made
        }
        func reason(_ r: DesktopAgentResult) -> DesktopEndReason? { DesktopRequestOutcome(result: r, targetName: "Ghost")?.reason }
        XCTAssertNil(reason(result(.ignored)))
        XCTAssertEqual(reason(result(.done)), .done(.done))
        XCTAssertEqual(reason(result(.done, handedOver: true)), .handedOver("Ghost"))
        XCTAssertEqual(reason(result(.done, summary: "Which one?")), .question("Which one?"))
        XCTAssertEqual(reason(result(.failed)), .done(.failed))
        XCTAssertEqual(reason(result(.failed, check: .failed)), .done(.failed), "a done with outcome failed names itself")
        var fastFailed = DesktopAgentResult(kind: .failed, path: "fast path, no model call", summary: "the page did not move.")
        fastFailed.check = .failed
        XCTAssertEqual(reason(fastFailed), .fastCommand, "a failed fast-path command is Not done")
        var early = result(.failed)
        early.early = .noProgress(why: "nothing moved.")
        XCTAssertEqual(reason(early), .noProgress(why: "nothing moved."))
        early.early = .error(message: "The key is missing.")
        XCTAssertEqual(reason(early), .error(message: "The key is missing."))
        XCTAssertEqual(reason(result(.stopped)), .stopped(by: .voice))
        var esc = result(.stopped)
        esc.stopper = .esc
        XCTAssertEqual(reason(esc), .stopped(by: .esc))
        XCTAssertEqual(reason(result(.declined)), .declined)
        XCTAssertEqual(reason(result(.failed, shortfall: .partial)), .done(.partial))
        XCTAssertEqual(reason(result(.failed, shortfall: .wrongResult)), .done(.wrongResult))
        XCTAssertEqual(reason(result(.failed, shortfall: .notFound)), .done(.notFound))
        var limit = result(.stopped)
        limit.moneyLimit = 10
        XCTAssertEqual(reason(limit), .moneyLimit(10))
        var fast = DesktopAgentResult(kind: .done, path: "fast path, no model call", summary: "Scrolled down.")
        fast.check = .notRun
        XCTAssertEqual(reason(fast), .fastCommand)
    }

    // S83
    func testTheLineIsSpokenOnlyWhenAllFiveConditionsAllowIt() async {
        let notice = DesktopEndNotice.make(reason: .done(.done), check: .passed, summary: "Opened Safari.")
        let ok = DesktopEndNotice.SpeakContext(speechOn: true, quiet: false, voiceModeActive: false, chatReading: false, startedByChat: false, speakReplies: true)
        XCTAssertTrue(DesktopEndNotice.speaks(notice, context: ok))
        var off = ok; off.speechOn = false
        var quiet = ok; quiet.quiet = true
        var voice = ok; voice.voiceModeActive = true
        var reading = ok; reading.chatReading = true
        var chat = ok; chat.startedByChat = true
        for context in [off, quiet, voice, reading, chat] { XCTAssertFalse(DesktopEndNotice.speaks(notice, context: context)) }
        let silent = DesktopEndNotice.make(reason: .stopped(by: .esc), check: .notRun, summary: "")
        XCTAssertFalse(DesktopEndNotice.speaks(silent, context: ok), "a notice with no spoken line is never said")
    }

    // S84
    private func run(_ done: [String: Any]) async -> DesktopAgentResult {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([[DesktopToolCall(name: "done", args: done)]])
        agent.makeProvider = { provider }
        return await agent.run(transcript: "do the thing", timing: DesktopTiming())
    }

    func testDoneOutcomesGiveTheirKindFlagAndKeepTheSummary() async {
        let summary = "Opened YouTube in the default profile, not Work."
        let partial = await run(["summary": summary, "outcome": "partial"])
        XCTAssertEqual(partial.kind, .failed)
        XCTAssertEqual(partial.shortfall, .partial)
        XCTAssertTrue(partial.resumable)
        XCTAssertEqual(partial.summary, summary)
        let wrong = await run(["summary": summary, "outcome": "wrong_result"])
        XCTAssertEqual(wrong.kind, .failed)
        XCTAssertEqual(wrong.shortfall, .wrongResult)
        XCTAssertTrue(wrong.resumable)
        let missing = await run(["summary": summary, "outcome": "not_found"])
        XCTAssertEqual(missing.shortfall, .notFound)
        XCTAssertTrue(missing.resumable)
        let failed = await run(["summary": summary, "outcome": "failed"])
        XCTAssertEqual(failed.kind, .failed)
        XCTAssertNil(failed.shortfall)
        let plain = await run(["summary": summary, "outcome": "done"])
        XCTAssertEqual(plain.kind, .done)
        let none = await run(["summary": summary])
        XCTAssertEqual(none.kind, .done)
        XCTAssertNil(none.shortfall)
    }

    func testTheDoneToolOffersTheFiveOutcomes() async {
        let tool = DesktopAgentTools.all.first { $0.name == "done" }
        let outcome = tool?.properties["outcome"] as? [String: Any]
        XCTAssertEqual(outcome?["enum"] as? [String], ["done", "partial", "wrong_result", "not_found", "failed"])
        XCTAssertEqual(tool?.required, ["summary", "check"])
    }

    // S85
    func testTheLogsNameThePartialWrongAndNotFoundEndings() async {
        let activity = DesktopActivity()
        for (index, shortfall) in [DesktopAgentResult.Shortfall.partial, .wrongResult, .notFound].enumerated() {
            let at = start.addingTimeInterval(Double(index) * 60)
            activity.start(request: "request \(index)", source: .voice, at: at)
            activity.finish(kind: .failed, summary: "Text.", shortfall: shortfall, at: at)
        }
        activity.start(request: "plain", source: .voice, at: start.addingTimeInterval(200))
        activity.finish(kind: .failed, summary: "Text.", at: start.addingTimeInterval(200))
        let entries = activity.entries(at: start.addingTimeInterval(210))
        XCTAssertEqual(entries.map(\.endingWords), ["failed", "not found", "wrong result", "partly done"])
        let rows = DesktopHelperLog.rows(from: entries, now: start.addingTimeInterval(210), timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(rows.map(\.ending), ["Failed", "Not found", "Wrong result", "Partly done"])
    }

    // S86
    func testTheHelperDoesNotTakeItsOwnSpokenNoticeAsARequest() async {
        let agent = DesktopAgent(screen: FakeScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        final class Counting: VoiceGateClassifier, @unchecked Sendable {
            private(set) var calls = 0
            func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] { calls += 1; return [0.9, 0.05, 0.05] }
        }
        let classifier = Counting()
        agent.voiceGate = VoiceGate(classifier: classifier)
        let log = VoiceGateLog()
        agent.gateLog = log
        var bargeIns = 0
        agent.onBargeIn = { bargeIns += 1 }
        _ = agent.echo.began("Opened YouTube.")
        let heard = await agent.hearGated("opened youtube", heardAt: Date().addingTimeInterval(0.5))
        XCTAssertEqual(heard, .ignored)
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertTrue(log.entries(at: Date()).isEmpty)
        XCTAssertEqual(bargeIns, 0)
    }

    // S87
    func testHowLongACardHolds() async {
        XCTAssertEqual(DesktopEndNotice.holdSeconds(kind: .notice, text: "Opened Safari.", spokenSeconds: 1), 4)
        XCTAssertEqual(DesktopEndNotice.holdSeconds(kind: .failure, text: "Short.", spokenSeconds: 0), 6.35, accuracy: 0.001)
        let twenty = Array(repeating: "word", count: 20).joined(separator: " ")
        XCTAssertEqual(DesktopEndNotice.holdSeconds(kind: .failure, text: twenty, spokenSeconds: 0), 13, accuracy: 0.001)
        let huge = Array(repeating: "word", count: 200).joined(separator: " ")
        XCTAssertEqual(DesktopEndNotice.holdSeconds(kind: .question, text: huge, spokenSeconds: 0), 30)
        XCTAssertEqual(DesktopEndNotice.holdSeconds(kind: .failure, text: "Short.", spokenSeconds: 12), 14, "never less than the speech plus 2")
    }

    func testTheNoticeCardIsClosableAndHasNoButtons() async {
        let card = DesktopCard.notice("Stopped.")
        XCTAssertEqual(card.kind, .notice)
        XCTAssertTrue(card.buttons.isEmpty)
        XCTAssertEqual(card.lifetime, DesktopEndNotice.noticeSeconds)
    }
}
