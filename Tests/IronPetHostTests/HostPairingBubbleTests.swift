import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The bubble the host shows for a pairing request, which the desktop app answers.
@MainActor
final class HostPairingBubbleTests: XCTestCase {
    func testThePairingBubbleNamesTheDeviceAndListsAllowAndDeny() async {
        let request = RemotePairingRequest(id: "p1", deviceName: "Ann's iPhone", created: Date())
        var decided: [String] = []
        let draft = BubbleBuilders.remotePairingBubble(request, machine: "Studio", allow: { decided.append("allow") }, deny: { decided.append("deny") })
        XCTAssertEqual(draft.bubble.id, "remote-pairing:p1")
        XCTAssertEqual(draft.bubble.title, "Allow Ann's iPhone to connect to Studio?")
        XCTAssertEqual(draft.bubble.actions.map(\.title), ["Allow", "Deny"])
        XCTAssertTrue(draft.bubble.macOnly, "only the app on this computer lists the buttons")
        draft.handlers.actions["deny"]?()
        XCTAssertEqual(decided, ["deny"])
    }

    func testAPhoneThatAskedShowsTheSixDigits() async {
        let request = RemotePairingRequest(id: "p2", deviceName: "Ann's iPhone", created: Date(), comparison: "123456")
        let draft = BubbleBuilders.remotePairingBubble(request, machine: "Studio", allow: {}, deny: {})
        XCTAssertTrue(draft.bubble.body?.hasPrefix("Code 123456.") == true)
    }
}
