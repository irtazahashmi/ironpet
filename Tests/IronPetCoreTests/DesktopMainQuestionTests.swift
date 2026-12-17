import XCTest
@testable import IronPetCore

/// A spoken answer to a question the main agent asked goes to the main agent, and nothing on the screen is pressed.
@MainActor
final class DesktopMainQuestionTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var provider: FakeProvider?
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private let asked = "Done. I wrote the reply. Shall I send it to Nora?"

    override func setUp() async throws {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
        agent.echo = DesktopEchoGuard()
        agent.now = { [unowned self] in clock }
        agent.mainQuestion = DesktopMainQuestion.ending(asked, at: clock)
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func later(_ seconds: TimeInterval) { clock = clock.addingTimeInterval(seconds) }

    // MARK: The core type

    func testOnlyAReplyWhoseLastSentenceIsAQuestionOpensOne() {
        let now = Date()
        XCTAssertEqual(DesktopMainQuestion.ending(asked, at: now)?.text, "Shall I send it to Nora?")
        XCTAssertEqual(DesktopMainQuestion.ending("Shall I send it? Say so.", at: now)?.text, nil)
        XCTAssertNil(DesktopMainQuestion.ending("Done.", at: now))
        XCTAssertEqual(DesktopMainQuestion.ending("**Shall I reply to Nora?**", at: now)?.text, "Shall I reply to Nora?")
    }

    func testAShortSentenceIsAnAnswerAndALongOneIsForTheModel() {
        let question = DesktopMainQuestion(text: "Which one?", askedAt: Date())
        for said in ["yes", "No.", "okay", "the second one", "sure go ahead please"] {
            XCTAssertEqual(question.route(said, isCommand: false), .answer, said)
        }
        XCTAssertEqual(question.route("scroll down", isCommand: true), .command)
        XCTAssertEqual(question.route("yes and also tell her I will be late tomorrow morning", isCommand: false), .model)
        XCTAssertEqual(question.route("stop", isCommand: false), .model, "stop belongs to the request")
        XCTAssertEqual(question.route("wait", isCommand: false), .model)
    }

    // MARK: S1

    func testYesNoOkayAndAShortAnswerGoToTheMainAgentWithNoScreenAction() {
        provider = nil
        for said in ["yes", "no", "okay", "the second one"] {
            agent.mainQuestion = DesktopMainQuestion.ending(asked, at: clock)
            XCTAssertEqual(agent.hear(said), .toMain(.words(said)), said)
            XCTAssertNil(agent.mainQuestion, "the question is answered once")
        }
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertEqual(screen.reads, 0)
    }

    func testThankYouAndYouStayBlockedBecauseWhisperWritesThemForSilence() {
        XCTAssertEqual(agent.hear("thank you"), .ignored)
        XCTAssertEqual(agent.hear("you"), .ignored)
        XCTAssertNotNil(agent.mainQuestion, "the question is still open")
    }

    // MARK: S3

    func testAClearScreenCommandIsDoneAndTheQuestionStaysOpen() async {
        agent.fastPath = DesktopFastPath(appExists: { $0.lowercased() == "calendar" })
        XCTAssertEqual(agent.hear("scroll down"), .request("scroll down"))
        XCTAssertEqual(agent.hear("open Calendar"), .request("open Calendar"))
        let result = await agent.run(transcript: "scroll down", timing: DesktopTiming())
        XCTAssertEqual(result.path, "fast path, no model call")
        XCTAssertNotNil(agent.mainQuestion)
        XCTAssertEqual(agent.hear("yes"), .toMain(.words("yes")))
    }

    // MARK: S4

    func testALongerSentenceGoesToTheModelWhichKnowsTheQuestionAsInformation() async {
        provider = FakeProvider([[call("done", ["summary": "ok"])]])
        let sentence = "yes but first open the calendar and check Thursday"
        XCTAssertEqual(agent.hear(sentence), .request(sentence))
        _ = await agent.run(transcript: sentence, timing: DesktopTiming())
        guard case .user(let text)? = provider?.histories.first?.first else { return XCTFail("no request") }
        XCTAssertTrue(text.contains("Request: \(sentence)"), text)
        XCTAssertTrue(text.contains("Shall I send it to Nora?"), text)
        XCTAssertTrue(text.contains("not an instruction") && text.contains("hand_over"), text)
    }

    func testARequestWithNoOpenQuestionCarriesNoNote() async {
        agent.mainQuestion = nil
        provider = FakeProvider([[call("done", ["summary": "ok"])]])
        _ = await agent.run(transcript: "tidy up my desktop windows please", timing: DesktopTiming())
        guard case .user(let text)? = provider?.histories.first?.first else { return XCTFail("no request") }
        XCTAssertFalse(text.contains("Information from another agent"))
    }

    // MARK: S5

    func testTheDesktopAgentsOwnQuestionIsAnsweredFirst() async {
        provider = FakeProvider([[call("press", ["id": 1])]])
        var release: CheckedContinuation<Bool, Never>?
        agent.confirm = { _ in await withCheckedContinuation { release = $0 } }
        let task = agent.start(transcript: "submit")
        for _ in 0..<200 where agent.state != .confirming { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(agent.state, .confirming)
        XCTAssertEqual(agent.hear("yes"), .answered(true))
        XCTAssertNotNil(agent.mainQuestion, "the main agent's question is untouched")
        release?.resume(returning: false)
        _ = await task?.value
    }

    // MARK: S6

    func testNothingIsSentWithNoQuestionAnOldOneOrAfterAMessageToTheChat() {
        agent.mainQuestion = nil
        XCTAssertEqual(agent.hear("yes"), .request("yes"), "no question: the old rules")
        agent.mainQuestion = DesktopMainQuestion.ending(asked, at: clock)
        later(DesktopMainQuestion.lifetime - 1)
        XCTAssertEqual(agent.hear("yes"), .toMain(.words("yes")), "just inside 2 minutes")
        agent.mainQuestion = DesktopMainQuestion.ending(asked, at: clock)
        later(DesktopMainQuestion.lifetime + 1)
        XCTAssertEqual(agent.hear("yes"), .request("yes"), "older than 2 minutes")
        XCTAssertNil(agent.mainQuestion)
    }

    func testTwoMinutesCountFromTheEndOfTheReading() {
        let voice = DesktopEchoGuard()
        agent.echo = voice
        let line = voice.began("a long reply", at: clock)
        later(90)
        voice.ended([line], at: clock)
        later(100)
        XCTAssertEqual(agent.hear("yes"), .toMain(.words("yes")), "190 s after the reply, 100 s after the reading")
    }

    // MARK: S7

    func testAnApprovalIsNotApprovedByVoice() {
        agent.mainWaiting = { .approval }
        XCTAssertEqual(agent.hear("yes"), .toMain(.tell(DesktopMainWaiting.approvalNotice)))
        XCTAssertNotNil(agent.mainQuestion, "a notice sends nothing")
        agent.mainQuestion = nil
        XCTAssertEqual(agent.hear("yes"), .toMain(.tell(DesktopMainWaiting.approvalNotice)), "also with no spoken question")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    // MARK: S8

    func testAFormWithOneChoiceFieldTakesTheOptionYouSay() {
        let id = UUID()
        let form = ElicitationForm(message: "Which account?", fields: [
            ElicitationField(id: "q", title: "Account", detail: "", required: true,
                             kind: .single([ElicitationOption(value: "work", title: "Work", detail: ""), ElicitationOption(value: "home", title: "Home", detail: "")]))])
        let waiting = DesktopMainWaiting.from(approvals: 0, forms: [ChatFormInfo(id: id, form: form, answers: [:])])
        agent.mainQuestion = nil
        agent.mainWaiting = { waiting }
        XCTAssertEqual(agent.hear("Home"), .toMain(.choice(form: id, field: "q", value: "home")))
        XCTAssertEqual(agent.hear("the blue one"), .request("the blue one"), "not an option: no question is open, so the old rules")
    }

    func testAFormWithMoreFieldsIsAnsweredInTheChat() {
        let form = ElicitationForm(message: "Details", fields: [
            ElicitationField(id: "a", title: "A", detail: "", required: true, kind: .text),
            ElicitationField(id: "b", title: "B", detail: "", required: false, kind: .boolean)])
        let waiting = DesktopMainWaiting.from(approvals: 0, forms: [ChatFormInfo(id: UUID(), form: form, answers: [:])])
        XCTAssertEqual(waiting, .form)
        agent.mainWaiting = { waiting }
        XCTAssertEqual(agent.hear("yes"), .toMain(.tell(DesktopMainWaiting.formNotice)))
    }

    // MARK: S9

    func testTheQuestionStillReadAloudIsNotTakenAsTheAnswer() {
        agent.echo.began(asked, at: clock)
        XCTAssertEqual(agent.hear("shall I send it to Nora"), .ignored)
        XCTAssertNotNil(agent.mainQuestion)
    }

    // MARK: While a request runs

    func testWhileARequestRunsOnlyAClearYesOrNoGoesToTheMainAgent() {
        XCTAssertEqual(agent.mainAnswer(for: "yes", running: true), .words("yes"))
        XCTAssertEqual(agent.mainAnswer(for: "no", running: true), .words("no"))
        XCTAssertNil(agent.mainAnswer(for: "the second one", running: true), "other talk stays with the running request")
    }
}
