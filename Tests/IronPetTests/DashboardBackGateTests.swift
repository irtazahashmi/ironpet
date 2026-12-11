import XCTest
@testable import IronPet

/// When a back input on the dashboard page runs the script's `back(cx)`.
final class DashboardBackGateTests: XCTestCase {
    private let inputs: [DashboardBackGate.Input] = [.chevron, .commandBracket, .mouseButton(3)]

    func testNothingFiresAndNoChevronShowsWhileTheScriptCannotGoBack() {
        let gate = DashboardBackGate(canGoBack: false)
        XCTAssertFalse(gate.showsChevron)
        for input in inputs { XCTAssertFalse(gate.fires(for: input), "\(input)") }
    }

    func testEveryInputFiresAndTheChevronShowsWhileTheScriptCanGoBack() {
        let gate = DashboardBackGate(canGoBack: true)
        XCTAssertTrue(gate.showsChevron)
        for input in inputs { XCTAssertTrue(gate.fires(for: input), "\(input)") }
    }

    func testOnlyMouseButtonFourIsTheBackButton() {
        let gate = DashboardBackGate(canGoBack: true)
        for number in [0, 1, 2, 4, 5] { XCTAssertFalse(gate.fires(for: .mouseButton(number)), "button \(number)") }
        XCTAssertEqual(DashboardBackGate.mouseBackButtonNumber, 3, "AppKit numbers the fourth button 3")
    }

    func testTheMouseButtonIsIgnoredWhenThePageIsNotTheActiveOne() {
        let gate = DashboardBackGate(canGoBack: true, isActivePage: false)
        XCTAssertFalse(gate.fires(for: .mouseButton(3)))
    }
}
