import XCTest
@testable import IronPetCore

final class DesktopConversationTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 10_000)

    func testEarlierListsWordsActionsAndAnswerOldestFirst() throws {
        var conversation = DesktopConversation()
        conversation.add(request: "open the second tab", actions: ["key \"cmd+2\""], answer: "Opened it.", at: start)
        conversation.add(request: "no, the other one", actions: [], answer: "Done.", at: start.addingTimeInterval(60))
        let text = try XCTUnwrap(conversation.earlier(at: start.addingTimeInterval(120)))
        XCTAssertTrue(text.contains("2 min ago, user: \"open the second tab\"\n  you did: key \"cmd+2\"\n  you answered: Opened it."), text)
        XCTAssertTrue(text.contains("1 min ago, user: \"no, the other one\"\n  you answered: Done."), text)
        XCTAssertLessThan(try XCTUnwrap(text.range(of: "second tab")).lowerBound, try XCTUnwrap(text.range(of: "the other one")).lowerBound)
    }

    func testOnlyTheLastFiveRequestsAreKept() {
        var conversation = DesktopConversation()
        for number in 1...6 { conversation.add(request: "request \(number)", actions: [], answer: "a", at: start.addingTimeInterval(Double(number))) }
        XCTAssertEqual(conversation.count(at: start.addingTimeInterval(10)), 5)
        let text = conversation.earlier(at: start.addingTimeInterval(10)) ?? ""
        XCTAssertFalse(text.contains("request 1"))
        XCTAssertTrue(text.contains("request 2") && text.contains("request 6"))
    }

    func testTenQuietMinutesEndTheConversation() {
        var conversation = DesktopConversation()
        conversation.add(request: "hello", actions: [], answer: "a", at: start)
        XCTAssertEqual(conversation.count(at: start.addingTimeInterval(599)), 1)
        XCTAssertEqual(conversation.count(at: start.addingTimeInterval(600)), 0)
        XCTAssertNil(conversation.earlier(at: start.addingTimeInterval(600)))
        // The next request starts a new conversation, so the old one does not come back.
        conversation.add(request: "again", actions: [], answer: "b", at: start.addingTimeInterval(700))
        XCTAssertEqual(conversation.count(at: start.addingTimeInterval(710)), 1)
    }

    func testClearForgetsEverything() {
        var conversation = DesktopConversation()
        conversation.add(request: "hello", actions: [], answer: "a", at: start)
        conversation.clear()
        XCTAssertNil(conversation.earlier(at: start))
    }

    func testALongRunOfActionsKeepsTheFirstThreeAndLastSix() {
        var conversation = DesktopConversation()
        conversation.add(request: "x", actions: (1...12).map { "step\($0)" }, answer: "a", at: start)
        let text = conversation.earlier(at: start) ?? ""
        XCTAssertTrue(text.contains("step1; step2; step3; … 3 more …; step7; step8; step9; step10; step11; step12"), text)
    }

    func testDescriptionsNameTargetsAndNeverTypedTextOrPasswordFields() {
        func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
        XCTAssertEqual(DesktopConversation.describe(call("press", ["id": 2]), label: "Cancel"), "press \"Cancel\"")
        XCTAssertEqual(DesktopConversation.describe(call("set_value", ["id": 3, "text": "hunter2"]), label: "Password", secure: true), "set_value")
        XCTAssertFalse(DesktopConversation.describe(call("set_value", ["id": 4, "text": "hunter2"]), label: "Search").contains("hunter2"))
        XCTAssertEqual(DesktopConversation.describe(call("open_url", ["url": "https://example.com/a?token=abc#x"])), "open_url \"https://example.com/a\"")
        XCTAssertEqual(DesktopConversation.describe(call("key", ["combo": "cmd+t"])), "key \"cmd+t\"")
        XCTAssertEqual(DesktopConversation.describe(call("scroll", ["direction": "down"])), "scroll \"down\"")
    }
}

/// A clock a test sets, so ten minutes pass at once.
private final class Clock { var time = Date(timeIntervalSince1970: 50_000) }

@MainActor
final class DesktopConversationAgentTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var provider: FakeProvider!
    private let clock = Clock()
    private var logged: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        agent.writeLog = { [unowned self] in if !$0.hasPrefix("Step ") { logged.append($0) } }
        agent.now = { [unowned self] in clock.time }
        agent.sleeper = { _ in }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done(_ summary: String) -> DesktopToolCall { call("done", ["summary": summary]) }

    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    /// The first message of the last model request: the request, the earlier ones and the screen.
    private func lastRequestText() -> String {
        guard case .user(let text)? = provider.histories.last?.first else { return "" }
        return text + "\n" + (provider.screens.last?.text ?? "")
    }

    func testTheSecondRequestCarriesTheFirstOnesWordsActionsAndAnswerButNoScreen() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done("Closed the dialog.")], [done("Pressed the other one.")]])
        screen.tree = "Frontmost app: Chrome\n[2] button \"Cancel\"\nOLD-SCREEN-TEXT"
        _ = await run("close the dialog")
        clock.time.addTimeInterval(60)
        screen.tree = "Frontmost app: Mail\n[1] button \"Compose\""
        _ = await run("no, the other one")
        let text = lastRequestText()
        XCTAssertTrue(text.contains("Request: no, the other one"), text)
        XCTAssertTrue(text.contains("1 min ago, user: \"close the dialog\""), text)
        XCTAssertTrue(text.contains("you did: press \"Cancel\""), text)
        XCTAssertTrue(text.contains("you answered: Closed the dialog."), text)
        XCTAssertFalse(text.contains("OLD-SCREEN-TEXT"), "no old screen text")
        XCTAssertTrue(text.contains("Compose"), "the current screen")
        XCTAssertTrue(logged.last?.contains("conversation") == true && logged.last?.contains("1 earlier request(s) sent along") == true, logged.last ?? "")
        XCTAssertFalse(logged.first?.contains("conversation") == true, "the first request has nothing to send along")
    }

    func testSixEarlierRequestsSendFiveAndTenQuietMinutesSendNone() async {
        provider = FakeProvider((1...9).map { [done("answer\($0)")] })
        for number in 1...7 {
            _ = await run("alpha\(number)")
            clock.time.addTimeInterval(30)
        }
        let seventh = lastRequestText()
        XCTAssertFalse(seventh.contains("alpha1"), seventh)
        XCTAssertTrue(seventh.contains("alpha2") && seventh.contains("alpha6"), seventh)
        XCTAssertTrue(logged.last?.contains("5 earlier request(s)") == true, logged.last ?? "")
        // Request 7 ended 30 s ago. Nine and a half more quiet minutes keep it, ten end the conversation.
        clock.time.addTimeInterval(569)
        XCTAssertEqual(agent.earlierRequests, 5)
        clock.time.addTimeInterval(1)
        XCTAssertEqual(agent.earlierRequests, 0)
        _ = await run("alpha8")
        XCTAssertFalse(lastRequestText().contains("Earlier in this conversation"))
        XCTAssertFalse(logged.last?.contains("conversation") == true)
    }

    func testANewConversationSendsNoHistory() async {
        provider = FakeProvider([[done("one")], [done("two")]])
        _ = await run("first")
        XCTAssertEqual(agent.earlierRequests, 1)
        agent.newConversation()
        XCTAssertEqual(agent.earlierRequests, 0)
        _ = await run("second")
        XCTAssertFalse(lastRequestText().contains("Earlier in this conversation"))
    }

    func testNoiseIsNotRemembered() async {
        provider = FakeProvider([[done("one")]])
        _ = await run("thank you")
        XCTAssertEqual(agent.earlierRequests, 0)
    }

    func testAMissingKeyIsNotRemembered() async {
        agent.makeProvider = { nil }
        let result = await run("close the dialog")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(agent.earlierRequests, 0)
    }

    func testAFastPathRequestIsRemembered() async {
        provider = FakeProvider([[done("ok")]])
        _ = await run("scroll down")
        _ = await run("what did I ask")
        XCTAssertTrue(lastRequestText().contains("user: \"scroll down\"") && lastRequestText().contains("you did: scroll"), lastRequestText())
    }

    func testARequestThatWaitedForAReplyIsRememberedWithTheAnswer() async {
        provider = FakeProvider([[call("wait_for_reply")], [done("The build is green, 412 tests passed.")], [done("ok")]])
        _ = await run("ask the agent for the status")
        _ = await run("and the one before")
        let text = lastRequestText()
        XCTAssertTrue(text.contains("you did: waited for the reply"), text)
        XCTAssertTrue(text.contains("you answered: The build is green, 412 tests passed."), text)
    }

    func testALiveRequestKeepsItsEarlyActionsAndNotTheNoteAboutThem() async {
        provider = FakeProvider([[done("Opened it.")], [done("ok")]])
        agent.beginLive(timing: DesktopTiming())
        let early = await agent.runEarly([call("open_app", ["name": "Safari"])])
        XCTAssertNil(early)
        let words = "open Safari and tell me the time"
        _ = await run(words + DesktopLiveSession.alreadyDoneMarker + "open_app Safari)")
        _ = await run("what did you do")
        let text = lastRequestText()
        XCTAssertTrue(text.contains("user: \"\(words)\""), text)
        XCTAssertFalse(text.contains("do not repeat it"), "the note belongs to the request it was written for")
        XCTAssertTrue(text.contains("you did: open_app \"Safari\""), text)
    }

    func testALiveRequestWithNoModelCallIsRemembered() async {
        provider = FakeProvider([[done("ok")]])
        let timing = DesktopTiming()
        agent.beginLive(timing: timing)
        let early = await agent.runEarly([call("open_app", ["name": "Safari"])])
        XCTAssertNil(early)
        agent.logLive(timing, request: "open Safari", result: DesktopAgentResult(kind: .done, path: "live, no model call", summary: "Done."))
        _ = await run("close it")
        XCTAssertTrue(lastRequestText().contains("user: \"open Safari\"\n  you did: open_app \"Safari\"\n  you answered: Done."), lastRequestText())
    }

    func testAnIgnoredLiveRequestIsNotRemembered() async {
        let timing = DesktopTiming()
        agent.beginLive(timing: timing)
        agent.logLive(timing, request: "", result: DesktopAgentResult(kind: .ignored, path: "ignored", summary: "Heard no request."))
        XCTAssertEqual(agent.earlierRequests, 0)
    }
}
