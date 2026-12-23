import XCTest
@testable import IronPet

final class SpokenMessagePresentationTests: XCTestCase {
    func testThePillShowsOnlyWhileVoiceModeRunsWithTheChatClosed() {
        XCTAssertTrue(SpokenMessageController.showsPill(active: true, chatVisible: false))
        XCTAssertFalse(SpokenMessageController.showsPill(active: true, chatVisible: true), "the chat's voice bar shows it instead")
        XCTAssertFalse(SpokenMessageController.showsPill(active: false, chatVisible: false))
        XCTAssertFalse(SpokenMessageController.showsPill(active: false, chatVisible: true))
    }

    func testAFailureGoesToTheChatWhileItIsOpenAndToThePetOtherwise() {
        XCTAssertTrue(SpokenMessageController.failsInChat(chatVisible: true))
        XCTAssertFalse(SpokenMessageController.failsInChat(chatVisible: false))
    }
}
