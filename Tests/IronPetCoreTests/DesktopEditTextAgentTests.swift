import XCTest
@testable import IronPetCore

/// The agent's side of `edit_text` and `read_text`: the stuck check, the confirmation rules, and what may be remembered or logged.
@MainActor
final class DesktopEditTextAgentTests: XCTestCase {
    var shop: ShopScreen!
    var agent: DesktopAgent!
    var provider: ScriptedProvider!

    override func setUp() async throws {
        shop = ShopScreen()
        shop.showsTicks = false
        agent = DesktopAgent(screen: shop)
        provider = ScriptedProvider { _, _ in .init() }
        agent.makeProvider = { [unowned self] in provider }
        agent.confirm = { _ in true }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func edit(_ index: Int, action: String? = nil) -> DesktopToolCall {
        var args: [String: Any] = ["id": 30, "find": "passage \(index) of the text past the first eighty characters", "text": "new \(index)"]
        if let action { args["action"] = action }
        return call("edit_text", args)
    }
    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    // S11
    func testSixVerifiedEditsInARowDoNotEndTheRequestAlthoughTheTreeLooksTheSame() async {
        provider.replace { index, _ in
            index < 6 ? .init(calls: [self.edit(index)]) : .init(calls: [self.call("done", ["summary": "Six edits."])])
        }
        let result = await run("change six passages")
        XCTAssertEqual(result.kind, .done, result.summary)
        XCTAssertEqual(shop.performed.filter { $0.name == "edit_text" }.count, 6)
    }

    func testSelectsAreNotVerifiedEditsSoTheStuckCheckStillEndsARunOfThem() async {
        provider.replace { index, _ in .init(calls: [self.edit(index, action: "select")]) }
        let result = await run("select things")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertLessThanOrEqual(provider.histories.count, 6)
    }

    func testReadTextDoesNotCountAsAnActionForTheStuckCheck() {
        var progress = DesktopProgress(tree: "same")
        for offset in 0..<10 {
            XCTAssertEqual(progress.record(calls: [call("read_text", ["id": 1, "offset": offset * 12_000])], tree: "same", shot: nil, held: false), .fine)
        }
        XCTAssertEqual(progress.unchanged, 0)
    }

    func testEditTextIsNeverReplayedByAgain() async {
        provider.replace { index, _ in
            index == 0 ? .init(calls: [self.call("edit_text", ["find": "a", "text": "b"]), self.call("done", ["summary": "ok"])]) : .init()
        }
        _ = await run("edit it")
        let again = agent.parseFast("again") ?? []
        XCTAssertNil(again.first { DesktopTextTools.names.contains($0.name) }, "an old edit must not run again")
    }

    // Confirmation
    func testNoQuestionForAPasswordFieldForEitherTool() {
        for name in ["edit_text", "read_text"] {
            let tool = call(name, ["find": "x", "text": "y"])
            XCTAssertNil(DesktopConfirmation.reason(for: tool, label: "Password", secure: true), name)
        }
        XCTAssertNotNil(DesktopConfirmation.reason(for: call("set_value", ["text": "y"]), label: "Password", secure: true))
    }

    func testEditTextAsksForARiskyLabelLikeSetValue() {
        XCTAssertNotNil(DesktopConfirmation.reason(for: call("edit_text", ["find": "x", "text": "y"]), label: "Delete account", secure: false))
        XCTAssertNil(DesktopConfirmation.reason(for: call("edit_text", ["find": "x", "text": "y"]), label: "Body", secure: false))
        let question = DesktopConfirmation.question(for: call("edit_text", ["find": "SECRETPASSAGE", "text": "y"]), label: "Body", secure: false)
        XCTAssertFalse(question.contains("SECRETPASSAGE"))
    }

    // What may be remembered
    func testThePassageIsNotInTheConversationMemoryOrTheStepTitle() {
        let tool = call("edit_text", ["find": "SECRETPASSAGE", "text": "NEWTEXT", "id": 3])
        XCTAssertFalse(DesktopConversation.describe(tool, label: "Body").contains("SECRETPASSAGE"))
        XCTAssertFalse(DesktopConversation.describe(tool, label: "Body").contains("NEWTEXT"))
        XCTAssertFalse(DesktopStepTitle.title(for: tool, label: "Body").contains("SECRETPASSAGE"))
        XCTAssertEqual(DesktopStepTitle.title(for: call("read_text")), "Reading the text")
        XCTAssertEqual(DesktopAgentPresenceCheck.presence(tool), .typing)
    }

    func testTheTextOfAReadLeavesTheHistory() {
        XCTAssertTrue(DesktopHistory.treeTools.contains("read_text"))
    }

    func testBothToolsAreOfferedToTheModel() {
        let names = DesktopAgentTools.all.map(\.name)
        XCTAssertTrue(names.contains("read_text") && names.contains("edit_text"))
        XCTAssertEqual(names.last, "done")
        let edit = DesktopAgentTools.all.first { $0.name == "edit_text" }
        XCTAssertNotNil(edit?.properties["text"])
        XCTAssertEqual(edit?.required, ["find"])
    }
}

private enum DesktopAgentPresenceCheck {
    static func presence(_ call: DesktopToolCall) -> DesktopPresence { DesktopPresence.acting(call) }
}
