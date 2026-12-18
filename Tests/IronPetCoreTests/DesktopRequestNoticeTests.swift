import XCTest
@testable import IronPetCore

/// S81 to S87: the notice at every end of a request, the `done` outcome, and how the endings read in the logs.
@MainActor
final class DesktopRequestNoticeTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    // S81
    func testEveryOutcomeGivesTheCardAndTheSpokenLineOfTheTable() async {
        let done = DesktopRequestNotice.make(for: .success("Opened YouTube."))
        XCTAssertEqual(done, DesktopRequestNotice(text: "Opened YouTube.", spoken: "Opened YouTube.", kind: .notice, closable: true))
        let summary = "Opened YouTube in the default profile, not Work. The other profile is not signed in."
        for outcome in [DesktopRequestOutcome.partial(summary), .wrongResult(summary), .notFound(summary), .failed(summary), .gaveUp(summary)] {
            let notice = DesktopRequestNotice.make(for: outcome)
            XCTAssertEqual(notice, DesktopRequestNotice(text: summary, spoken: summary, kind: .failure, closable: true))
        }
        XCTAssertEqual(DesktopRequestNotice.make(for: .question("Which one?")),
                       DesktopRequestNotice(text: "Which one?", spoken: "Which one?", kind: .question, closable: true))
        XCTAssertEqual(DesktopRequestNotice.make(for: .stopped), DesktopRequestNotice(text: "Stopped.", spoken: nil, kind: .notice, closable: true))
        XCTAssertEqual(DesktopRequestNotice.make(for: .declined),
                       DesktopRequestNotice(text: "Cancelled: you said no.", spoken: nil, kind: .notice, closable: true))
        XCTAssertEqual(DesktopRequestNotice.make(for: .handedOver("Ghost")),
                       DesktopRequestNotice(text: "Passed to Ghost.", spoken: nil, kind: .notice, closable: true))
    }

    func testTheSpokenLineOfASuccessIsItsFirstSentenceOrDoneWhenLong() async {
        XCTAssertEqual(DesktopRequestNotice.spokenLine("Opened Safari. It is on the second display."), "Opened Safari.")
        XCTAssertEqual(DesktopRequestNotice.spokenLine("Opened version 1.2 of Safari"), "Opened version 1.2 of Safari")
        let long = (1...25).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertEqual(DesktopRequestNotice.spokenLine(long), "Done.")
        XCTAssertEqual(DesktopRequestNotice.spokenLine("  "), "Done.")
    }

    // S82
    func testEveryCaseIsListedAndMapsToANonEmptyNotice() async {
        // The exhaustive switch stops compiling when a case is added without an example.
        func covered(_ outcome: DesktopRequestOutcome) -> String {
            switch outcome {
            case .success: return "success"
            case .partial: return "partial"
            case .wrongResult: return "wrongResult"
            case .notFound: return "notFound"
            case .failed: return "failed"
            case .gaveUp: return "gaveUp"
            case .question: return "question"
            case .stopped: return "stopped"
            case .moneyLimit: return "moneyLimit"
            case .declined: return "declined"
            case .handedOver: return "handedOver"
            case .modeOff: return "modeOff"
            }
        }
        XCTAssertEqual(Set(DesktopRequestOutcome.examples.map(covered)).count, 12)
        for example in DesktopRequestOutcome.examples {
            let notice = DesktopRequestNotice.make(for: example)
            XCTAssertFalse(notice.text.isEmpty)
            XCTAssertTrue(notice.closable)
        }
    }

    func testOnlyIgnoredGivesNoOutcomeAndEachResultMapsToItsCase() async {
        func result(_ kind: DesktopAgentResult.Kind, summary: String = "Text.", headline: String? = nil, handedOver: Bool = false,
                    shortfall: DesktopAgentResult.Shortfall? = nil) -> DesktopAgentResult {
            DesktopAgentResult(kind: kind, path: "p", summary: summary, headline: headline, handedOver: handedOver, shortfall: shortfall)
        }
        func outcome(_ r: DesktopAgentResult) -> DesktopRequestOutcome? { DesktopRequestOutcome(result: r, targetName: "Ghost") }
        XCTAssertNil(outcome(result(.ignored)))
        XCTAssertEqual(outcome(result(.done)), .success("Text."))
        XCTAssertEqual(outcome(result(.done, handedOver: true)), .handedOver("Ghost"))
        XCTAssertEqual(outcome(result(.done, summary: "Which one?")), .question("Which one?"))
        XCTAssertEqual(outcome(result(.failed)), .failed("Text."))
        XCTAssertEqual(outcome(result(.failed, headline: "Stopped at 4 of 8")), .gaveUp("Text."))
        XCTAssertEqual(outcome(result(.stopped)), .stopped)
        XCTAssertEqual(outcome(result(.declined)), .declined)
        XCTAssertEqual(outcome(result(.failed, shortfall: .partial)), .partial("Text."))
        XCTAssertEqual(outcome(result(.failed, shortfall: .wrongResult)), .wrongResult("Text."))
        XCTAssertEqual(outcome(result(.failed, shortfall: .notFound)), .notFound("Text."))
    }

    // S83
    func testTheLineIsSpokenOnlyWhenAllFiveConditionsAllowIt() async {
        let notice = DesktopRequestNotice.make(for: .success("Opened Safari."))
        let ok = DesktopRequestNotice.SpeakContext(speechOn: true, quiet: false, voiceModeActive: false, chatReading: false, startedByChat: false)
        XCTAssertTrue(DesktopRequestNotice.speaks(notice, context: ok))
        var off = ok; off.speechOn = false
        var quiet = ok; quiet.quiet = true
        var voice = ok; voice.voiceModeActive = true
        var reading = ok; reading.chatReading = true
        var chat = ok; chat.startedByChat = true
        for context in [off, quiet, voice, reading, chat] { XCTAssertFalse(DesktopRequestNotice.speaks(notice, context: context)) }
        let silent = DesktopRequestNotice.make(for: .stopped)
        XCTAssertFalse(DesktopRequestNotice.speaks(silent, context: ok), "a notice with no spoken line is never said")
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
        XCTAssertEqual(tool?.required, ["summary"])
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
        XCTAssertEqual(DesktopRequestNotice.holdSeconds(kind: .notice, text: "Opened Safari.", spokenSeconds: 1), 4)
        XCTAssertEqual(DesktopRequestNotice.holdSeconds(kind: .failure, text: "Short.", spokenSeconds: 0), 6.35, accuracy: 0.001)
        let twenty = Array(repeating: "word", count: 20).joined(separator: " ")
        XCTAssertEqual(DesktopRequestNotice.holdSeconds(kind: .failure, text: twenty, spokenSeconds: 0), 13, accuracy: 0.001)
        let huge = Array(repeating: "word", count: 200).joined(separator: " ")
        XCTAssertEqual(DesktopRequestNotice.holdSeconds(kind: .question, text: huge, spokenSeconds: 0), 30)
        XCTAssertEqual(DesktopRequestNotice.holdSeconds(kind: .failure, text: "Short.", spokenSeconds: 12), 14, "never less than the speech plus 2")
    }

    func testTheNoticeCardIsClosableAndHasNoButtons() async {
        let card = DesktopCard.notice("Stopped.")
        XCTAssertEqual(card.kind, .notice)
        XCTAssertTrue(card.buttons.isEmpty)
        XCTAssertEqual(card.lifetime, DesktopRequestNotice.noticeSeconds)
    }
}
