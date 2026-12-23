import XCTest
@testable import IronPetCore

/// Part AW addendum against the loop: what the model does with the drag check (S525, S526).
@MainActor
final class DesktopDragCheckAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func ellipse(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> DesktopToolCall {
        call("drag", ["from_x": x, "from_y": y, "to_x": x + w, "to_y": y + h])
    }
    private func mouth() -> DesktopToolCall {
        call("drag", ["from_x": 300, "from_y": 400, "to_x": 500, "to_y": 400, "path": [[350, 440], [400, 460], [450, 440]]])
    }
    private func results(_ history: [DesktopMessage]) -> [DesktopMessage.Result] {
        history.flatMap { message -> [DesktopMessage.Result] in
            if case .results(let list, _) = message { return list }
            return []
        }
    }

    /// S525
    func testThePromptAndTheDragToolSayWhatToDoWithTheVerdict() async {
        XCTAssertTrue(DesktopAgentPrompt.system.contains("- After a drag, read what the result says. If it says the picture changed or ironpet could not tell, look at the picture and decide whether it is what you meant. For a drawing, before done, compare every part the user asked for with the picture; draw what is missing."))
        let drag = DesktopAgentTools.all.first { $0.name == "drag" }
        XCTAssertTrue(drag?.description.contains("path is a list of [x, y] points in picture pixels for a freehand line; the pointer goes through every point in order.") == true)
        XCTAssertNotNil(drag?.properties["path"])
    }

    /// S526: a scripted smiley. Each drag reports a change, the model calls done once.
    func testASmileyOfFourDragsEndsWithOneDone() async {
        screen.result = { call in
            call.name == "drag" ? DesktopToolResult(text: DesktopDragCheck.changedText, how: "drag") : DesktopToolResult(text: "ok", how: "fake")
        }
        // A drawing changes the picture while the tree stays the same, as it does on a real canvas.
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.5), first: DesktopPixelPrint(width: 1, height: 1, cells: [1]),
                                                   last: DesktopPixelPrint(width: 1, height: 1, cells: [9]), elapsed: 0.5)
        provider = FakeProvider([[ellipse(100, 100, 400, 400)], [ellipse(200, 200, 40, 40)], [ellipse(360, 200, 40, 40)], [mouth()],
                                 [call("done", ["summary": "Drew a smiley.", "check": "face, both eyes and a mouth", "outcome": "done"])]])
        let result = await agent.run(transcript: "draw a smiley", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.filter { $0.name == "drag" }.count, 4)
        let mouthCall = screen.performed.last { $0.name == "drag" }
        XCTAssertEqual((mouthCall?.args["path"] as? [Any])?.count, 3)
    }

    /// S526: one eye's drag returns "cannot tell". That is not a no-effect error, so the same drag is not refused, and the model that
    /// looks at the picture may draw it again.
    func testACannotTellDragMayBeDrawnAgainAndIsNeverRefused() async {
        var eyes = 0
        screen.result = { [unowned self] call in
            guard call.name == "drag" else { return DesktopToolResult(text: "ok", how: "fake") }
            if call.args["from_x"] as? Double == 360 { eyes += 1; return DesktopToolResult(text: eyes == 1 ? DesktopDragCheck.cannotTellText : DesktopDragCheck.changedText, how: "drag") }
            return DesktopToolResult(text: DesktopDragCheck.changedText, how: "drag")
        }
        provider = FakeProvider([[ellipse(100, 100, 400, 400)], [ellipse(360, 200, 40, 40)], [ellipse(360, 200, 40, 40)],
                                 [call("done", ["summary": "Drew the face and the right eye.", "check": "both eyes", "outcome": "done"])]])
        let result = await agent.run(transcript: "draw a smiley", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.filter { $0.name == "drag" }.count, 3, "the repeat was not refused: cannot tell is not no effect")
        let sent = results(provider?.histories.last ?? []).map(\.outcome.text)
        XCTAssertTrue(sent.contains { $0.hasPrefix(DesktopDragCheck.cannotTellText) }, "\(sent)")
    }

    /// S526: a done that names a missing part is partial, not a plain done.
    func testADoneThatNamesAMissingPartIsPartial() async {
        screen.result = { call in
            call.name == "drag" ? DesktopToolResult(text: DesktopDragCheck.cannotTellText, how: "drag") : DesktopToolResult(text: "ok", how: "fake")
        }
        provider = FakeProvider([[ellipse(100, 100, 400, 400)],
                                 [call("done", ["summary": "Drew the face, the left eye is missing.", "check": "no left eye in the picture", "outcome": "partial"])]])
        let result = await agent.run(transcript: "draw a smiley", timing: DesktopTiming())
        XCTAssertEqual(result.shortfall, .partial, "a done that names a missing part is not a plain done")
    }
}
