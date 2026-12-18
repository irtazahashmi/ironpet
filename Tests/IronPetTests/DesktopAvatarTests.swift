import XCTest
import IronPetCore
@testable import IronPet

@MainActor
final class DesktopAvatarTests: XCTestCase {
    // S9: desktop mode holds the pet's narrating bubbles back.
    func testDesktopModeHoldsTheChatAndSayBubblesOnly() {
        XCTAssertTrue(Announcer.holdsBubble(id: "chat", desktopModeOn: true))
        XCTAssertTrue(Announcer.holdsBubble(id: "say", desktopModeOn: true))
        XCTAssertFalse(Announcer.holdsBubble(id: "chat", desktopModeOn: false))
        XCTAssertFalse(Announcer.holdsBubble(id: "say", desktopModeOn: false))
        let others = [Announcer.approvalID(UUID()), "session:abc", "meeting-summary", "task-suggestions", "call", "meeting"]
        for id in others { XCTAssertFalse(Announcer.holdsBubble(id: id, desktopModeOn: true), id) }
    }

    // S10: every look is reachable through the model, and the model's look never depends on a pill.
    func testTheModelReachesEveryLook() {
        for look in DesktopAvatarLook.allCases {
            let model = PreviewRenderer.avatarModel(look: look, companion: .flame)
            XCTAssertEqual(model.look, look)
        }
    }
}
