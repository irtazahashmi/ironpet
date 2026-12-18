import XCTest
@testable import IronPetCore

/// The agent loop around hover, show_menu and a press that changed nothing (S130 to S132).
@MainActor
final class DesktopHoverAgentTests: XCTestCase {
    var screen: FakeScreen!
    var agent: DesktopAgent!
    var provider: FakeProvider?

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { [unowned self] in provider }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done() -> DesktopToolCall { call("done", ["summary": "Finished."]) }

    private func firstResultText() -> String {
        for message in provider?.histories.last ?? [] {
            if case .results(let results, _) = message { return results.map(\.outcome.text).joined(separator: "\n") }
        }
        return ""
    }

    func testAPressThatChangedNothingSaysSo() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        _ = await agent.run(transcript: "cancel it", timing: DesktopTiming())
        let text = firstResultText()
        XCTAssertTrue(text.contains("Nothing on the screen changed after this"), text)
        XCTAssertTrue(text.contains("do not report it as done"), text)
    }

    func testAPressThatChangedTheTreeIsNotQuestioned() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        screen.during = { [unowned self] _ in screen.tree += "\n[4] button \"Close\"" }
        _ = await agent.run(transcript: "cancel it", timing: DesktopTiming())
        XCTAssertFalse(firstResultText().contains("Nothing on the screen changed after this"), firstResultText())
    }

    func testAClickThatChangedOnlyThePictureIsNotQuestioned() async {
        // The tree is the same, but the settle saw the picture move after a click at a pixel.
        provider = FakeProvider([[call("click_at", ["x": 10, "y": 10])], [done()]])
        screen.settleResult = DesktopSettle.Result(outcome: .settled(after: 0.45), first: DesktopPixelPrint(width: 1, height: 1, cells: [1]),
                                                   last: DesktopPixelPrint(width: 1, height: 1, cells: [2]), elapsed: 0.45)
        _ = await agent.run(transcript: "click it", timing: DesktopTiming())
        XCTAssertFalse(firstResultText().contains("Nothing on the screen changed after this"), firstResultText())
        XCTAssertTrue(firstResultText().contains("The window changed.") || firstResultText().contains("The picture changed; the elements did not."), firstResultText())
    }

    func testAPressInATurnWithAnotherActionIsLeftAlone() async {
        provider = FakeProvider([[call("press", ["id": 2]), call("type_text", ["text": "x"])], [done()]])
        _ = await agent.run(transcript: "do both", timing: DesktopTiming())
        XCTAssertFalse(firstResultText().contains("Nothing on the screen changed after this"), firstResultText())
    }

    func testAFailedPressKeepsItsErrorOnly() async {
        provider = FakeProvider([[call("press", ["id": 2])], [done()]])
        screen.result = { _ in DesktopToolResult(text: "error: no press action", isError: true) }
        _ = await agent.run(transcript: "cancel it", timing: DesktopTiming())
        XCTAssertFalse(firstResultText().contains("Nothing on the screen changed after this"))
    }

    func testAHoverThatShowedNothingSaysNothingAppeared() async {
        provider = FakeProvider([[call("hover", ["id": 1])], [done()]])
        _ = await agent.run(transcript: "show the reactions", timing: DesktopTiming())
        let text = firstResultText()
        XCTAssertTrue(text.contains("Nothing new appeared"), text)
        XCTAssertFalse(text.contains("do not report it as done"), "a hover is not an action to report")
    }

    func testTheUsersMouseLetsGoOfAHover() async {
        agent.receive(.mouseMoved(distance: 2))
        XCTAssertEqual(screen.mouseTaken, 0, "a jostle is not the user taking the mouse")
        agent.receive(.mouseMoved(distance: 30))
        agent.receive(.mouseDown)
        agent.receive(.scroll)
        XCTAssertEqual(screen.mouseTaken, 3)
        agent.receive(.key(code: 0))
        XCTAssertEqual(screen.mouseTaken, 3, "a key is not the mouse")
    }

    func testTheAgentsOwnPointerEventsNeverReleaseTheHover() async {
        agent.receive(.mouseMoved(distance: 300), userData: DesktopInputGuard.ownEventMarker)
        agent.receive(.mouseDown, userData: DesktopInputGuard.ownEventMarker)
        XCTAssertEqual(screen.mouseTaken, 0)
    }

    func testTheToolsAreListedWithTheirIds() async {
        let names = DesktopAgentTools.all.map(\.name)
        XCTAssertTrue(names.contains("hover") && names.contains("show_menu"))
        let hover = DesktopAgentTools.all.first { $0.name == "hover" }
        XCTAssertNotNil(hover?.properties["id"])
        XCTAssertNotNil(hover?.properties["x"])
        XCTAssertTrue(hover?.required.isEmpty == true)
        XCTAssertEqual(DesktopAgentTools.all.first { $0.name == "show_menu" }?.required, ["id"])
        XCTAssertEqual(Set(names).count, names.count)
    }
}
