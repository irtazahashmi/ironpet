import XCTest
@testable import IronPetCore

final class DesktopHelperDismissalTests: XCTestCase {
    // S18
    func testAClosedHelperStaysHiddenInEveryLookUntilTheNextRequest() {
        var dismissal = DesktopHelperDismissal()
        for look in DesktopAvatarLook.allCases where look != .off {
            XCTAssertTrue(dismissal.showsAvatar(look: look), "\(look) shows before the close")
        }
        dismissal.dismiss()
        for look in DesktopAvatarLook.allCases {
            XCTAssertFalse(dismissal.showsAvatar(look: look), "\(look) stays hidden after the close")
        }
        dismissal.requestStarted()
        for look in DesktopAvatarLook.allCases {
            XCTAssertEqual(dismissal.showsAvatar(look: look), look != .off, "\(look) after a new request")
        }
    }

    func testTheOffLookNeverShows() {
        XCTAssertFalse(DesktopHelperDismissal().showsAvatar(look: .off))
    }
}
