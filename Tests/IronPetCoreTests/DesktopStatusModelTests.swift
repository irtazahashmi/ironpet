import XCTest
@testable import IronPetCore

/// The label comes from the state that draws the ring, so no event order can leave the ring without it (S290).
final class DesktopStatusModelTests: XCTestCase {
    private func call(_ name: String) -> DesktopToolCall { DesktopToolCall(id: "c1", name: name) }

    func testTurningTheModeOnGivesListeningInTheFirstModel() {
        // The first model after mode on: the ring shows, nothing ran, no event has set a text yet.
        let text = DesktopStatusModel.make(look: .listening, step: nil, modeOn: true, setting: true)
        XCTAssertEqual(text, "Listening")
    }

    func testARingThatWasAlreadyOnBeforeTheModeTurnedOnStillGetsTheLabel() {
        // The old rule needed the ring's first frame to coincide with the mode. The model has no such memory.
        XCTAssertEqual(DesktopStatusModel.make(look: .hearing, step: .listening, modeOn: true, setting: true), "Listening")
    }

    func testEveryLookThatShowsHasANonEmptyLabelWhileTheModeIsOn() {
        for look in DesktopAvatarLook.allCases where look != .off {
            let text = DesktopStatusModel.make(look: look, step: nil, modeOn: true, setting: true)
            XCTAssertFalse((text ?? "").isEmpty, "\(look) shows and has no label")
        }
    }

    func testTheLabelIsNilOnlyWhenTheSettingOrTheModeIsOff() {
        XCTAssertNil(DesktopStatusModel.make(look: .listening, step: nil, modeOn: true, setting: false))
        XCTAssertNil(DesktopStatusModel.make(look: .listening, step: nil, modeOn: false, setting: true))
        XCTAssertNil(DesktopStatusModel.make(look: .off, step: nil, modeOn: true, setting: true), "the helper is inside the pet")
    }

    func testAStepTextWinsOverTheLook() {
        XCTAssertEqual(DesktopStatusModel.make(look: .thinking, step: .thinking, modeOn: true, setting: true), "Thinking")
        XCTAssertEqual(DesktopStatusModel.make(look: .gotIt, step: .checking, modeOn: true, setting: true), "Checking")
        XCTAssertEqual(DesktopStatusModel.make(look: .done, step: .ended(.done(.done), check: .passed), modeOn: true, setting: true), "Done")
    }

    func testADoneCallFallsBackToTheLooksWord() {
        let step = DesktopStatusState.acting(call("done"), label: "", secure: false)
        XCTAssertEqual(DesktopStatusModel.make(look: .done, step: step, modeOn: true, setting: true), "Done")
    }

    func testTheListeningStepAtRestAndTheLookGiveTheSameWords() {
        XCTAssertEqual(DesktopStatusModel.make(look: .listening, step: .listening, modeOn: true, setting: true),
                       DesktopStatusModel.make(look: .listening, step: nil, modeOn: true, setting: true))
    }
}
