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

    func testThePlanFollowsTheReferenceTiming() {
        let plan = DesktopMouse.dragPlan(from: start, to: end)
        XCTAssertEqual(plan.map(\.event.phase), [.move, .down] + Array(repeating: .drag, count: 12) + [.up])
        XCTAssertEqual(plan[0].pause, 0.03, accuracy: 1e-9)
        XCTAssertEqual(plan[1].pause, 0.08, accuracy: 1e-9)
        let held = plan[2...13].reduce(0) { $0 + $1.pause }
        XCTAssertEqual(held, 12 * 0.015 + 0.06, accuracy: 1e-9)
        XCTAssertEqual(plan[0].event.point, start)
        XCTAssertEqual(plan[1].event.point, start)
        XCTAssertEqual(plan[13].event.point, end)
        XCTAssertEqual(plan.last?.event.point, end)
        XCTAssertEqual(plan[7].event.point.x, start.x + (end.x - start.x) * 6 / 12, accuracy: 1e-9)
    }

    func testADragPlaysEveryEventThenPutsThePointerBack() {
        let pointer = FakePointer()
        let outcome = DesktopDragRunner.run(DesktopMouse.dragPlan(from: start, to: end), driver: pointer, beforeDown: { true }, shouldContinue: { true }).outcome
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(pointer.log, ["move", "down"] + Array(repeating: "drag", count: 12) + ["up", "warp 5.0,6.0"])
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
