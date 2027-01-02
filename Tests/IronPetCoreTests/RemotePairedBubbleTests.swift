import XCTest
@testable import IronPetCore

/// The notice a device that paired with a code leaves on the Mac, with a button that removes it.
final class RemotePairedBubbleTests: XCTestCase {
    func testTheNoticeNamesTheDeviceAndTheServerAndHasOneMacOnlyRemoveButton() {
        var removed = 0
        let device = RemoteDevice(id: "d1", name: "Ana's iPhone", created: Date())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = BubbleBuilders.remotePairedBubble(device, machine: "Studio Mac", remove: { removed += 1 }, now: now)
        XCTAssertEqual(draft.id, "remote-paired:d1")
        XCTAssertEqual(draft.title, "Ana's iPhone paired with Studio Mac")
        XCTAssertTrue(draft.macOnly, "a phone sees the text without the button")
        XCTAssertEqual(draft.actions.map(\.title), ["Remove"])
        XCTAssertEqual(draft.actions.first?.style, .destructive)
        XCTAssertEqual(draft.expires, now.addingTimeInterval(RemoteService.codeLifetime))
        draft.handlers.actions["remove"]?()
        XCTAssertEqual(removed, 1)
    }

    func testTheNoticeOfAPhoneAndOfADesktopAppBothSayTheyHaveFullAccess() {
        let device = RemoteDevice(id: "d2", name: "Office PC", created: Date(), kind: .windows)
        let draft = BubbleBuilders.remotePairedBubble(device, machine: "Studio Mac", remove: {})
        XCTAssertEqual(draft.body, "It paired with a pairing code and has full access to ironpet on this server. Remove it if you did not pair it yourself.")
        let phone = BubbleBuilders.remotePairedBubble(RemoteDevice(id: "d4", name: "P", created: Date()), machine: "M", remove: {})
        XCTAssertEqual(phone.body, draft.body)
        XCTAssertFalse((draft.body ?? "").contains("Full control"))
        XCTAssertNotEqual(draft.symbol, BubbleBuilders.remotePairedBubble(RemoteDevice(id: "d3", name: "P", created: Date()), machine: "M", remove: {}).symbol)
    }
}
