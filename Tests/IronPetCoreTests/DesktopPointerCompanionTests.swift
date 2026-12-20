import XCTest
@testable import IronPetCore

/// The flame beside the pointer (S127).
@MainActor
final class DesktopPointerCompanionTests: XCTestCase {
    private let main = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
    private let second = DesktopRect(x: -1920, y: -300, width: 1920, height: 1080)

    private func anchor(_ x: Double, _ y: Double, current: DesktopHelperSide? = nil, displays: [DesktopRect]? = nil) -> DesktopPointerCompanion.Anchor {
        DesktopPointerCompanion.anchor(pointer: DesktopPoint(x: x, y: y), displays: displays ?? [main], current: current)
    }

    func testThePointerLeftOfTheMiddleGetsTheFlameOnItsRight() async {
        let result = anchor(300, 400)
        XCTAssertEqual(result.side, .right)
        XCTAssertEqual(result.point, DesktopPoint(x: 328, y: 420))
    }

    func testThePointerRightOfTheMiddleGetsTheFlameOnItsLeft() async {
        let result = anchor(1200, 400)
        XCTAssertEqual(result.side, .left)
        XCTAssertEqual(result.point, DesktopPoint(x: 1172, y: 420))
    }

    func testTheFlameStaysInsideTheDisplayByTheInset() async {
        let corner = anchor(1430, 890)
        XCTAssertLessThanOrEqual(corner.point.x, 1440 - DesktopPointerCompanion.inset)
        XCTAssertLessThanOrEqual(corner.point.y, 900 - DesktopPointerCompanion.inset)
        let origin = anchor(2, 3)
        XCTAssertGreaterThanOrEqual(origin.point.x, DesktopPointerCompanion.inset)
        XCTAssertGreaterThanOrEqual(origin.point.y, DesktopPointerCompanion.inset)
    }

    func testTheFlameIsNeverCloserThanTheMinimumDistance() async {
        for (x, y) in [(2.0, 3.0), (1430.0, 890.0), (720.0, 450.0), (30.0, 880.0), (1420.0, 10.0), (300.0, 400.0)] {
            let result = anchor(x, y)
            let distance = ((result.point.x - x) * (result.point.x - x) + (result.point.y - y) * (result.point.y - y)).squareRoot()
            XCTAssertGreaterThanOrEqual(distance, DesktopPointerCompanion.minDistance, "pointer \(x), \(y)")
        }
    }

    func testASecondDisplayUsesItsOwnMiddle() async {
        let displays = [main, second]
        XCTAssertEqual(anchor(-1500, 100, displays: displays).side, .right, "left of that display's middle at -960")
        XCTAssertEqual(anchor(-300, 100, displays: displays).side, .left)
        let inside = anchor(-1500, 100, displays: displays).point
        XCTAssertTrue(second.contains(inside))
    }

    func testAPointerOutsideEveryDisplayUsesTheNearestOne() async {
        let result = anchor(1500, 400, displays: [main, second])
        XCTAssertEqual(result.side, .left, "nearest is the main display, and the pointer is past its middle")
    }

    func testTheSideHoldsWhileThePointerCrossesTheMiddleByLessThanTheHysteresis() async {
        XCTAssertEqual(anchor(730, 400, current: .right).side, .right)
        XCTAssertEqual(anchor(710, 400, current: .left).side, .left)
        XCTAssertEqual(anchor(730 + 30, 400, current: .right).side, .left, "past the hysteresis it flips")
        XCTAssertEqual(anchor(690, 400, current: .left).side, .right)
    }

    func testOnlyThePointerToolsFollowThePointer() async {
        for name in ["click", "click_at", "hover", "scroll", "drag"] { XCTAssertTrue(DesktopPointerCompanion.movesPointer(name), name) }
        for name in ["press", "set_value", "key", "screenshot", "wait"] { XCTAssertFalse(DesktopPointerCompanion.movesPointer(name), name) }
    }
}
