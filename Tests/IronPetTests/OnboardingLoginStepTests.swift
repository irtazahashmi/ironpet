import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class OnboardingLoginStepTests: XCTestCase {
    private final class FakeLoginItem: LoginItemService {
        var isEnabled = false
        var calls: [Bool] = []
        var failure: Error?
        func register() throws {
            if let failure { throw failure }
            calls.append(true)
            isEnabled = true
        }
        func unregister() throws {
            calls.append(false)
            isEnabled = false
        }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { "Operation not permitted" }
    }

    private let fake = FakeLoginItem()
    private var opened: [URL] = []

    private func makeModel() -> LoginStepModel {
        LoginStepModel(service: fake, openURL: { [unowned self] in opened.append($0) })
    }

    // S1
    func testContinueWithTheDefaultRegistersTheLoginItem() {
        let model = makeModel()
        XCTAssertTrue(model.enabled)
        XCTAssertTrue(model.confirm())
        XCTAssertEqual(fake.calls, [true])
        XCTAssertTrue(fake.isEnabled, "Settings reads this same state")
        XCTAssertEqual(model.answer, "On")
    }

    // S2
    func testContinueWithTheSwitchOffRegistersNothing() {
        let model = makeModel()
        model.enabled = false
        XCTAssertTrue(model.confirm())
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(model.answer, "Off")
    }

    func testSwitchingOffAfterAnEarlierContinueUnregistersTheLoginItem() {
        let model = makeModel()
        XCTAssertTrue(model.confirm())
        model.enabled = false
        XCTAssertTrue(model.confirm())
        XCTAssertEqual(fake.calls, [true, false])
        XCTAssertFalse(fake.isEnabled)
    }

    // S3
    func testARefusedRegistrationShowsTheErrorAndTheLoginItemsSettingsButton() {
        fake.failure = Refused()
        let model = makeModel()
        XCTAssertFalse(model.confirm())
        XCTAssertEqual(model.error, "macOS did not allow it: Operation not permitted")
        model.openLoginItemsSettings()
        XCTAssertEqual(opened.map(\.absoluteString), ["x-apple.systempreferences:com.apple.LoginItems-Settings.extension"])
    }

    func testAfterARefusalContinueAgainMovesOnAndTheAnswerSaysOff() {
        fake.failure = Refused()
        let model = makeModel()
        XCTAssertFalse(model.confirm())
        XCTAssertTrue(model.confirm())
        XCTAssertTrue(model.enabled, "the switch stays as chosen")
        XCTAssertEqual(model.answer, "Off, macOS did not allow it")
    }

    func testChangingTheSwitchClearsTheError() {
        fake.failure = Refused()
        let model = makeModel()
        _ = model.confirm()
        model.enabled = false
        XCTAssertNil(model.error)
    }
}
