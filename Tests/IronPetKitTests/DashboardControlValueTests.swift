import XCTest
@testable import IronPetKit

final class DashboardControlValueTests: XCTestCase {
    func testANumberIsFormattedWithoutATrailingZero() {
        XCTAssertEqual(DashboardControlValue.format(3), "3")
        XCTAssertEqual(DashboardControlValue.format(-2), "-2")
        XCTAssertEqual(DashboardControlValue.format(42.5), "42.5")
    }

    // S3
    func testAStepperAtItsMaximumSendsNothingOnPlus() {
        XCTAssertNil(DashboardControlValue.stepped(3, direction: 1, min: 0, max: 3, step: 1))
        XCTAssertNil(DashboardControlValue.stepped(0, direction: -1, min: 0, max: 3, step: 1))
        XCTAssertEqual(DashboardControlValue.stepped(2, direction: 1, min: 0, max: 3, step: 1), 3)
    }

    func testAStepOverTheLimitLandsOnTheLimit() {
        XCTAssertEqual(DashboardControlValue.stepped(2, direction: 1, min: 0, max: 3, step: 2), 3)
    }

    func testAStepperWithoutLimitsKeepsGoing() {
        XCTAssertEqual(DashboardControlValue.stepped(-5, direction: -1, min: nil, max: nil, step: nil), -6)
    }

    func testStepsOfAFractionDoNotDrift() {
        XCTAssertEqual(DashboardControlValue.stepped(0.2, direction: 1, min: nil, max: nil, step: 0.1), 0.3)
    }

    // S4
    func testADateRoundTripsAsIso() throws {
        let date = try XCTUnwrap(DashboardControlValue.date("2026-12-24"))
        XCTAssertEqual(DashboardControlValue.iso(date), "2026-12-24")
        XCTAssertNil(DashboardControlValue.date("tomorrow"))
        XCTAssertNil(DashboardControlValue.date(nil))
    }

    func testANodeWithoutTheNewKeysStillDecodes() throws {
        let node = try JSONDecoder().decode(DashboardNode.self, from: Data(#"{"type":"stepper","value":"1"}"#.utf8))
        XCTAssertNil(node.min); XCTAssertNil(node.options)
    }
}
