import XCTest
@testable import IronPetCore

/// Agent-facing refusals and failures name the pet by its configured name.
@MainActor
final class PetNameRefusalTests: XCTestCase {
    private var saved: Config!

    override func setUp() async throws {
        saved = ConfigStore.shared.config
        var config = saved!
        config.pet.name = "Mochi"
        ConfigStore.shared.usePreview(config)
    }

    override func tearDown() async throws {
        ConfigStore.shared.usePreview(saved)
    }

    func testMemoryUnavailableNamesThePet() async {
        let api = MemoryAPI(services: { nil })
        guard case .failure(let failure) = api.callTool("memory_search", [:]) else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.message, "Mochi's memory is not available right now")
    }

    func testAutomationRefusalNamesThePet() async {
        let call = ACPToolCall(id: "1", title: "Edit", kind: "edit", paths: [LegacyMemoryFiles.directory.appendingPathComponent("me.md").path])
        let decision = AutomationSession.decision(for: call)
        XCTAssertFalse(decision.allow)
        XCTAssertEqual(decision.message, "Automations may not edit Mochi's memory files")
    }

    func testInboxReviewRefusalNamesThePet() async {
        let call = ACPToolCall(id: "1", title: "Run", kind: "execute", rawInput: ["command": "rm -rf /tmp/x"])
        let decision = InboxReviewer.decide(call)
        XCTAssertFalse(decision.allow)
        XCTAssertTrue(decision.message.hasPrefix("Mochi's inbox review"), decision.message)
    }

    func testToolTextsNameThePetAndFollowARename() async {
        XCTAssertTrue(MCPEndpoint.instructions.contains("Mochi's memory"))
        XCTAssertTrue(MemoryMCP.guide.contains("Mochi recorded"))
        XCTAssertTrue(TaskMCP.guide.contains("Mochi's window"))
        XCTAssertTrue(AutomationMCP.guide.contains("(Mochi)"))
        var renamed = ConfigStore.shared.config
        renamed.pet.name = "Pip"
        ConfigStore.shared.usePreview(renamed)
        XCTAssertTrue(MCPEndpoint.instructions.contains("Pip's memory"))
        XCTAssertFalse(MCPEndpoint.instructions.contains("Mochi"))
    }
}
