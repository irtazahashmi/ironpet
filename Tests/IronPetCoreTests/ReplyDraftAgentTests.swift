import XCTest
@testable import IronPetCore

@MainActor
final class ReplyDraftAgentTests: XCTestCase {
    func testWithNoSettingTheChatAgentWritesOnItsCheapModel() {
        let setting = Config.ReplyDraft()
        XCTAssertEqual(setting.reader(chatAgent: "claude"), ReflectionReader(agent: "claude", model: "haiku"))
        XCTAssertEqual(setting.reader(chatAgent: "cursor"), ReflectionReader(agent: "cursor", model: nil), "S1: no cheap model, so the default")
    }

    func testAPickedModelGoesToTheAgentThatWrites() {
        XCTAssertEqual(Config.ReplyDraft(model: "sonnet").reader(chatAgent: "claude").model, "sonnet", "S2")
        XCTAssertEqual(Config.ReplyDraft(agent: "claude", model: "opus").reader(chatAgent: "cursor"),
                       ReflectionReader(agent: "claude", model: "opus"), "a picked agent replaces the chat's")
        XCTAssertNil(Config.ReplyDraft(model: Config.ReplyDraft.defaultModel).reader(chatAgent: "claude").model, "Default sends no model")
        XCTAssertEqual(Config.ReplyDraft(agent: "claude").reader(chatAgent: "cursor").model, "haiku", "Cheapest follows the picked agent")
    }

    func testAnAgentThatIsNotInstalledFailsAtOnceAndNamesSettings() async throws {
        let id = try XCTUnwrap(AgentCatalog.all.first { !$0.builtin }?.id)
        let result = await ReflectionAgent.run(prompt: "hi", reader: ReflectionReader(agent: id, model: nil), spawner: UnsupportedProcessSpawner(),
                                               scratch: "reply-draft-test", feature: .replyDraft, refusal: "no", settings: "General", timeout: 5,
                                               programs: [:], path: "/nonexistent")
        guard case .failure(let error) = result else { return XCTFail("S4: expected a failure") }
        XCTAssertTrue(error.message.contains("Settings"), error.message)
        XCTAssertTrue(error.message.contains("not installed"), error.message)
    }

    func testAnUnknownAgentIdFailsAtOnceAndNamesSettings() async {
        let setting = Config.ReplyDraft(agent: "no-such-agent", model: "sonnet")
        let result = await ReflectionAgent.run(prompt: "hi", reader: setting.reader(chatAgent: "claude"), spawner: UnsupportedProcessSpawner(),
                                               scratch: "reply-draft-test", feature: .replyDraft, refusal: "no", settings: "General", timeout: 5)
        guard case .failure(let error) = result else { return XCTFail("expected a failure") }
        XCTAssertTrue(error.message.contains("Settings"), error.message)
        XCTAssertTrue(error.message.contains("no-such-agent"), error.message)
    }
}
