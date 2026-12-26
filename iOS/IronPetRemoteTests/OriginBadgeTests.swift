import IronPetKit
import XCTest
@testable import IronPetRemote

/// The badge under a message the phone's chat shows for a message sent from another client.
final class OriginBadgeTests: XCTestCase {
    func testADesktopAppMessageShowsItsNameAndAComputer() throws {
        let badge = try XCTUnwrap(OriginBadge(origin: "ios", sender: RemoteChatSender(deviceID: "d", kind: "windows", name: "OFFICE-PC")))
        XCTAssertEqual(badge.label, "OFFICE-PC")
        XCTAssertEqual(badge.symbol, "desktopcomputer")
    }

    func testAPhoneOrNoSenderStaysIPhone() throws {
        let phone = try XCTUnwrap(OriginBadge(origin: "ios", sender: RemoteChatSender(deviceID: "d", kind: "phone", name: "Ana's iPhone")))
        XCTAssertEqual(phone.label, "iPhone")
        XCTAssertEqual(phone.symbol, SharedSymbols.sourceIPhone)
        let none = try XCTUnwrap(OriginBadge(origin: "ios"))
        XCTAssertEqual(none.label, "iPhone")
        XCTAssertEqual(none.symbol, SharedSymbols.sourceIPhone)
    }
}
