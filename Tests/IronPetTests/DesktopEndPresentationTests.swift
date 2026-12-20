import XCTest
@testable import IronPet
@testable import IronPetCore

/// Part BB: an end shows a message only for an answer he asked for, his input or a failure. Every other end flies the flame home at
/// once and listens (S627, S630, S636).
@MainActor
final class DesktopEndPresentationTests: XCTestCase {
    private final class QuietScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }

    private func controller() -> DesktopAgentController {
        var config = Config()
        config.desktopControl.enabled = true
        let controller = DesktopAgentController(screen: QuietScreen(), keys: { BuiltinAgentKeys(store: UnsupportedSecretStore()) }, config: { config })
        controller.petFrame = { CGRect(x: 300, y: 300, width: 120, height: 120) }
        controller.avatar.show(near: controller.petFrame(), popped: false)
        // The flame animates while it shows; a controller left up burns CPU for every later test in the run.
        addTeardownBlock { @MainActor in controller.shutdown(); controller.avatar.close(); controller.marker.hide() }
        return controller
    }

    /// A `done` whose result the helper saw on screen: the check passed.
    private func success(_ summary: String, answer: String? = nil) -> DesktopAgentResult {
        var result = DesktopAgentResult(kind: .done, path: "model", summary: summary, actions: ["open_app"])
        result.check = .passed
        return result
    }

    private func awayFlame(_ controller: DesktopAgentController) {
        controller.agent.showMarker(DesktopPoint(x: 700, y: 500))
        XCTAssertTrue(controller.flame.isAway, "the flame is at the action")
    }

    /// The flame is flying home or already there, no card shows, and nothing waits on a bubble.
    private func assertHomeAndListening(_ controller: DesktopAgentController, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(controller.model.card, "\(message): no card", file: file, line: line)
        switch controller.flame.state {
        case .flying(_, let to): XCTAssertEqual(to, controller.flame.restPoint, "\(message): it flies to the rest spot", file: file, line: line)
        case .rest: break
        default: XCTFail("\(message): the flame is home or flying home, \(controller.flame.state)", file: file, line: line)
        }
    }

    // MARK: S627

    func testASuccessWithNoAnswerShowsNothingAndTheFlameFliesHomeAtOnce() {
        let controller = controller()
        awayFlame(controller)
        controller.finished(success("Opened Calendar."))
        assertHomeAndListening(controller, "done with no answer")
    }

    func testASuccessThatReadsLikeAReportStillShowsNothing() {
        let controller = controller()
        awayFlame(controller)
        controller.finished(success("I opened Calendar and clicked the Gym event, then checked it."))
        assertHomeAndListening(controller, "a report with no answer")
    }

    // MARK: S630

    func testEveryStopOfHisEndsWithNoCardAndTheFlameHome() {
        for stopper in [DesktopTask.Stopper.voice, .esc, .shortcut, .helperX, .taskX] {
            let controller = controller()
            awayFlame(controller)
            var result = DesktopAgentResult(kind: .stopped, path: "model", summary: "Stopped.")
            result.stopper = stopper
            controller.finished(result)
            assertHomeAndListening(controller, "stopped by \(stopper)")
        }
    }

    // MARK: S636

    func testAStopDuringAnApprovalClearsItAndSendsTheFlameHome() async {
        let controller = controller()
        awayFlame(controller)
        let answered = Task { @MainActor in await controller.agent.confirm("Send the message?") }
        for _ in 0..<20 where controller.model.card?.kind != .approval { await Task.yield() }
        XCTAssertEqual(controller.model.card?.kind, .approval, "the approval card waits")
        controller.stop("you said stop", by: .voice)
        let yes = await answered.value
        XCTAssertFalse(yes, "the approval is answered no")
        assertHomeAndListening(controller, "stop during an approval")
        var result = DesktopAgentResult(kind: .stopped, path: "model", summary: "Stopped.")
        result.stopper = .voice
        controller.finished(result)
        assertHomeAndListening(controller, "no stopped card follows the cleared approval")
    }

    // MARK: S628 to S635, S640, S641

    private func asked(_ answer: String) -> DesktopAgentResult {
        var result = success("Read the calendar.")
        result.answer = answer
        return result
    }

    func testAnAnswerShowsABubbleTheFlameWaitsAtAndThenFliesHome() {
        let controller = controller()
        awayFlame(controller)
        controller.finished(asked("Your next gym session is Tuesday at 18:00."))
        XCTAssertEqual(controller.model.card?.kind, .notice)
        XCTAssertEqual(controller.model.card?.text, "Your next gym session is Tuesday at 18:00.")
        XCTAssertTrue(controller.flame.isAway, "the flame stays while the bubble shows (AQ)")
        controller.cardClosed()
        XCTAssertTrue(controller.flame.returning, "closing the bubble flies the flame home")
        controller.finished(asked("Tuesday."))
        controller.clearCard(.timedOut)
        XCTAssertNil(controller.model.card)
    }

    func testAFailureShowsItsReasonAndTheFlameStaysOnlyWhileItShows() {
        let results: [DesktopAgentResult] = {
            var money = DesktopAgentResult(kind: .stopped, path: "model", summary: "")
            money.moneyLimit = 10
            var stuck = DesktopAgentResult(kind: .failed, path: "model", summary: "")
            stuck.early = .noProgress(why: "the same action ran three times")
            var broke = DesktopAgentResult(kind: .failed, path: "model", summary: "")
            broke.early = .error(message: "The key is missing.")
            var stalled = DesktopAgentResult(kind: .failed, path: "model", summary: "")
            stalled.early = .modelStalled
            var partial = DesktopAgentResult(kind: .failed, path: "model", summary: "Stopped at 2 of 5.", shortfall: .partial)
            partial.check = .passed
            var failed = DesktopAgentResult(kind: .failed, path: "model", summary: "The page did not load.")
            failed.check = .passed
            return [money, stuck, broke, stalled, partial, failed]
        }()
        for result in results {
            let controller = controller()
            awayFlame(controller)
            controller.finished(result)
            XCTAssertNotNil(controller.model.card, "a failure card shows: \(result.early as Any) \(result.shortfall as Any)")
            XCTAssertTrue(controller.flame.isAway, "the flame waits while the card shows")
            controller.clearCard(.timedOut)
            XCTAssertTrue(controller.flame.returning, "then it flies home")
        }
    }

    func testABlockerOnlyHeCanClearKeepsAnInputCardUntilHeAnswers() {
        let controller = controller()
        awayFlame(controller)
        var result = DesktopAgentResult(kind: .failed, path: "model", summary: "Partly done.", resumable: true, shortfall: .partial)
        result.check = .passed
        result.blocker = DesktopEndGuard.Blocker(kind: "needs_user", reason: "Type your password in Safari, then say go on.")
        controller.finished(result)
        XCTAssertEqual(controller.model.card?.kind, .question)
        XCTAssertEqual(controller.model.card?.text, "Type your password in Safari, then say go on.")
        XCTAssertTrue(controller.flame.isAway)
    }

    func testTheModelsQuestionAtTheEndShowsAQuestionCard() {
        let controller = controller()
        awayFlame(controller)
        controller.finished(success("Which profile should I use?"))
        XCTAssertEqual(controller.model.card?.kind, .question)
    }

    func testAHandoverShowsNoPassedToCardAndItsReplyIsAnAnswerBubble() {
        let controller = controller()
        awayFlame(controller)
        var result = DesktopAgentResult(kind: .done, path: "model", summary: "Passed to Ghost.", handedOver: true)
        result.check = .passed
        controller.finished(result)
        assertHomeAndListening(controller, "a hand-over")
        controller.showHandoverReply("Your gym is on Tuesday.")
        XCTAssertEqual(controller.model.card?.text, "Your gym is on Tuesday.")
    }

    func testAPassedFastCommandShowsNothingAndTheFlameGoesHome() {
        let controller = controller()
        awayFlame(controller)
        var result = DesktopAgentResult(kind: .done, path: "fast path, no model call", summary: "Scrolled down.")
        result.check = .passed
        controller.finished(result)
        assertHomeAndListening(controller, "a fast command")
    }

    func testADeclinedApprovalAndARedirectShowNothing() {
        let declined = controller()
        awayFlame(declined)
        declined.finished(DesktopAgentResult(kind: .declined, path: "model", summary: "Cancelled. You said no."))
        assertHomeAndListening(declined, "declined")
        let redirected = controller()
        awayFlame(redirected)
        var result = DesktopAgentResult(kind: .stopped, path: "replaced", summary: "Replaced by your new request: open Mail.")
        result.stopper = .replaced("open Mail")
        redirected.finished(result)
        assertHomeAndListening(redirected, "replaced")
    }

    // S631
    func testTheModeToggledOffAndOnLeavesNoCardFromTheEndedTask() {
        let controller = controller()
        awayFlame(controller)
        controller.finished(success("Opened Calendar."))
        controller.turnModeOff(.shortcut, alreadyOff: true)
        XCTAssertNil(controller.model.card)
        XCTAssertEqual(controller.flame.state, .hidden)
    }

    // S637, S638
    func testAStopWithNoApprovalWaitingEndsAtHomeWithNoCardEvenAfterARedirect() {
        let controller = controller()
        awayFlame(controller)
        controller.stop("redirected", by: .replaced("open Mail"))
        var result = DesktopAgentResult(kind: .stopped, path: "replaced", summary: "")
        result.stopper = .replaced("open Mail")
        controller.finished(result)
        assertHomeAndListening(controller, "stop after a redirect")
    }
}
