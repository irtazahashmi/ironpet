import XCTest
@testable import IronPet
@testable import IronPetCore

/// A bubble raised by another pet's chat opens that pet's chat. Agent 1's opens agent 1's.
@MainActor
final class AnnouncerAgentChatTests: XCTestCase {
    private var opened: [String] = []
    private var announcer: Announcer!

    override func setUp() {
        opened = []
        announcer = Announcer(notifier: Notifier())
        announcer.openChat = { [unowned self] in opened.append("agent 1") }
        announcer.openAgentChat = { [unowned self] in opened.append($0) }
    }

    private func press(_ id: String, action: String? = nil) throws {
        try BubblesAPI(store: announcer.bubbles).press(PressBubbleRequest(bubble: id, action: action))
    }

    func testAnotherPetsChatBubbleCarriesItsIDAndOpensItsChat() throws {
        announcer.chat("Bunny: done", agent: "bunny")
        XCTAssertEqual(announcer.bubbles.bubbles.first?.agentID, "bunny")
        try press("chat")
        announcer.chat("Bunny: done", agent: "bunny")
        try press("chat", action: "open-chat")
        XCTAssertEqual(opened, ["bunny", "bunny"])
    }

    func testAgentOnesBubbleHasNoIDAndReplacingBunnysBubbleDropsItsID() throws {
        announcer.chat("Bunny: done", agent: "bunny")
        announcer.chat("Ghost: done")
        XCTAssertNil(announcer.bubbles.bubbles.first { $0.id == "chat" }?.agentID)
        try press("chat")
        announcer.chat("Ghost: done", agent: AgentOwner.defaultID)
        XCTAssertNil(announcer.bubbles.bubbles.first { $0.id == "chat" }?.agentID)
        XCTAssertEqual(opened, ["agent 1"])
    }

    func testAnApprovalOfAnotherPetOpensItsChatFromOpenChat() throws {
        let id = UUID()
        announcer.approval(id: id, title: "run ls", detail: "ls", agentName: "Bunny", agent: AgentID("bunny"))
        let bubble = try XCTUnwrap(announcer.bubbles.bubbles.first)
        XCTAssertEqual(bubble.agentID, "bunny")
        try press(bubble.id, action: "open-chat")
        XCTAssertEqual(opened, ["bunny"])
        announcer.approval(id: UUID(), title: "run ls", detail: "ls")
        let agentOne = try XCTUnwrap(announcer.bubbles.bubbles.last)
        XCTAssertNil(agentOne.agentID)
        try press(agentOne.id, action: "open-chat")
        XCTAssertEqual(opened, ["bunny", "agent 1"])
    }

    func testANotificationClickOpensThePetItNames() {
        announcer.notifier.onOpenChat?("bunny")
        announcer.notifier.onOpenChat?(nil)
        announcer.notifier.onOpenChat?("")
        announcer.notifier.onOpenChat?(AgentOwner.defaultID)
        XCTAssertEqual(opened, ["bunny", "agent 1", "agent 1", "agent 1"])
    }
}
