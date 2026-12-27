import XCTest
@testable import IronPetKit

final class DashboardSwipeDirectionTests: XCTestCase {
    func testAHorizontalMovementBelongsToTheSwipe() {
        XCTAssertTrue(DashboardSwipeDirection.isHorizontal(-30, 2))
        XCTAssertTrue(DashboardSwipeDirection.isHorizontal(30, -2))
    }

    func testAVerticalMovementBelongsToTheScrollView() {
        XCTAssertFalse(DashboardSwipeDirection.isHorizontal(2, -30))
        XCTAssertFalse(DashboardSwipeDirection.isHorizontal(0, 30))
    }

    func testADiagonalMovementFollowsTheLongerSide() {
        XCTAssertTrue(DashboardSwipeDirection.isHorizontal(-20, 15))
        XCTAssertFalse(DashboardSwipeDirection.isHorizontal(-15, 20))
        XCTAssertFalse(DashboardSwipeDirection.isHorizontal(20, 20))
    }
}
