import XCTest
@testable import IronPetCore

final class DesktopDragTests: XCTestCase {
    private final class FakePointer: DesktopPointerDriver {
        var home: DesktopPoint? = DesktopPoint(x: 5, y: 6)
        var log: [String] = []
        var events: [DesktopMouseEvent] = []
        var failOn: Int?
        var onPost: ((DesktopMouseEvent) -> Void)?
        func location() -> DesktopPoint? { home }
        func post(_ event: DesktopMouseEvent) -> Bool {
            if let failOn, events.count == failOn { self.failOn = nil; return false }
            events.append(event)
            log.append(event.phase.rawValue)
            onPost?(event)
            return true
        }
        func scroll(_ event: DesktopScrollEvent) -> Bool { true }
        func warp(to point: DesktopPoint) { log.append("warp \(point.x),\(point.y)") }
        func pause(_ seconds: TimeInterval) {}
        func display(at point: DesktopPoint) -> DesktopDisplay? { nil }
    }

    private let start = DesktopPoint(x: 100, y: 200)
    private let end = DesktopPoint(x: 300, y: 260)

    /// S532: the default straight drag is Freefall's: a press, 50 ms, a few points over at most 150 ms, 50 ms, the release.
    func testTheDefaultDragIsUnder250MsFromDownToUp() {
        let short = DesktopMouse.dragPlan(from: start, to: DesktopPoint(x: start.x + 20, y: start.y))
        XCTAssertEqual(short.map(\.event.phase), [.move, .down] + Array(repeating: .drag, count: 8) + [.up], "8 points for a 20 point drag")
        XCTAssertEqual(short[1].pause, 0.05, accuracy: 1e-9)
        XCTAssertEqual(short[2].pause, 0.012, accuracy: 1e-9)
        XCTAssertEqual(short[9].pause, 0.05, accuracy: 1e-9, "the last point is held 50 ms")
        let long = DesktopMouse.dragPlan(from: start, to: DesktopPoint(x: start.x + 600, y: start.y))
        XCTAssertEqual(long.filter { $0.event.phase == .drag }.count, 37)
        XCTAssertEqual(long[2].pause, 0.150 / 37, accuracy: 1e-6, "about 4.05 ms apart")
        let downToUp = long.dropFirst().reduce(0) { $0 + $1.pause }
        XCTAssertLessThan(downToUp, 0.25)
        XCTAssertEqual(long.map(\.event.phase).first, .move, "no hover: nothing waits between the move and the press")
        XCTAssertEqual(long[0].pause, 0)
        XCTAssertEqual(long.last?.event.point, DesktopPoint(x: start.x + 600, y: start.y))
    }

    /// S455 (replaced by S532): every drag event carries the step from the previous point, and the steps add up to the whole distance.
    func testEveryDragEventCarriesItsDeltaAndTheStepsAddUp() {
        let plan = DesktopMouse.dragPlan(from: start, to: end)
        let drags = plan.filter { $0.event.phase == .drag }
        XCTAssertEqual(drags.count, 37)
        XCTAssertEqual(plan.last?.event.point, end)
        XCTAssertEqual(drags.last?.event.point, end)
        var previous = start
        var sumX = 0.0, sumY = 0.0
        for step in drags {
            XCTAssertEqual(step.event.deltaX, step.event.point.x - previous.x, accuracy: 1e-9)
            XCTAssertEqual(step.event.deltaY, step.event.point.y - previous.y, accuracy: 1e-9)
            XCTAssertTrue(step.event.deltaX != 0 || step.event.deltaY != 0)
            sumX += step.event.deltaX
            sumY += step.event.deltaY
            previous = step.event.point
        }
        XCTAssertEqual(sumX, end.x - start.x, accuracy: 1e-9)
        XCTAssertEqual(sumY, end.y - start.y, accuracy: 1e-9)
    }

    func testADragShorterThanTheMinimumStillHasEightPointsAndEndsAtTheEnd() {
        let plan = DesktopMouse.dragPlan(from: start, to: DesktopPoint(x: start.x + 3, y: start.y))
        XCTAssertEqual(plan.filter { $0.event.phase == .drag }.count, 8)
        XCTAssertEqual(plan.last?.event.point, DesktopPoint(x: start.x + 3, y: start.y))
    }

    /// S534: the user's points are joined every 4 points, 8 ms apart, with only the 50 ms holds.
    func testAFreehandPathIsJoinedEvery4PointsAnd8MsApart() {
        let route = (0...200).map { DesktopPoint(x: 100 + Double($0) * 4, y: 200) }
        let plan = DesktopMouse.dragPlan(path: route)
        let drags = plan.filter { $0.event.phase == .drag }
        XCTAssertEqual(drags.count, 200, "one joined point per 4 point segment")
        XCTAssertEqual(plan[1].pause, 0.05, accuracy: 1e-9)
        XCTAssertEqual(drags.dropLast().allSatisfy { abs($0.pause - 0.008) < 1e-9 }, true)
        XCTAssertEqual(drags.last?.pause ?? 0, 0.05, accuracy: 1e-9)
        let total = plan.reduce(0) { $0 + $1.pause }
        XCTAssertEqual(total, 1.6 + 0.1, accuracy: 0.1, "about 1.6 s of moves")
        XCTAssertEqual(plan.last?.event.point, route.last)
        // Every point of the route is passed through, in order, with no smoothing.
        let seen = Set(drags.map { $0.event.point.x })
        for point in route.dropFirst() { XCTAssertTrue(seen.contains(point.x), "\(point)") }
    }

    func testAPathLongerThan400PointsAfterJoiningIsSpreadToFourHundred() {
        let route = [DesktopPoint(x: 0, y: 0), DesktopPoint(x: 4000, y: 0)]
        let plan = DesktopMouse.dragPlan(path: route)
        XCTAssertEqual(plan.filter { $0.event.phase == .drag }.count, 400)
        XCTAssertEqual(plan.last?.event.point, DesktopPoint(x: 4000, y: 0))
        XCTAssertEqual(plan.dropFirst().reduce(0) { $0 + $1.pause }, 399 * 0.008 + 0.1, accuracy: 0.01)
    }

    /// S458
    func testAClickHoldsTheButton60MsAndADoubleClickWaits120MsBetweenPairs() {
        let single = DesktopMouse.clickSteps(button: .left, count: 1, flags: [], at: start)
        XCTAssertEqual(single.map(\.event.phase), [.move, .down, .up])
        XCTAssertEqual(single[1].pause, 0.06, accuracy: 1e-9, "between down and up")
        let double = DesktopMouse.clickSteps(button: .left, count: 2, flags: [], at: start)
        XCTAssertEqual(double.map(\.event.phase), [.move, .down, .up, .down, .up])
        XCTAssertEqual(double.map(\.event.clickState), [0, 1, 1, 2, 2])
        XCTAssertEqual(double[2].pause, 0.12, accuracy: 1e-9, "between the two pairs, under the system double-click interval")
        XCTAssertEqual(double[3].pause, 0.06, accuracy: 1e-9)
    }

    func testADragPlaysEveryEventThenPutsThePointerBack() {
        let pointer = FakePointer()
        let outcome = DesktopDragRunner.run(DesktopMouse.dragPlan(from: start, to: end), driver: pointer, beforeDown: { true }, shouldContinue: { true }).outcome
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(pointer.log, ["move", "down"] + Array(repeating: "drag", count: 37) + ["up", "warp 5.0,6.0"])
    }

    func testARefusalBeforeTheButtonGoesDownSendsNoButton() {
        let pointer = FakePointer()
        let outcome = DesktopDragRunner.run(DesktopMouse.dragPlan(from: start, to: end), driver: pointer, beforeDown: { false }, shouldContinue: { true }).outcome
        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(pointer.log, ["move", "warp 5.0,6.0"], "the pointer moved to the start and went back, and no button was pressed")
    }

    func testAFailurePartwayLetsTheButtonGo() {
        let pointer = FakePointer()
        pointer.failOn = 6
        let outcome = DesktopDragRunner.run(DesktopMouse.dragPlan(from: start, to: end), driver: pointer, beforeDown: { true }, shouldContinue: { true }).outcome
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(pointer.events.filter { $0.phase == .down }.count, 1)
        XCTAssertEqual(pointer.events.last?.phase, .up, "the button is let go where the pointer was")
        XCTAssertEqual(pointer.log.last, "warp 5.0,6.0")
    }

    func testAStopPartwayLetsTheButtonGo() {
        let pointer = FakePointer()
        var drags = 0
        pointer.onPost = { if $0.phase == .drag { drags += 1 } }
        let outcome = DesktopDragRunner.run(DesktopMouse.dragPlan(from: start, to: end), driver: pointer, beforeDown: { true }, shouldContinue: { drags < 4 }).outcome
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(pointer.events.filter { $0.phase == .drag }.count, 4)
        XCTAssertEqual(pointer.events.last?.phase, .up)
        XCTAssertEqual(pointer.log.last, "warp 5.0,6.0")
    }

    // MARK: Screenshot pixels

    func testAPixelOfARetinaWindowShotMapsToTheWindowPoint() throws {
        // A 1280 x 524 point window, picture taken at scale 2 and shrunk to a long edge of 1600.
        let map = try XCTUnwrap(DesktopShotMap(pixelWidth: 1600, pixelHeight: 655, window: DesktopRect(x: 100, y: 80, width: 1280, height: 524)))
        XCTAssertEqual(map.screenPoint(x: 800, y: 327.5).x, 100 + 640, accuracy: 1e-9)
        XCTAssertEqual(map.screenPoint(x: 800, y: 327.5).y, 80 + 262, accuracy: 1e-9)
        XCTAssertEqual(map.windowPoint(x: 1600, y: 655).x, 1280, accuracy: 1e-9)
    }

    func testAChromeWindowOnASecondDisplayKeepsItsOffsetAndTheTitleBar() throws {
        // The frame of a Chrome window on a display to the right: its origin is the display's, and its height includes the tabs and toolbar.
        let frame = DesktopRect(x: 1512, y: -300, width: 1600, height: 655)
        let map = try XCTUnwrap(DesktopShotMap(pixelWidth: 1600, pixelHeight: 655, window: frame))
        XCTAssertEqual(map.screenPoint(x: 100, y: 0), DesktopPoint(x: 1612, y: -300), "the top row of the picture is the top of the title bar")
        XCTAssertEqual(map.screenPoint(x: 645, y: 200).x, 1512 + 645, accuracy: 1e-9)
        XCTAssertEqual(map.screenPoint(x: 645, y: 200).y, -100, accuracy: 1e-9)
        let left = try XCTUnwrap(DesktopShotMap(pixelWidth: 800, pixelHeight: 600, window: DesktopRect(x: -1000, y: 50, width: 400, height: 300)))
        XCTAssertEqual(left.screenPoint(x: 400, y: 300), DesktopPoint(x: -800, y: 200), "a display left of the main one has negative x")
    }

    func testAPictureWithOtherProportionsThanTheWindowCannotBeMapped() {
        XCTAssertNil(DesktopShotMap(pixelWidth: 1600, pixelHeight: 655, window: DesktopRect(x: 0, y: 0, width: 1600, height: 800)))
    }
}
