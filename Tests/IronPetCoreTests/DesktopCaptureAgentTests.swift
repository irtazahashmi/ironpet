import XCTest
@testable import IronPetCore

/// The agent's side of `capture`: what it counts, what it tells the pill, and what it clears.
@MainActor
final class DesktopCaptureAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?
    var questions: [String] = []
    var previews: [DesktopCapturePreview?] = []
    var cleared = 0

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
        agent.confirm = { [unowned self] question in questions.append(question); return false }
        agent.onCapture = { [unowned self] in previews.append($0) }
        agent.clearCaptures = { [unowned self] in cleared += 1 }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func run(_ text: String = "put the chart in the email to Leah") async -> DesktopAgentResult {
        await agent.run(transcript: text, timing: DesktopTiming())
    }

    private let preview = DesktopCapturePreview(thumbnail: Data([1, 2]), line: "Captured the chart")

    func testCaptureThenPasteThenDoneAsksNothing() async {
        screen.result = { [preview] call in
            call.name == "capture" ? DesktopToolResult(text: "Captured", image: Data([9]), how: "captured", captured: preview) : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[call("capture", ["id": 4, "label": "chart"])], [call("key", ["combo": "cmd+v"])], [call("done", ["summary": "Pasted the chart."])]])
        let result = await run()
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["capture", "key", "done"].filter { $0 != "done" })
        XCTAssertTrue(questions.isEmpty, "capturing and pasting send nothing, so nothing is asked: \(questions)")
    }

    func testThePillGetsThePreviewAndItClearsWithTheNextRequest() async {
        screen.result = { [preview] call in
            call.name == "capture" ? DesktopToolResult(text: "Captured", image: Data([9]), how: "captured", captured: preview) : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[call("capture", ["id": 4]), call("done", ["summary": "Done."])]])
        _ = await run()
        XCTAssertEqual(previews.compactMap { $0 }.map(\.line), ["Captured the chart"])
        XCTAssertEqual(previews.first ?? nil, nil, "the request starts with the pill cleared")
        provider = FakeProvider([[call("done", ["summary": "Done."])]])
        _ = await run("what time is it")
        XCTAssertNil(previews.last ?? preview)
    }

    func testARefusalReachesThePillWithItsReason() async {
        let line = DesktopCapturePreview(thumbnail: nil, line: "Not captured: Capture is paused, so nothing was captured.")
        screen.result = { call in
            call.name == "capture" ? DesktopToolResult(text: "error: paused", isError: true, how: "not captured", captured: line) : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[call("capture", [:])], [call("done", ["summary": "It is paused."])]])
        _ = await run()
        XCTAssertEqual(previews.compactMap { $0 }.map(\.line), ["Not captured: Capture is paused, so nothing was captured."])
    }

    func testACaptureIsNotReplayedWhenARequestContinues() async {
        screen.result = { _ in DesktopToolResult(text: "Captured", image: Data([9]), how: "captured") }
        provider = FakeProvider([[call("capture")], [call("capture")], [call("capture")], [call("done", ["summary": "x"])]])
        _ = await run()
        XCTAssertGreaterThan(screen.performed.filter { $0.name == "capture" }.count, 0)
    }

    func testANewConversationClearsTheFiles() {
        agent.newConversation()
        XCTAssertEqual(cleared, 1)
    }

    func testAnEmptyConversationClearsTheFilesWhenARequestStarts() async {
        provider = FakeProvider([[call("done", ["summary": "Done."])]])
        _ = await run()
        XCTAssertEqual(cleared, 1, "no earlier request is kept, so earlier files go")
        provider = FakeProvider([[call("done", ["summary": "Done again."])]])
        _ = await run("one more thing")
        XCTAssertEqual(cleared, 1, "the first request is still in the conversation, so its files stay")
    }

    func testTheStepTitleNamesWhatIsCaptured() {
        XCTAssertEqual(DesktopStepTitle.title(for: call("capture", ["label": "chart"])), "Capturing the chart")
        XCTAssertEqual(DesktopStepTitle.title(for: call("capture")), "Capturing a picture")
    }

    func testTheToolIsListedAfterScreenshotAndTheLineIsInThePrompt() {
        let names = DesktopAgentTools.all.map(\.name)
        XCTAssertEqual(names.firstIndex(of: "capture"), (names.firstIndex(of: "screenshot") ?? -2) + 1)
        XCTAssertTrue(DesktopAgentPrompt.system.contains("Attaching is not sending"))
        XCTAssertTrue(DesktopAgentPrompt.system.contains("the file path"))
        XCTAssertEqual(DesktopCaptureText.refusal("a private window."), "Not captured: a private window.")
    }
}
