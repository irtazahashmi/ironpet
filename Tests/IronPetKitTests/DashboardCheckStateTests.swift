import XCTest
@testable import IronPetKit

/// The optimistic state of a list item's check circle: filled from the tap until the item changes or 5 s pass.
final class DashboardCheckStateTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testATapSendsTheActionAndFillsTheCircle() {
        var state = DashboardCheckState()
        XCTAssertFalse(state.filled(checked: false, now: start))
        XCTAssertEqual(state.tap(checked: false, action: "k1", now: start), "k1")
        XCTAssertTrue(state.filled(checked: false, now: start.addingTimeInterval(1)))
    }

    func testASecondTapWhileFilledSendsNothing() {
        var state = DashboardCheckState()
        _ = state.tap(checked: false, action: "k1", now: start)
        XCTAssertNil(state.tap(checked: false, action: "k1", now: start.addingTimeInterval(2)))
    }

    func testTheCircleEmptiesAfterFiveSecondsAndTapsAgain() {
        var state = DashboardCheckState()
        _ = state.tap(checked: false, action: "k1", now: start)
        XCTAssertTrue(state.filled(checked: false, now: start.addingTimeInterval(4.9)))
        XCTAssertFalse(state.filled(checked: false, now: start.addingTimeInterval(5)))
        XCTAssertEqual(state.tap(checked: false, action: "k1", now: start.addingTimeInterval(6)), "k1")
    }

    func testAChangedItemClearsTheFilledState() {
        var state = DashboardCheckState()
        _ = state.tap(checked: false, action: "k1", now: start)
        state.reset()
        XCTAssertFalse(state.filled(checked: false, now: start.addingTimeInterval(1)), "the next row that takes this index is not filled")
    }

    func testACheckedCircleIsFilledAndIgnoresTaps() {
        var state = DashboardCheckState()
        XCTAssertTrue(state.filled(checked: true, now: start))
        XCTAssertNil(state.tap(checked: true, action: "k1", now: start))
    }

    func testACheckWithoutAHandlerSendsNothingAndStaysEmpty() {
        var state = DashboardCheckState()
        XCTAssertNil(state.tap(checked: false, action: nil, now: start))
        XCTAssertFalse(state.filled(checked: false, now: start))
    }
}
