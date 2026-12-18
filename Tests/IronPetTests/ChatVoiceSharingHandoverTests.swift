import XCTest
@testable import IronPet

@MainActor
final class ChatVoiceSharingHandoverTests: XCTestCase {
    private func make(speaking: Bool) -> (ChatVoiceSharing, () -> Int) {
        var cuts = 0
        let sharing = ChatVoiceSharing()
        sharing.link.isSpeaking = { speaking }
        sharing.link.cutMessage = { cuts += 1 }
        return (sharing, { cuts })
    }

    func testWordsOverTheMainAssistantsReadingCutItOnce() {
        let (sharing, cuts) = make(speaking: true)
        XCTAssertTrue(sharing.userWordsHeard(isEcho: false))
        XCTAssertEqual(cuts(), 1)
    }

    func testTheAssistantsOwnVoiceThroughTheMicrophoneDoesNotCutIt() {
        let (sharing, cuts) = make(speaking: true)
        XCTAssertFalse(sharing.userWordsHeard(isEcho: true))
        XCTAssertEqual(cuts(), 0)
    }

    func testNothingIsCutWhenTheMainAssistantIsNotSpeaking() {
        let (sharing, cuts) = make(speaking: false)
        XCTAssertFalse(sharing.userWordsHeard(isEcho: false))
        XCTAssertEqual(cuts(), 0)
    }
}
