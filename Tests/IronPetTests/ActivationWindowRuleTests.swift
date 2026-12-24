import XCTest
@testable import IronPet

final class ActivationWindowRuleTests: XCTestCase {
    private func decide(petShown: Bool = false, settled: Bool = true, shown: Bool = false,
                        minimised: Bool = false, modal: Bool = false) -> ActivationWindowRule.Action {
        ActivationWindowRule.decide(petShown: petShown, launchSettled: settled, coveringWindowShown: shown,
                                    coveringWindowMinimised: minimised, modalUp: modal)
    }

    func testHiddenPetWithNoWindowReopensTheWindow() {
        XCTAssertEqual(decide(), .reopenWindow)
    }

    func testShownPetOpensNothing() {
        XCTAssertEqual(decide(petShown: true), .nothing)
        XCTAssertEqual(decide(petShown: true, minimised: true), .nothing)
    }

    func testLaunchNotSettledOpensNothing() {
        XCTAssertEqual(decide(settled: false), .nothing)
        XCTAssertEqual(decide(settled: false, minimised: true), .nothing)
    }

    func testVisibleWindowOpensNothing() {
        XCTAssertEqual(decide(shown: true), .nothing)
        XCTAssertEqual(decide(shown: true, minimised: true), .nothing)
    }

    func testMinimisedWindowIsDeminiaturised() {
        XCTAssertEqual(decide(minimised: true), .deminiaturise)
    }

    func testModalOpensNothing() {
        XCTAssertEqual(decide(modal: true), .nothing)
        XCTAssertEqual(decide(minimised: true, modal: true), .nothing)
    }

    func testShouldOpenMatchesDecision() {
        XCTAssertTrue(ActivationWindowRule.shouldOpen(petShown: false, launchSettled: true, coveringWindowShown: false))
        XCTAssertFalse(ActivationWindowRule.shouldOpen(petShown: false, launchSettled: false, coveringWindowShown: false))
        XCTAssertFalse(ActivationWindowRule.shouldOpen(petShown: true, launchSettled: true, coveringWindowShown: false))
        XCTAssertFalse(ActivationWindowRule.shouldOpen(petShown: false, launchSettled: true, coveringWindowShown: true))
    }
}
