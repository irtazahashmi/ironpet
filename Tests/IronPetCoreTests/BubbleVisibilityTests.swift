import XCTest
@testable import IronPetCore

final class BubbleVisibilityTests: XCTestCase {
    private let card = UUID()

    private func bubble(_ id: String, agent: String? = nil) -> Bubble {
        Bubble(id: id, symbol: "bell", tint: .accent, title: id, agentID: agent)
    }

    private func hidden(_ bubbles: [Bubble], chat: OpenChat?) -> Set<String> {
        BubbleVisibility.hidden(bubbles, openChat: chat)
    }

    func testNothingIsHiddenWithoutAnOpenChat() {
        let all = [bubble("chat"), bubble("say"), bubble(BubbleBuilders.approvalID(card))]
        XCTAssertEqual(hidden(all, chat: nil), [])
    }

    func testAgentOneChatHidesAgentOnesChatAndSayBubbles() {
        let chat = OpenChat(agentID: AgentOwner.defaultID)
        XCTAssertEqual(hidden([bubble("chat"), bubble("say")], chat: chat), ["chat", "say"])
        XCTAssertEqual(hidden([bubble("chat", agent: AgentOwner.defaultID)], chat: chat), ["chat"])
    }

    func testAnotherPetsChatAndSayBubblesShow() {
        let chat = OpenChat(agentID: AgentOwner.defaultID)
        XCTAssertEqual(hidden([bubble("chat", agent: "bunny"), bubble("say", agent: "bunny")], chat: chat), [])
    }

    func testAPetsOpenChatHidesItsOwnBubblesOnly() {
        let chat = OpenChat(agentID: "bunny")
        XCTAssertEqual(hidden([bubble("chat", agent: "bunny"), bubble("say", agent: "bunny")], chat: chat), ["chat", "say"])
        XCTAssertEqual(hidden([bubble("chat"), bubble("say")], chat: chat), [])
    }

    func testApprovalHidesOnlyWhenItsCardIsInTheOpenChat() {
        let id = BubbleBuilders.approvalID(card)
        XCTAssertEqual(hidden([bubble(id)], chat: OpenChat(agentID: "bunny", approvals: [card])), [id])
        XCTAssertEqual(hidden([bubble(id)], chat: OpenChat(agentID: "bunny", approvals: [UUID()])), [])
        XCTAssertEqual(hidden([bubble(id)], chat: OpenChat(agentID: "bunny")), [])
        XCTAssertEqual(hidden([bubble("approval:not-a-uuid")], chat: OpenChat(agentID: "bunny", approvals: [card])), [])
    }

    func testApprovalIDCaseDoesNotMatter() {
        let lower = bubble("approval:\(card.uuidString.lowercased())")
        XCTAssertEqual(hidden([lower], chat: OpenChat(agentID: "bunny", approvals: [card])), [lower.id])
    }

    func testEveryOtherKindShowsInAnyOpenChat() {
        let chat = OpenChat(agentID: AgentOwner.defaultID, approvals: [card])
        let others = ["automation:water", "alert:disk", "session:1", "pairing", "call", "brief", "meeting", "permission:mic"]
        XCTAssertEqual(hidden(others.map { bubble($0) }, chat: chat), [])
    }
}
