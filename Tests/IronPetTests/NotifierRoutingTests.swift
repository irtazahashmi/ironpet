import XCTest
@testable import IronPet
@testable import IronPetCore

/// A click on a chat or approval notification opens the chat of the pet it is about. Older notifications carry no agent.
final class NotifierRoutingTests: XCTestCase {
    private let id = UUID()

    func testChatInfoCarriesTheAgentOfAnotherPetOnly() {
        let bunny = Notifier.chatInfo(agent: "bunny")
        XCTAssertEqual(bunny["chat"] as? Bool, true)
        XCTAssertEqual(bunny["agent"] as? String, "bunny")
        let agentOne = Notifier.chatInfo(agent: nil)
        XCTAssertEqual(agentOne["chat"] as? Bool, true)
        XCTAssertNil(agentOne["agent"])
    }

    func testApprovalInfoCarriesTheAgentOfAnotherPetOnly() {
        let bunny = Notifier.approvalInfo(id: id, agent: "bunny")
        XCTAssertEqual(bunny["approval"] as? String, id.uuidString)
        XCTAssertEqual(bunny["agent"] as? String, "bunny")
        let agentOne = Notifier.approvalInfo(id: id, agent: nil)
        XCTAssertEqual(agentOne["approval"] as? String, id.uuidString)
        XCTAssertNil(agentOne["agent"])
    }

    func testAChatClickNamesThePet() {
        XCTAssertEqual(Notifier.route(["chat": true, "agent": "bunny"], action: "com.apple.UNNotificationDefaultActionIdentifier"),
                       .openChat(agent: "bunny"))
    }

    func testAChatClickWithoutAnAgentOpensAgentOne() {
        XCTAssertEqual(Notifier.route(["chat": true], action: "x"), .openChat(agent: nil))
        XCTAssertEqual(Notifier.route(["chat": true, "agent": ""], action: "x"), .openChat(agent: nil))
        XCTAssertEqual(Notifier.route(["chat": true, "agent": 3], action: "x"), .openChat(agent: nil))
        XCTAssertEqual(Notifier.route(["chat": true, "agent": AgentOwner.defaultID], action: "x"), .openChat(agent: nil))
    }

    func testAnApprovalBodyClickNamesThePetAndTheButtonsAnswerTheRequest() {
        let info: [AnyHashable: Any] = ["approval": id.uuidString, "agent": "bunny"]
        XCTAssertEqual(Notifier.route(info, action: "com.apple.UNNotificationDefaultActionIdentifier"), .openChat(agent: "bunny"))
        XCTAssertEqual(Notifier.route(info, action: "allow"), .approval(id, allow: true))
        XCTAssertEqual(Notifier.route(info, action: "deny"), .approval(id, allow: false))
        XCTAssertEqual(Notifier.route(["approval": id.uuidString], action: "x"), .openChat(agent: nil))
    }

    func testOtherNotificationsKeepTheirRoutes() {
        XCTAssertEqual(Notifier.route(["session": "s1"], action: "x"), .session("s1"))
        XCTAssertEqual(Notifier.route(["automation": "a,b"], action: "snooze"), .automation(ids: ["a", "b"], snooze: true))
        XCTAssertEqual(Notifier.route(["file": "/tmp/a.md"], action: "x"), .file("/tmp/a.md"))
        XCTAssertEqual(Notifier.route(["url": "https://example.com"], action: "x"), .url(URL(string: "https://example.com")!))
        XCTAssertNil(Notifier.route([:], action: "x"))
    }
}
