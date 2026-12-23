import IronPetKit
import XCTest
@testable import IronPetRemote

/// Only a message that starts as this phone's pending copy makes the list jump to the end. The Mac's echo of it does not.
@MainActor
final class ChatSentDecisionTests: XCTestCase {
    private func item(_ id: String, origin: String = "ios") -> RemoteChatItem {
        RemoteChatItem(id: id, kind: "user", date: Date(), origin: origin, text: "hi")
    }

    func testANewPendingMessageIsTheReaderSending() {
        let pending = OutgoingMessage.itemID(UUID())
        XCTAssertTrue(ChatModel.readerSent(previousLastID: "m1", last: item(pending)))
        XCTAssertTrue(ChatModel.readerSent(previousLastID: nil, last: item(pending)))
    }

    func testTheMacsEchoReplacingThePendingCopyIsNotTheReaderSending() {
        let pending = OutgoingMessage.itemID(UUID())
        XCTAssertFalse(ChatModel.readerSent(previousLastID: pending, last: item("m2")))
        XCTAssertFalse(ChatModel.readerSent(previousLastID: "m1", last: item("m2")), "an echo that arrives as a new Mac id")
    }

    func testAMessageFromTheMacOrAnAutomationIsNotTheReaderSending() {
        XCTAssertFalse(ChatModel.readerSent(previousLastID: "m1", last: item("m2", origin: "ios")))
        XCTAssertFalse(ChatModel.readerSent(previousLastID: "m1", last: item("m3", origin: "automation")))
    }

    func testTheSamePendingMessageStreamingOrNothingAtAllIsNotNew() {
        let pending = OutgoingMessage.itemID(UUID())
        XCTAssertFalse(ChatModel.readerSent(previousLastID: pending, last: item(pending)))
        XCTAssertFalse(ChatModel.readerSent(previousLastID: "m1", last: nil))
    }
}
