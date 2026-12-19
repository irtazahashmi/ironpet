import XCTest
@testable import IronPetCore

/// Part AR: the drag gesture and who may start it (S427, S428).
final class DesktopFlameDragTests: XCTestCase {
    private let start = DesktopPoint(x: 500, y: 300)

    func testUnderFourPointsBeforeTheMouseUpIsAClickAndMovesNothing() {
        var drag = DesktopFlameDrag(pointer: start, flame: DesktopPoint(x: 480, y: 290), onClose: false)
        XCTAssertNil(drag.move(to: DesktopPoint(x: 502, y: 301)))
        XCTAssertNil(drag.move(to: DesktopPoint(x: 503.9, y: 300)))
        XCTAssertEqual(drag.end(), .click)
    }

    func testFourPointsOrMoreIsADragAndTheMouseUpEndsItWhereTheFlameIs() {
        var drag = DesktopFlameDrag(pointer: start, flame: DesktopPoint(x: 480, y: 290), onClose: false)
        XCTAssertNil(drag.move(to: DesktopPoint(x: 502, y: 300)))
        XCTAssertEqual(drag.move(to: DesktopPoint(x: 504, y: 300)), DesktopPoint(x: 484, y: 290))
        XCTAssertEqual(drag.move(to: DesktopPoint(x: 600, y: 350)), DesktopPoint(x: 580, y: 340))
        XCTAssertEqual(drag.end(), .drag(DesktopPoint(x: 580, y: 340)))
    }

    func testTheFlameKeepsFollowingAfterAMoveBackUnderTheThreshold() {
        var drag = DesktopFlameDrag(pointer: start, flame: DesktopPoint(x: 480, y: 290), onClose: false)
        _ = drag.move(to: DesktopPoint(x: 520, y: 300))
        XCTAssertEqual(drag.move(to: DesktopPoint(x: 501, y: 300)), DesktopPoint(x: 481, y: 290), "once a drag, always a drag")
        XCTAssertEqual(drag.end(), .drag(DesktopPoint(x: 481, y: 290)))
    }

    func testAMouseDownOnTheXIsNeverADrag() {
        var drag = DesktopFlameDrag(pointer: start, flame: DesktopPoint(x: 480, y: 290), onClose: true)
        XCTAssertNil(drag.move(to: DesktopPoint(x: 700, y: 500)))
        XCTAssertEqual(drag.end(), .click)
    }

    func testTheFlameCanBeDraggedOnlyWhenItRestsOrStayedAndNoTaskRuns() {
        let p = DesktopPoint(x: 1, y: 1)
        var flame = DesktopFlamePosition()
        XCTAssertFalse(flame.canDrag(taskRunning: false), "hidden")
        flame.show(rest: p)
        XCTAssertTrue(flame.canDrag(taskRunning: false))
        XCTAssertFalse(flame.canDrag(taskRunning: true), "a running task moves the flame to its targets")
        flame.fly(to: DesktopPoint(x: 50, y: 50))
        XCTAssertFalse(flame.canDrag(taskRunning: false), "flying")
        flame.arrived()
        XCTAssertFalse(flame.canDrag(taskRunning: false), "at a target")
        flame.finished()
        XCTAssertTrue(flame.canDrag(taskRunning: false), "the end bubble shows: allowed")
        XCTAssertFalse(flame.canDrag(taskRunning: true))
    }
}
