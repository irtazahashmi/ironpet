import XCTest
@testable import IronPet
@testable import IronPetCore

/// S133: pins what the code does today when the agent sends a message, so a later change to the rule shows up as a failing test.
/// These tests describe the behaviour of the code at the time of writing. They are not a statement that it is right.
@MainActor
final class DesktopSendBehaviourTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var questions: [String] = []

    let compose = FakeEl(AXNode(role: "TextField", title: "Type a message", value: ""), settable: ["AXValue"])
    let sendButton = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])

    override func setUp() async throws {
        compose.frame = DesktopRect(x: 120, y: 500, width: 500, height: 40)
        sendButton.frame = DesktopRect(x: 640, y: 500, width: 60, height: 40)
        let window = FakeEl(AXNode(role: "Window", title: "Dana"), [compose, sendButton])
        window.frame = DesktopRect(x: 100, y: 50, width: 800, height: 600)
        ax = FakeAX(window: window)
        ax.focusedEl = compose
        questions = []
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: FakeLauncher())
    }

    private func run(_ name: String, _ args: [String: Any] = [:]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            return true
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

    // MARK: End to end on the synthetic app

    func testKeyReturnInTheComposeFieldSendsWithoutAsking() async {
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty, "today a plain Return in a field called Type a message sends with no question")
        XCTAssertEqual(returns, 1)
    }

    func testTypeTextWithSubmitSendsWithoutAsking() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "see you at six", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(ax.typed, ["see you at six"])
        XCTAssertEqual(returns, 1)
    }

    func testSetValueWithSubmitSendsWithoutAsking() async throws {
        let tree = await screen.readTree()
        let result = await run("set_value", ["id": try id("Type a message", in: tree.text), "text": "on my way", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(returns, 1)
    }

    func testTheTextTheUserSendsIsNotLookedAt() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "please send the payment and delete this", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty, "only the field and window names count, never the typed text")
    }

    func testAFieldWhoseNameSaysSendAsksBeforeReturn() async {
        compose.node.title = "Message to send"
        _ = await screen.readTree()
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions.count, 1)
        XCTAssertEqual(returns, 1)
    }

    func testPressOnTheSendButtonAsks() async throws {
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Send", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions.count, 1, "the service asks because the button says Send")
        XCTAssertTrue(questions[0].contains("Send"), questions[0])
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
    }

    func testClickOnTheSendButtonAsksToo() async throws {
        let tree = await screen.readTree()
        ax.hitTest = { [sendButton] _ in sendButton }
        let result = await run("click", ["id": try id("Send", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions.count, 1)
    }

    func testCmdReturnAsksWhateverTheFieldIsCalled() async {
        _ = await screen.readTree()
        let result = await run("key", ["combo": "cmd+return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions.count, 1)
    }
}
