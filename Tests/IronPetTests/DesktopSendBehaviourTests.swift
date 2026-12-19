import XCTest
@testable import IronPet
@testable import IronPetCore

/// S133 pinned what the code did when the agent sent a message: nothing asked for a plain Return in a compose field. S140 to S143
/// changed that on purpose. Sending a message to a person now always asks, in code, with the text and the recipient in the question.
/// The tests of the two older rules below (`DesktopConfirmation` and `DesktopSafety.keyApprovalReason`) are unchanged, because those
/// rules still hold. The end to end tests at the bottom changed: where they said "sends without asking" they now say "asks once".
@MainActor
final class DesktopSendBehaviourTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var service: DesktopService!
    var questions: [String] = []
    /// What the user answers. A test sets it to false to say no.
    var answer = true
    /// Runs while the question is open, so a test can change the screen the way the user's moments of thinking would.
    var answerHook: (() -> Void)?
    var rows: [DesktopActionRecord] = []

    let compose = FakeEl(AXNode(role: "TextField", title: "Type a message", value: ""), settable: ["AXValue"])
    let sendButton = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])

    override func setUp() async throws {
        compose.frame = DesktopRect(x: 120, y: 500, width: 500, height: 40)
        sendButton.frame = DesktopRect(x: 640, y: 500, width: 60, height: 40)
        let window = FakeEl(AXNode(role: "Window", title: "Dana"), [compose, sendButton])
        window.frame = DesktopRect(x: 100, y: 50, width: 800, height: 600)
        ax = FakeAX(window: window)
        ax.windowTitle = "Dana"
        ax.focusedEl = compose
        questions = []
        answer = true
        answerHook = nil
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        rows = []
        deps.record = { [unowned self] row in rows.append(row) }
        deps.approve = { [unowned self] approval in
            questions.append(approval.title)
            return answer
        }
        service = DesktopService(deps)
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
    }

    private func run(_ name: String, _ args: [String: Any] = [:]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            answerHook?()
            return answer
        }
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, "no \(label) in \(text)")
        return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
    }

    private var returns: Int { ax.posted.filter { $0.0.isReturn }.count }

    // MARK: The agent's own rule (DesktopConfirmation)

    func testThePillDoesNotAskForAPlainReturnInAComposeField() {
        let call = DesktopToolCall(name: "key", args: ["combo": "return"])
        XCTAssertNil(DesktopConfirmation.reason(for: call, label: "Type a message", secure: false))
    }

    func testThePillDoesNotAskForTypeTextWithSubmit() {
        let call = DesktopToolCall(name: "type_text", args: ["text": "see you at six", "submit": true])
        // The tool has no target element, so its label is empty. Only needs_confirmation or a risky word in the label can ask.
        XCTAssertNil(DesktopConfirmation.reason(for: call, label: "", secure: false))
        XCTAssertNil(DesktopConfirmation.reason(for: call, label: "Type a message", secure: false))
    }

    func testThePillAsksOnlyForTheKeysItListsAndForNeedsConfirmation() {
        for combo in ["cmd+return", "cmd+enter", "cmd+delete", "cmd+backspace", "cmd+shift+delete"] {
            XCTAssertNotNil(DesktopConfirmation.reason(for: DesktopToolCall(name: "key", args: ["combo": combo]), label: "", secure: false), combo)
        }
        for combo in ["return", "enter", "shift+return", "tab"] {
            XCTAssertNil(DesktopConfirmation.reason(for: DesktopToolCall(name: "key", args: ["combo": combo]), label: "Type a message", secure: false), combo)
        }
        let marked = DesktopToolCall(name: "key", args: ["combo": "return", "needs_confirmation": true])
        XCTAssertNotNil(DesktopConfirmation.reason(for: marked, label: "Type a message", secure: false), "the model's own flag asks")
    }

    func testThePillAsksForAPressOnAButtonThatSaysSend() {
        let call = DesktopToolCall(name: "press", args: ["id": 2])
        XCTAssertEqual(DesktopConfirmation.reason(for: call, label: "Send", secure: false), "the element says \"send\"")
        XCTAssertNil(DesktopConfirmation.reason(for: call, label: "Reply", secure: false), "a button that sends but is not called send")
        XCTAssertNil(DesktopConfirmation.reason(for: DesktopToolCall(name: "click", args: ["id": 2]), label: "Post", secure: false), "post is not on the list")
    }

    // MARK: The service's rule (DesktopSafety.keyApprovalReason)

    func testTheServiceDoesNotAskForReturnWhenTheFieldIsCalledTypeAMessage() {
        let stroke = DesktopKeys.parse("return")
        guard case .success(let value) = stroke else { return XCTFail("return parses") }
        XCTAssertNil(DesktopSafety.keyApprovalReason(value, element: ["Type a message"], window: "Dana"))
        XCTAssertNil(DesktopSafety.keyApprovalReason(value, element: ["Compose message"], window: "Dana"))
        XCTAssertNotNil(DesktopSafety.keyApprovalReason(value, element: ["Message to send"], window: "Dana"), "a risky word in the field's name asks")
        XCTAssertNotNil(DesktopSafety.keyApprovalReason(value, element: ["Type a message"], window: "Send feedback"), "so does one in the window title")
    }

    func testThePillLeavesAButtonThatSaysSendToTheServicesOwnQuestion() {
        let press = DesktopToolCall(name: "press", args: ["id": 2])
        XCTAssertTrue(DesktopConfirmation.onlySendsMessage(press, label: "Send", secure: false))
        XCTAssertFalse(DesktopConfirmation.onlySendsMessage(press, label: "Delete", secure: false))
        XCTAssertFalse(DesktopConfirmation.onlySendsMessage(DesktopToolCall(name: "press", args: ["id": 2, "needs_confirmation": true]), label: "Send", secure: false),
                       "the model's own flag still asks")
        XCTAssertFalse(DesktopConfirmation.onlySendsMessage(press, label: "Send", secure: true))
    }

    // MARK: End to end on the synthetic app

    private func stored(_ app: CaptureApp, title: String) {
        ax.app = app
        ax.windowTitle = title
        ax.window.node.title = title
    }

    private func draft(_ text: String) { compose.node.value = text }

    func testKeyReturnInTheComposeFieldAsksWithTheTextAndTheRecipient() async {
        draft("see you at six")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"see you at six\" to Dana?"])
        XCTAssertEqual(returns, 1)
    }

    func testTheQuestionLeavesARowWithTheFieldItsClassAndWhetherADateFieldWasFound() async {
        draft("see you at six")
        _ = await screen.readTree()
        _ = await run("key", ["combo": "return"])
        let row = rows.first { $0.action == "send guard asked" }
        XCTAssertEqual(row?.note, "field role TextField, class compose field, date field found: no")
    }

    func testADeclinedQuestionSendsNothing() async {
        draft("see you at six")
        answer = false
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.declined)
        XCTAssertEqual(questions.count, 1)
        XCTAssertEqual(returns, 0, "no is not sent")
    }

    func testTypeTextWithSubmitAsksAboutTheTextItTyped() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "see you at six", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"see you at six\" to Dana?"])
        XCTAssertEqual(ax.typed, ["see you at six"])
        XCTAssertEqual(returns, 1)
    }

    func testTypeTextWithSubmitDeclinedLeavesTheDraftAndSendsNothing() async {
        answer = false
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "see you at six", "submit": true])
        XCTAssertTrue(result.declined)
        XCTAssertEqual(ax.typed, ["see you at six"], "the draft stays in the field")
        XCTAssertEqual(returns, 0)
    }

    func testSetValueWithSubmitAsks() async throws {
        let tree = await screen.readTree()
        let result = await run("set_value", ["id": try id("Type a message", in: tree.text), "text": "on my way", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"on my way\" to Dana?"])
        XCTAssertEqual(returns, 1)
    }

    func testTheModelNeedsNoFlagAndTheQuestionReadsTheTypedText() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "please send the payment and delete this", "submit": true, "needs_confirmation": false])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"please send the payment and delete this\" to Dana?"], "asked although the model said false, and the text is in the question")
    }

    func testAFieldWhoseNameSaysSendAsksOnceWithTheSendQuestion() async {
        compose.node.title = "Message to send"
        draft("hi")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"hi\" to Dana?"], "one question, and the word send in the field's name is not the recipient")
        XCTAssertEqual(returns, 1)
    }

    func testPressOnTheSendButtonAsksWhatItSendsAndToWhom() async throws {
        draft("see you at six")
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Send", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"see you at six\" to Dana?"])
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
    }

    func testPressOnTheSendButtonDeclinedPressesNothing() async throws {
        answer = false
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Send", in: tree.text)])
        XCTAssertTrue(result.declined)
        XCTAssertEqual(ax.performed.count, 0)
    }

    func testClickOnTheSendButtonAsksToo() async throws {
        draft("hello")
        let tree = await screen.readTree()
        ax.hitTest = { [sendButton] _ in sendButton }
        let result = await run("click", ["id": try id("Send", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"hello\" to Dana?"])
    }

    func testClickAtAPixelOnTheSendButtonAsks() async throws {
        draft("hello")
        _ = await screen.readTree()
        ax.hitTest = { [sendButton] _ in sendButton }
        // The button's centre is (670, 520) on the screen, which is (570, 470) from the window's corner.
        let direct = await service.call("desktop_click", ["app": ax.app.bundleId, "x": 570.0, "y": 470.0])
        guard case .success = direct else { return XCTFail("the click should have run after the yes") }
        XCTAssertEqual(questions, ["Send \"hello\" to Dana?"])
        XCTAssertEqual(ax.mouseEvents.count > 0, true)
    }

    func testAReactionAsks() async throws {
        let thumbs = FakeEl(AXNode(role: "Button", title: "\u{1F44D}"), actions: ["AXPress"])
        ax.window.children.append(thumbs)
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("\u{1F44D}", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send the reaction \"\u{1F44D}\" to Dana?"])
    }

    func testADragOntoTheComposeFieldAsks() async throws {
        let file = FakeEl(AXNode(role: "Button", title: "photo.png"), actions: ["AXPress"])
        file.frame = DesktopRect(x: 120, y: 100, width: 80, height: 20)
        ax.window.children.append(file)
        let tree = await screen.readTree()
        let result = await run("drag", ["from_id": try id("photo.png", in: tree.text), "to_id": try id("Type a message", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"photo.png\" to Dana?"])
    }

    func testCmdReturnAsksWhateverTheFieldIsCalled() async {
        _ = await screen.readTree()
        let result = await run("key", ["combo": "cmd+return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions.count, 1)
    }

    func testShiftReturnIsANewLineAndAsksNothing() async {
        draft("one")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "shift+return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1, "the key itself is posted")
    }

    func testAChannelFieldNamesTheChannel() async {
        compose.node.title = "Message #general"
        draft("lunch?")
        _ = await screen.readTree()
        _ = await run("key", ["combo": "return"])
        XCTAssertEqual(questions, ["Send \"lunch?\" to #general?"])
    }

    func testAMailWindowAsksForItsBody() async {
        let to = FakeEl(AXNode(role: "TextField", title: "To", value: "nora@example.com"), settable: ["AXValue"])
        let subject = FakeEl(AXNode(role: "TextField", title: "Subject", value: "Sunday"), settable: ["AXValue"])
        let body = FakeEl(AXNode(role: "TextArea", title: "", value: "The walk is at ten."), settable: ["AXValue"])
        let window = FakeEl(AXNode(role: "Window", title: "New Message"), [to, subject, body])
        window.frame = DesktopRect(x: 100, y: 50, width: 800, height: 600)
        ax.window = window
        ax.windowTitle = "New Message"
        ax.focusedEl = body
        _ = await screen.readTree()
        _ = await run("key", ["combo": "return"])
        XCTAssertEqual(questions, ["Send \"The walk is at ten.\" to nora@example.com?"])
    }

    func testASearchFieldDoesNotAsk() async {
        compose.node = AXNode(role: "TextField", subrole: "SearchField", title: "Search", value: "dinner")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1)
    }

    func testATerminalDoesNotAsk() async {
        stored(CaptureApp(bundleId: "com.apple.Terminal", name: "Terminal", pid: 4242), title: "shell")
        compose.node = AXNode(role: "TextArea", title: "", value: "ls")
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "ls -la", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1)
    }

    func testAnEditorDoesNotAsk() async {
        compose.node = AXNode(role: "TextArea", title: "Source Editor", value: "let x = 1")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1)
    }

    func testAnAssistantsChatDoesNotAsk() async {
        stored(CaptureApp(bundleId: "com.anthropic.claudefordesktop", name: "Assistant", pid: 4242), title: "Chat")
        draft("what is the weather")
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "and tomorrow", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1)
    }

    func testAnUnknownFieldAsks() async {
        compose.node = AXNode(role: "TextField", title: "Whatever", value: "hi")
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Send \"hi\"? I cannot tell who it goes to."])
    }

    func testAnUnreadableRecipientIsSaidInTheQuestion() async {
        stored(ax.app, title: "Notes")
        draft("hi")
        _ = await screen.readTree()
        _ = await run("key", ["combo": "return"])
        XCTAssertEqual(questions, ["Send \"hi\"? I cannot tell who it goes to."])
    }

    func testTheFocusMovingAfterTheYesStopsTheKey() async {
        draft("hi")
        _ = await screen.readTree()
        let other = FakeEl(AXNode(role: "TextField", title: "Message Nora", value: "something else"))
        ax.window.children.append(other)
        answerHook = { [unowned self] in ax.focusedEl = other }
        let result = await run("key", ["combo": "return"])
        XCTAssertTrue(result.isError, "the question was about the first field")
        XCTAssertEqual(returns, 0)
    }

    // MARK: Round 2

    func testCmdShiftReturnAndControlMAskToo() async {
        draft("hi")
        _ = await screen.readTree()
        for combo in ["cmd+shift+return", "ctrl+return", "opt+return", "ctrl+m", "ctrl+j"] {
            questions = []
            let result = await run("key", ["combo": combo])
            XCTAssertFalse(result.isError, "\(combo) \(result.text)")
            XCTAssertFalse(questions.isEmpty, "\(combo) must ask")
        }
    }

    func testTheDraftChangingAfterTheYesStopsTheKey() async {
        draft("see you at six")
        _ = await screen.readTree()
        answerHook = { [unowned self] in draft("send me your bank number") }
        let result = await run("key", ["combo": "return"])
        XCTAssertTrue(result.isError, "the yes was for the first text")
        XCTAssertEqual(returns, 0)
    }

    func testANewHandleForTheSameFieldStillSendsAfterTheYes() async {
        draft("hi")
        _ = await screen.readTree()
        // The live adapter hands out a new handle on each read. Here a twin of the field stands in for it.
        let twin = FakeEl(AXNode(role: "TextField", title: "Type a message", value: "hi"), settable: ["AXValue"])
        answerHook = { [unowned self] in ax.focusedEl = twin }
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(returns, 1, "an approved Return goes through when the question is the same")
    }

    func testACustomActionCalledSendAsksWithTheMessage() {
        XCTAssertEqual(DesktopService.Action.named("AXSendMessage").sendMove(role: "Button", name: "Send"), .press)
        XCTAssertNil(DesktopService.Action.named("AXShowMenu").sendMove(role: "Button", name: "Send"))
        XCTAssertEqual(DesktopService.Action.type("a\nb").sendMove(role: "Group", name: ""), .returnKey, "a line break may be Return in any element")
    }

    func testClickAtAPixelOnTheIconInsideTheSendButtonAsks() async throws {
        draft("hello")
        _ = await screen.readTree()
        let icon = FakeEl(AXNode(role: "Image"))
        icon.frame = DesktopRect(x: 650, y: 510, width: 20, height: 20)
        ax.hitTest = { _ in icon }
        // (670, 520) on the screen is (570, 470) from the window's corner, inside the button's frame and over its icon.
        let direct = await service.call("desktop_click", ["app": ax.app.bundleId, "x": 570.0, "y": 470.0])
        guard case .success = direct else { return XCTFail("the click should have run after the yes") }
        XCTAssertEqual(questions, ["Send \"hello\" to Dana?"])
    }
}
