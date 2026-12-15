import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class FakeLauncher: DesktopAppLauncher {
    var installed: Set<String> = ["safari"]
    var opened: [String] = []
    func exists(_ name: String) -> Bool { installed.contains(name.lowercased()) }
    func open(_ name: String) async -> String? {
        guard exists(name) else { return nil }
        opened.append(name)
        return name.capitalized
    }
}

/// The desktop agent's screen on the synthetic app: every call goes through `DesktopService`, so the rules of the `desktop_*` tools hold.
@MainActor
final class DesktopAgentScreenTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var launcher: FakeLauncher!
    var opener: FakeOpener!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []
    var answer = true

    let windowFrame = DesktopRect(x: -1000, y: 50, width: 800, height: 600)
    let save = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])
    let delete = FakeEl(AXNode(role: "Button", title: "Delete"), actions: ["AXPress"])
    let field = FakeEl(AXNode(role: "TextField", title: "Title", value: ""), settable: ["AXValue"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let page = FakeEl(AXNode(role: "ScrollArea", description: "Page"))

    override func setUp() async throws {
        save.frame = DesktopRect(x: -900, y: 100, width: 100, height: 40)
        delete.frame = DesktopRect(x: -700, y: 100, width: 100, height: 40)
        field.frame = DesktopRect(x: -900, y: 160, width: 200, height: 30)
        secret.frame = DesktopRect(x: -900, y: 200, width: 200, height: 30)
        page.frame = DesktopRect(x: -1000, y: 250, width: 800, height: 400)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [save, delete, field, secret, page])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        ax.focusedEl = field
        ax.hitTest = { [save, delete] point in point.x < -750 ? save : delete }
        launcher = FakeLauncher()
        opener = FakeOpener()
        records = []
        questions = []
        answer = true
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.opener = opener
        deps.enabled = { true }
        deps.approve = { _ in XCTFail("the screen's approver replaces this one"); return false }
        deps.record = { [unowned self] in records.append($0) }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: launcher)
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, "no \(label) in \(text)")
        let number = line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }
        return try XCTUnwrap(Int(number))
    }

    private func run(_ name: String, _ args: [String: Any] = [:], approved: Bool = false) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: approved) { [unowned self] question in
            questions.append(question)
            return answer
        }
    }

    private func png(width: Int, height: Int) -> Data {
        func be(_ value: Int) -> [UInt8] { [UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)] }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + be(13) + Array("IHDR".utf8) + be(width) + be(height))
    }

    // MARK: Reading

    func testTheFrontWindowIsReadWithIdsAndNoPasswordText() async throws {
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure)
        XCTAssertTrue(tree.text.contains("Frontmost app: Notes\nWindow: \"Draft\""), tree.text)
        XCTAssertNoThrow(try id("Save", in: tree.text))
        XCTAssertFalse(tree.text.contains("hunter2"))
        XCTAssertTrue(tree.text.contains("passwordfield"))
    }

    func testNoAppInFrontOrNoAccessibilityIsAFailureTheModelCanSee() async {
        ax.frontmost = false
        let none = await screen.readTree()
        XCTAssertEqual(none.failure, "No app is in front.")
        ax.frontmost = true
        ax.trusted = false
        XCTAssertNotNil(screen.unavailable)
        let untrusted = await screen.readTree()
        XCTAssertNotNil(untrusted.failure)
    }

    func testIdsSurviveASecondRead() async throws {
        let first = try id("Save", in: await screen.readTree().text)
        save.node.title = "Save"
        let second = try id("Save", in: await screen.readTree().text)
        XCTAssertEqual(first, second)
    }

    // MARK: Acting

    func testPressUsesTheAXPressAction() async throws {
        let target = try id("Save", in: await screen.readTree().text)
        let result = await run("press", ["id": target])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.how, "AXPress")
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
        XCTAssertTrue(questions.isEmpty)
    }

    func testAnUnknownIdIsAnErrorNotACrash() async {
        _ = await screen.readTree()
        let result = await run("press", ["id": 99])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("no element with id 99"), result.text)
    }

    func testTheMarkerTargetIsTheElementsCentreAndLabel() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let aimed = await screen.target(of: DesktopToolCall(name: "press", args: ["id": target]))
        XCTAssertEqual(aimed.point, DesktopPoint(x: -650, y: 120))
        XCTAssertEqual(aimed.label, "Delete")
        XCTAssertFalse(aimed.secure)
        let none = await screen.target(of: DesktopToolCall(name: "key", args: ["combo": "cmd+t"]))
        XCTAssertNil(none.point)
    }

    func testAPasswordFieldIsMarkedSecureAndNeverOperated() async throws {
        let tree = await screen.readTree().text
        let line = try XCTUnwrap(tree.split(separator: "\n").first { $0.contains("passwordfield") })
        let target = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let aimed = await screen.target(of: DesktopToolCall(name: "set_value", args: ["id": target, "text": "x"]))
        XCTAssertTrue(aimed.secure)
        let result = await run("set_value", ["id": target, "text": "x"], approved: true)
        XCTAssertTrue(result.isError, "even a yes cannot type into a password field")
        XCTAssertTrue(ax.sets.isEmpty)
    }

    func testTheServicesOwnApprovalGoesToTheLoopsPillAndANoDeclines() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        answer = false
        let result = await run("press", ["id": target])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.declined)
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("Delete"), questions[0])
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testAnActionTheUserAlreadyApprovedIsNotAskedAgain() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let result = await run("press", ["id": target], approved: true)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(ax.performed.map(\.1), ["Delete"])
    }

    func testKeysAreSentToTheFrontAppOnly() async {
        _ = await screen.readTree()
        let result = await run("key", ["combo": "cmd+t"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.posted.map(\.0.label), ["cmd+t"])
        XCTAssertEqual(ax.posted.map(\.1), [4242])
    }

    func testScrollingTheMainAreaPostsWheelEventsOverTheWindow() async {
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down", "amount": 1.0])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.scrolls.map(\.direction), [.down])
        XCTAssertEqual(ax.scrolls.map(\.lines), [12], "one page is 12 lines")
        XCTAssertEqual(ax.scrolls.first?.point, DesktopPoint(x: -600, y: 350), "the window's centre")
        _ = await run("scroll", ["direction": "up", "amount": 0.4])
        XCTAssertEqual(ax.scrolls.last?.lines, 5)
        _ = await run("scroll", ["direction": "down", "amount": 3])
        XCTAssertEqual(ax.scrolls.last?.lines, 20, "capped")
    }

    func testTypingGoesToTheFocusedFieldAndReturnFollowsWhenAsked() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "hello", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.typed, ["hello"])
        XCTAssertEqual(ax.posted.map(\.0.label), ["return"])
    }

    func testTypingIntoAPasswordFocusIsRefused() async {
        ax.focusedEl = secret
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "hunter2"], approved: true)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(ax.typed.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testSetValueWritesTheFieldAndCanSubmit() async throws {
        let target = try id("Title", in: await screen.readTree().text)
        let result = await run("set_value", ["id": target, "text": "Hello", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.sets.map(\.1), ["Hello"])
        XCTAssertEqual(ax.posted.map(\.0.label), ["return"])
    }

    func testOpeningAnAppAndAnAddress() async {
        let app = await run("open_app", ["name": "safari"])
        XCTAssertEqual(app.text, "opened Safari")
        XCTAssertEqual(launcher.opened, ["safari"])
        let missing = await run("open_app", ["name": "nothing"])
        XCTAssertTrue(missing.isError)
        let url = await run("open_url", ["url": "https://apple.com", "app": "Safari"])
        XCTAssertFalse(url.isError, url.text)
        XCTAssertEqual(opener.opened.first?.0.host, "apple.com")
    }

    func testAnUnknownToolIsAnError() async {
        let result = await run("explode")
        XCTAssertTrue(result.isError)
    }

    // MARK: Pixels

    func testAScreenshotComesBackAsAPicture() async {
        ax.picture = png(width: 400, height: 300)
        _ = await screen.readTree()
        let result = await run("screenshot")
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.image, png(width: 400, height: 300))
        XCTAssertTrue(result.text.contains("400x300"), result.text)
    }

    func testClickAtConvertsScreenshotPixelsToTheWindowsPoints() async {
        ax.picture = png(width: 400, height: 300)
        _ = await screen.readTree()
        let before = await run("click_at", ["x": 200, "y": 150])
        XCTAssertTrue(before.isError, "a screenshot comes first")
        _ = await run("screenshot")
        let aimed = await screen.target(of: DesktopToolCall(name: "click_at", args: ["x": 200, "y": 150]))
        XCTAssertEqual(aimed.point, DesktopPoint(x: -600, y: 350), "the window is twice the screenshot, and starts at its frame")
        let result = await run("click_at", ["x": 200, "y": 150])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .down }.first?.0.point, DesktopPoint(x: -600, y: 350))
    }

    func testDraggingByIdsMovesWithTheButtonHeldAndAsksWhenAnEndIsRisky() async throws {
        let tree = await screen.readTree().text
        let from = try id("Save", in: tree), to = try id("Delete", in: tree)
        answer = false
        let declined = await run("drag", ["from_id": from, "to_id": to])
        XCTAssertTrue(declined.declined, "the end says Delete")
        XCTAssertTrue(ax.mouseEvents.isEmpty)
        answer = true
        let result = await run("drag", ["from_id": from, "to_id": to])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.mouseEvents.map(\.0.phase).first, .move)
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .drag }.count, 12)
        XCTAssertEqual(ax.mouseEvents.last?.0.phase, .up)
        XCTAssertEqual(ax.mouseEvents.last?.0.point, DesktopPoint(x: -650, y: 120))
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .down }.first?.0.point, DesktopPoint(x: -850, y: 120))
    }

    func testPNGSizeReadsTheHeader() {
        XCTAssertEqual(ServiceDesktopScreen.pngSize(png(width: 1600, height: 900))?.width, 1600)
        XCTAssertEqual(ServiceDesktopScreen.pngSize(png(width: 1600, height: 900))?.height, 900)
        XCTAssertNil(ServiceDesktopScreen.pngSize(Data([1, 2, 3])))
    }

    // MARK: The loop on this screen (S2, S3)

    private final class ScriptedModel: DesktopModelProvider, @unchecked Sendable {
        var name = "Scripted"
        var script: [[DesktopToolCall]]
        private var turns = 0
        init(_ script: [[DesktopToolCall]]) { self.script = script }
        func turn(history: [DesktopMessage], system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            var calls = turns < script.count ? script[turns] : []
            turns += 1
            for index in calls.indices { calls[index].id = "c\(turns)-\(index)"; _ = await run(calls[index]) }
            return DesktopTurn(text: "", calls: calls, stopReason: "end_turn", headers: 0, firstCall: 0, total: 0)
        }
    }

    private func agent(model: DesktopModelProvider, answers: [Bool]) -> (DesktopAgent, () -> [String]) {
        var remaining = answers
        var asked: [String] = []
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { model }
        agent.confirm = { question in asked.append(question); return remaining.isEmpty ? false : remaining.removeFirst() }
        return (agent, { asked })
    }

    func testTheLoopAsksOnceBeforePressingDeleteAndThenPressesIt() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let model = ScriptedModel([[DesktopToolCall(name: "press", args: ["id": target])], [DesktopToolCall(name: "done", args: ["summary": "Deleted."])]])
        let (agent, asked) = agent(model: model, answers: [true])
        let result = await agent.run(transcript: "delete the draft", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(asked(), ["Press \"Delete\"?"], "one question, not one from the loop and one from the service")
        XCTAssertEqual(ax.performed.map(\.1), ["Delete"])
    }

    func testTheLoopNeverPressesDeleteAfterANo() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let model = ScriptedModel([[DesktopToolCall(name: "press", args: ["id": target])], [DesktopToolCall(name: "done", args: ["summary": "x"])]])
        let (agent, asked) = agent(model: model, answers: [false])
        let result = await agent.run(transcript: "delete the draft", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .declined)
        XCTAssertEqual(asked().count, 1)
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertEqual(records.last?.outcome, nil, "nothing reached the service")
    }

    func testAFastPathScrollThroughTheRealScreenNeedsNoModel() async {
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { XCTFail("no model"); return nil }
        var table = ""
        agent.writeLog = { table = $0 }
        let result = await agent.run(transcript: "scroll down", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done, result.summary)
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertTrue(table.contains("action scroll"), table)
    }
}
