import XCTest
@testable import IronPet

@MainActor
final class DesktopPointerAreaTests: XCTestCase {
    // S23
    func testItReportsOnlyTheMovesThatChangeSide() {
        var pointer = CGPoint(x: 0, y: 0)
        var area: CGRect? = CGRect(x: 100, y: 100, width: 50, height: 50)
        var changes: [Bool] = []
        let watcher = DesktopPointerArea(area: { area }, location: { pointer }, onChange: { changes.append($0) })
        watcher.start()
        XCTAssertEqual(changes, [], "the pointer starts outside")
        pointer = CGPoint(x: 10, y: 10)
        watcher.update()
        XCTAssertEqual(changes, [], "a move that stays outside")
        pointer = CGPoint(x: 120, y: 120)
        watcher.update()
        XCTAssertEqual(changes, [true])
        XCTAssertTrue(watcher.inside)
        pointer = CGPoint(x: 130, y: 140)
        watcher.update()
        XCTAssertEqual(changes, [true], "a move that stays inside")
        pointer = CGPoint(x: 200, y: 200)
        watcher.update()
        XCTAssertEqual(changes, [true, false])
        XCTAssertFalse(watcher.inside)
        watcher.stop()
        XCTAssertEqual(changes, [true, false], "stopping outside calls nothing")
    }

    func testNoAreaIsOutside() {
        var area: CGRect? = CGRect(x: 0, y: 0, width: 10, height: 10)
        var changes: [Bool] = []
        let watcher = DesktopPointerArea(area: { area }, location: { CGPoint(x: 5, y: 5) }, onChange: { changes.append($0) })
        watcher.start()
        XCTAssertEqual(changes, [true])
        area = nil
        watcher.update()
        XCTAssertEqual(changes, [true, false])
    }

    func testStopWhileInsideLeavesOnceAndUpdateWaitsForStart() {
        var changes: [Bool] = []
        let watcher = DesktopPointerArea(area: { CGRect(x: 0, y: 0, width: 10, height: 10) }, location: { CGPoint(x: 5, y: 5) }, onChange: { changes.append($0) })
        watcher.start()
        XCTAssertEqual(changes, [true])
        watcher.stop()
        XCTAssertEqual(changes, [true, false])
        watcher.update()
        XCTAssertEqual(changes, [true, false], "nothing happens until start runs again")
        watcher.start()
        XCTAssertEqual(changes, [true, false, true])
        watcher.stop()
    }
}
