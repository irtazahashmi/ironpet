import IronPetKit
import XCTest

final class ComposerActionTests: XCTestCase {
    private func action(canSend: Bool = false, running: Bool = false, voice: Bool = true, on: Bool = false, idle: Bool = true) -> ComposerAction {
        ComposerAction.current(canSend: canSend, running: running, voiceAvailable: voice, voiceModeOn: on, voiceIdle: idle)
    }

    func testEmptyComposerOffersVoiceMode() {
        XCTAssertEqual(action(), .startVoiceMode)
    }

    func testTextOrAttachmentMakesTheButtonSend() {
        XCTAssertEqual(action(canSend: true), .send)
        XCTAssertEqual(action(canSend: true, running: true), .send)
    }

    func testARunningTurnWithNothingTypedShowsStop() {
        XCTAssertEqual(action(running: true), .stop)
    }

    func testVoiceModeRunningShowsEndAndCannotStartASecondSession() {
        XCTAssertEqual(action(on: true, idle: false), .endVoiceMode)
        XCTAssertEqual(action(on: true, idle: true), .endVoiceMode)
    }

    func testVoiceModeWithARunningTurnKeepsStopAndEndVoiceModeReachable() {
        XCTAssertEqual(action(running: true, on: true, idle: true), .stopAndEndVoiceMode)
    }

    func testARecordingOrUploadThatIsNotVoiceModeDisablesTheButton() {
        XCTAssertEqual(action(idle: false), .voiceModeBusy)
    }

    func testWithoutAVoiceModelTheButtonIsADisabledSend() {
        XCTAssertEqual(action(voice: false), .sendDisabled)
    }
}
