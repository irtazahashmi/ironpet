import XCTest
@testable import IronPetCore

@MainActor
final class DesktopHandoverTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var sent: [DesktopHandoverRequest] = []
    private var outcome: DesktopHandoverResult = .passed

    private func make(_ script: [[DesktopToolCall]]) -> FakeProvider {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.mainAgentName = { "Ghost" }
        agent.handOver = { [unowned self] request in sent.append(request); return outcome }
        return provider
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func run(_ text: String, gate: DesktopActionGate? = nil) async -> DesktopAgentResult {
        await agent.run(transcript: text, timing: DesktopTiming(), gate: gate)
    }

    // MARK: S1

    func testTheUsersWordsGoAsTheyWereSaidAndTheModelWritesNone() async {
        screen = nil
        _ = make([[call("hand_over", ["with": "window", "text": "the model's own words"])]])
        screen.handover = DesktopHandoverContext(app: "Safari", title: "Inbox")
        let result = await run("check my email")
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(result.summary, "Passed to Ghost")
        XCTAssertEqual(sent.map(\.words), ["check my email"])
        XCTAssertEqual(sent.first?.context?.app, "Safari")
        XCTAssertEqual(screen.handoverAsked, [.window])
    }

    func testTheAgentIsIdleAndFreeAsSoonAsTheChatTookTheMessage() async {
        _ = make([[call("hand_over")]])
        var stateWhenSent: DesktopAgent.State?
        agent.handOver = { [unowned self] request in
            sent.append(request)
            stateWhenSent = agent.state
            return .passed
        }
        let task = agent.start(transcript: "check my email")
        _ = await task?.value
        XCTAssertEqual(agent.state, .idle, "nothing waits for the answer")
        XCTAssertNotNil(stateWhenSent)
        XCTAssertEqual(sent.count, 1)
    }

    func testAHandedOverRequestWithOpenStepsEndsWithoutAReminderOrMissingParts() async {
        _ = make([[call("steps", ["items": ["buy butter", "buy milk", "buy eggs"]]), call("hand_over")]])
        let result = await run("buy butter, milk and eggs")
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(result.summary, "Passed to Ghost", "no \"not done\" text for the open steps")
        XCTAssertFalse(result.resumable)
        XCTAssertNil(result.headline)
        XCTAssertEqual(sent.count, 1)
    }

    func testContinueAfterAHandOverStartsNothingToResume() async {
        let provider = make([[call("hand_over")], [call("done", ["summary": "Nothing to continue."])]])
        _ = await run("check my email")
        _ = await run("continue")
        XCTAssertEqual(sent.map(\.words), ["check my email"], "continue does not send the first request again")
        XCTAssertEqual(provider.histories.count, 2)
    }

    func testTheEarlyActionsOfALiveRequestAreNotPartOfTheWords() async {
        _ = make([[call("hand_over")]])
        let text = "open the browser and check my email" + DesktopLiveSession.alreadyDoneMarker + "opened Safari)"
        _ = await run(text)
        XCTAssertEqual(sent.first?.words, "open the browser and check my email")
    }

    func testTheModelPicksWhatGoesAlong() async {
        _ = make([[call("hand_over", ["with": "picture"])]])
        _ = await run("what is this chart")
        XCTAssertEqual(screen.handoverAsked, [.picture])
        _ = make([[call("hand_over", ["with": "nonsense"])]])
        _ = await run("what is this chart")
        XCTAssertEqual(screen.handoverAsked, [.window], "an unknown value is the default")
    }

    func testAnActionThatRanBeforeIsNamedSoTheMainAgentDoesNotRepeatIt() async {
        _ = make([[call("open_app", ["name": "Safari"])], [call("hand_over")]])
        screen.apps = ["safari"]
        _ = await run("open the browser and check my email")
        XCTAssertNotNil(sent.first?.note)
        XCTAssertTrue(sent.first?.note?.contains("Safari") ?? false, sent.first?.note ?? "")
    }

    // MARK: S3

    func testAQueuedOrSteeredMessageStillCounts() async {
        XCTAssertEqual(DesktopHandoverResult(.sent, name: "Ghost"), .passed)
        XCTAssertEqual(DesktopHandoverResult(.queued, name: "Ghost"), .passed)
        XCTAssertEqual(DesktopHandoverResult(.toJob, name: "Ghost"), .passed)
        if case .failed(let reason) = DesktopHandoverResult(.needsFolder, name: "Ghost") { XCTAssertTrue(reason.contains("folder")) } else { XCTFail() }
        if case .failed = DesktopHandoverResult(.ignored, name: "Ghost") {} else { XCTFail() }
    }

    func testAFailedHandOverIsAToolErrorAndTheRequestGoesOn() async {
        outcome = .failed("no folder")
        let provider = make([[call("hand_over")], [call("done", ["summary": "I could not pass it on."])]])
        let result = await run("check my email")
        XCTAssertFalse(result.handedOver)
        XCTAssertEqual(result.summary, "I could not pass it on.")
        let seen = String(describing: provider.histories.last ?? [])
        XCTAssertTrue(seen.contains("did not reach Ghost"), seen)
    }

    func testWithNoMainAgentTheToolSaysSo() async {
        let provider = make([[call("hand_over")], [call("done", ["summary": "ok"])]])
        agent.handOver = nil
        let result = await run("check my email")
        XCTAssertFalse(result.handedOver)
        XCTAssertTrue(String(describing: provider.histories.last ?? []).contains("not available"))
    }

    // MARK: S11

    func testARequestTheChatStartedCannotHandOverAndNothingIsSent() async {
        _ = make([[call("hand_over")], [call("done", ["summary": "ok"])]])
        agent.startedByChat = true
        let result = await run("check my email")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(result.handedOver)
        XCTAssertTrue(screen.handoverAsked.isEmpty, "not even the window is read")
    }

    // MARK: S12

    func testNoActionRunsAfterTheHandOver() async {
        _ = make([[call("hand_over"), call("press", ["id": 1])]])
        let result = await run("check my email")
        XCTAssertTrue(result.handedOver)
        XCTAssertTrue(screen.performed.isEmpty, "the press after the hand over was skipped: \(screen.performed.map(\.name))")
    }

    func testAPressBeforeTheHandOverRanAndNothingRunsAfterIt() async {
        _ = make([[call("press", ["id": 2]), call("hand_over"), call("key", ["combo": "cmd+t"])]])
        screen.labels = [2: "Cancel"]
        let result = await run("check my email")
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(screen.performed.map(\.name), ["press"], "only the call that came before the hand over ran")
    }

    func testHandingOverTwiceInOneTurnSendsOnce() async {
        _ = make([[call("hand_over"), call("hand_over")]])
        _ = await run("check my email")
        XCTAssertEqual(sent.count, 1)
    }

    // MARK: S13

    func testNothingIsSentWhileTheUserMayStillTalkOn() async {
        _ = make([[call("hand_over")]])
        let gate = DesktopActionGate()
        gate.drop()
        let result = await run("check my", gate: gate)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(result.kind, .ignored)
        XCTAssertFalse(result.handedOver)
    }

    func testAReleasedGateLetsTheHandOverThrough() async {
        _ = make([[call("hand_over")]])
        let gate = DesktopActionGate()
        gate.release()
        let result = await run("check my email", gate: gate)
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(result.handedOver)
    }

    // MARK: Sentences said on the way

    func testASentenceSaidWhileTheHandOverRanEndsItAndASecondOneCarriesOnlyTheNewWords() async {
        let provider = make([[call("hand_over")], [call("hand_over")]])
        var count = 0
        agent.handOver = { [unowned self] request in
            sent.append(request)
            count += 1
            if count == 1 { _ = agent.hear("and tell Nora I am late") }
            return .passed
        }
        let result = await run("check my email")
        XCTAssertEqual(sent.map(\.words), ["check my email", "and tell Nora I am late"])
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(provider.histories.count, 2, "the model read the new sentence before it handed over again")
    }

    func testASentenceSaidBeforeTheCallGoesInWithTheWordsOnItsOwnLine() async {
        _ = make([[call("wait", ["seconds": 0.01])], [call("hand_over")]])
        var heard = false
        screen.result = { [unowned self] _ in
            if !heard { heard = true; _ = agent.hear("and also the calendar") }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        _ = await run("check my email")
        XCTAssertEqual(sent.first?.words, "check my email\nand also the calendar")
    }

    // MARK: Reason and prompt

    func testTheHandOverReasonGoesIntoTheActivityLine() async {
        _ = make([[call("hand_over", ["reason": "needs a fact from memory"])]])
        _ = await run("what did I decide about the launch")
        let actions = agent.activity.entries(at: Date()).first?.actions ?? []
        XCTAssertEqual(actions.filter { $0.contains("passed the request to") }, ["passed the request to Ghost: needs a fact from memory"], "\(actions)")
    }

    func testTheRequestCarriesTheReasonAndNilWhenThereIsNone() async {
        _ = make([[call("hand_over", ["reason": "needs an answer"])]])
        _ = await run("check my email")
        XCTAssertEqual(sent.first?.reason, "needs an answer")
        sent = []
        _ = make([[call("hand_over")]])
        _ = await run("check my email")
        XCTAssertNil(sent.first?.reason)
    }

    func testAHandOverWithoutAReasonStillPassesAndSaysSo() async {
        _ = make([[call("hand_over")]])
        let result = await run("check my email")
        XCTAssertEqual(result.summary, "Passed to Ghost")
        let actions = agent.activity.entries(at: Date()).first?.actions ?? []
        XCTAssertTrue(actions.contains("passed the request to Ghost: no reason given"), "\(actions)")
    }

    func testALongReasonIsFlattenedAndClipped() async {
        let reason = DesktopAgent.handOverReason("line one\nline two " + String(repeating: "x", count: 200))
        XCTAssertFalse(reason.contains("\n"))
        XCTAssertEqual(reason.count, 120)
    }

    func testThePromptLetsTheAgentDoOnScreenWorkItself() async {
        let prompt = DesktopAgentPrompt.system
        for text in ["an explanation or an answer", "a tool or access you lack", "you do not know how"] {
            XCTAssertTrue(prompt.contains(text), text)
        }
        let handOverText = DesktopAgentTools.all.first { $0.name == "hand_over" }?.description ?? ""
        for text in [prompt, handOverText] {
            XCTAssertFalse(text.contains("mail, calendar"))
            XCTAssertFalse(text.contains("lunchtime"))
            // The standing-task paragraph gives one example time ("until 17:15"), so only the hand_over text must have none.
            if text == handOverText { XCTAssertNil(text.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), "no clock times") }
        }
    }

    // MARK: S7

    func testARefusedWindowStillLetsTheRequestReachTheModel() async {
        let provider = make([[call("hand_over")]])
        let text = ServiceDesktopScreen.privateWindowText
        screen.treeOverride = DesktopTree(text: text, failure: text, noApp: true)
        let result = await run("check my email")
        XCTAssertTrue(result.handedOver, "the request went on although the window cannot be read")
        XCTAssertEqual(sent.map(\.words), ["check my email"])
        let first = String(describing: provider.histories.first ?? []) + (provider.screens.first?.text ?? "")
        XCTAssertTrue(first.contains(text), first)
    }
}

final class FrontSelectionHandoverTests: XCTestCase {
    func testAnEmptySelectionStillMakesNothing() async {
        XCTAssertNil(FrontSelection.make(text: "  ", appName: "Notes", windowTitle: "x"))
    }

    func testAHandoverWithoutTextNamesTheWindowInThePrompt() async throws {
        let selection = try XCTUnwrap(FrontSelection.handover(text: nil, appName: "Mail", windowTitle: "Inbox", note: nil))
        XCTAssertFalse(selection.hasText)
        XCTAssertEqual(FrontSelection.prompt(selection, text: "check my email"), "The user was looking at Mail \u{2014} Inbox.\n\ncheck my email")
    }

    func testTheNoteListsWhatAlreadyRan() async throws {
        let selection = try XCTUnwrap(FrontSelection.handover(text: "", appName: "Safari", windowTitle: nil, note: "opened Safari"))
        let prompt = FrontSelection.prompt(selection, text: "check my email")
        XCTAssertTrue(prompt.contains("opened Safari"), prompt)
        XCTAssertTrue(prompt.hasSuffix("check my email"))
    }

    func testSelectedTextIsQuotedAndCutLikeAnySelection() async throws {
        let long = String(repeating: "a", count: FrontSelection.limit + 5)
        let selection = try XCTUnwrap(FrontSelection.handover(text: long, appName: "Notes", windowTitle: "Shopping", note: "x"))
        XCTAssertTrue(selection.trimmed)
        XCTAssertEqual(selection.text.count, FrontSelection.limit)
        XCTAssertTrue(FrontSelection.prompt(selection, text: "what is this").hasPrefix("> From Notes \u{2014} Shopping:"))
    }

    func testMessagesSavedBeforeTheNoteExistedStillDecode() async throws {
        let old = #"{"text":"hi","appName":"Notes","windowTitle":"A","trimmed":false}"#
        let selection = try JSONDecoder().decode(FrontSelection.self, from: Data(old.utf8))
        XCTAssertNil(selection.note)
        XCTAssertEqual(selection.text, "hi")
        let empty = FrontSelection(text: "", appName: "Mail", note: "n")
        XCTAssertEqual(try JSONDecoder().decode(FrontSelection.self, from: JSONEncoder().encode(empty)), empty)
    }

    func testAHandoverWithNoAppNameMakesNothing() async {
        XCTAssertNil(FrontSelection.handover(text: "x", appName: " ", windowTitle: nil, note: nil))
    }
}
