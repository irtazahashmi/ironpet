import IronPetKit
import XCTest
@testable import IronPetRemote

final class ComposerActionTests: XCTestCase {
    private func action(canSend: Bool = false, running: Bool = false, voice: Bool = true, on: Bool = false, idle: Bool = true) -> ComposerAction {
        ComposerAction.current(canSend: canSend, running: running, voiceAvailable: voice, voiceModeOn: on, voiceIdle: idle)
    }

    @MainActor
    func testWhitespaceOnlyDraftIsNotSendable() {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!), token: "t")
        let events = SharedEventSource(EventConnection(client: client))
        let model = ChatModel(client: client, events: events, onUnauthorized: {})
        model.draft = "  \n "
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(action(canSend: model.canSend), .startVoiceMode)
    }
}
