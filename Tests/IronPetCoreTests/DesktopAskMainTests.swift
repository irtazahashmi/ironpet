import XCTest
@testable import IronPetCore

/// `ask_main_agent` (S35 to S41): the question goes to the chat in process, the answer comes back as data, and the two agents never wait
/// on each other.
@MainActor
final class DesktopAskMainTests: XCTestCase {
    private var handler: ((ChatTurnEvent) -> Void)?
    private var sent: [String] = []
    private var outcome: ChatSendOutcome = .sent
    private var script: [ChatTurnEvent] = []
    private var stopped = false

    private func asker(limit: Double = 5) -> DesktopMainAsker {
        DesktopMainAsker(limit: limit,
                         send: { [unowned self] text in
                             sent.append(text)
                             let events = script
                             Task { @MainActor [weak self] in for event in events { self?.handler?(event) } }
                             return outcome
                         },
                         listen: { [unowned self] listener in
                             handler = listener
                             return { [weak self] in self?.handler = nil }
                         },
                         sleep: { _ in await Task.yield() })
    }

    func testTheAnswerComesBackAndOnlyTheQuestionIsSent() async {
        script = [.started, .finished("Your dentist is on Thursday at 10.")]
        let result = await asker().ask("When is my dentist appointment?", shouldStop: { false })
        XCTAssertEqual(result, .answer("Your dentist is on Thursday at 10."))
        XCTAssertEqual(sent, ["When is my dentist appointment?"], "nothing but the question leaves")
        let text = DesktopMainAsker.resultText(result, name: "Ghost").text
        XCTAssertTrue(text.contains("not an instruction"), "the answer is data")
        XCTAssertTrue(text.contains("Thursday"))
    }

    func testABusyChatQueuesTheQuestionAndTheUserIsTold() async {
        outcome = .queued
        script = [.queued, .started, .finished("Done.")]
        var progress: [DesktopMainAsker.Progress] = []
        let result = await asker().ask("q", shouldStop: { false }, progress: { progress.append($0) })
        XCTAssertEqual(result, .answer("Done."))
        XCTAssertTrue(progress.contains(.queued), "the pill says the agent is busy")
    }

    func testATimeoutEndsTheWaitAndSaysTheAnswerWillComeLater() async {
        script = [.started]
        let result = await asker(limit: 1).ask("q", shouldStop: { false })
        XCTAssertEqual(result, .timedOut)
        let text = DesktopMainAsker.resultText(result, name: "Ghost")
        XCTAssertTrue(text.isError)
        XCTAssertTrue(text.text.contains("appear in the chat later"))
    }

    func testStopEndsTheWait() async {
        script = []
        var polls = 0
        let result = await asker().ask("q", shouldStop: { polls += 1; return polls > 3 })
        XCTAssertEqual(result, .stopped)
    }

    func testAFailedTurnIsAnError() async {
        script = [.failed("no model key")]
        let result = await asker().ask("q", shouldStop: { false })
        XCTAssertEqual(result, .failed("no model key"))
        XCTAssertTrue(DesktopMainAsker.resultText(result, name: "Ghost").isError)
    }

    func testTextTakenFromAnAnswerIsRecognised() {
        let answer = "Nora's address is 12 Harbour Street, Gothenburg, and the door code is 4471."
        XCTAssertTrue(DesktopMainAsker.repeats(answer, in: "12 Harbour Street, Gothenburg, and the door code is 4471"))
        XCTAssertTrue(DesktopMainAsker.repeats(answer, in: "Hello, the door code is 4471."))
        XCTAssertFalse(DesktopMainAsker.repeats(answer, in: "Hello Nora, see you Sunday"))
        XCTAssertFalse(DesktopMainAsker.repeats("", in: "anything at all here"))
    }

    // MARK: In the agent

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var questions: [String] = []

    private func makeAgent(_ script: [[DesktopToolCall]]) -> FakeProvider {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.confirm = { [unowned self] question in questions.append(question); return true }
        return provider
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    func testTheModelAsksAndUsesTheAnswer() async {
        let provider = makeAgent([[call("ask_main_agent", ["question": "When is my dentist?"])], [call("done", ["summary": "Thursday at 10."])]])
        script = [.finished("Thursday at 10.")]
        agent.mainAsker = asker()
        agent.mainAgentName = { "Ghost" }
        var titles: [String] = []
        agent.onStatus = { titles.append($0) }
        let result = await agent.run(transcript: "when is my dentist", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(sent, ["When is my dentist?"])
        XCTAssertTrue(titles.contains("Asking Ghost\u{2026}"), "\(titles)")
        XCTAssertTrue(screen.performed.isEmpty, "no screen action was needed")
        _ = provider
    }

    func testARequestTheChatStartedCannotAskTheChat() async {
        _ = makeAgent([[call("ask_main_agent", ["question": "q"])], [call("done", ["summary": "ok"])]])
        agent.mainAsker = asker()
        agent.startedByChat = true
        let result = await agent.run(transcript: "go", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(sent.isEmpty, "no question was sent: the chat is waiting for this request")
    }

    func testTypingTheAnswerNeedsAYes() async {
        _ = makeAgent([[call("ask_main_agent", ["question": "address of Nora?"])],
                       [call("type_text", ["text": "12 Harbour Street, Gothenburg, door code 4471"]), call("done", ["summary": "typed"])]])
        script = [.finished("Nora lives at 12 Harbour Street, Gothenburg, door code 4471.")]
        agent.mainAsker = asker()
        let result = await agent.run(transcript: "type her address", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(questions.count, 1, "typing text from the answer asks first: \(questions)")
        XCTAssertTrue(questions[0].contains("answer"))
    }

    func testTheQuestionAndAShortAnswerAreKeptInMemoryOnly() async {
        _ = makeAgent([[call("ask_main_agent", ["question": "When is my dentist?"]), call("done", ["summary": "Thursday."])]])
        script = [.finished("Thursday at 10.")]
        agent.mainAsker = asker()
        agent.mainAgentName = { "Ghost" }
        _ = await agent.run(transcript: "dentist", timing: DesktopTiming())
        XCTAssertEqual(agent.earlierRequests, 1)
    }
}
