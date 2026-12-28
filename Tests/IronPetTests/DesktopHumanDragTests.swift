import AppKit
import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A canvas like Calendar's or Excalidraw's: it starts a drag after the pointer moved 4 pt from the press, with no minimum time with
/// the button down, and it samples the path, so it takes the drag only when no two points it gets are more than 8 pt apart.
private final class DragProbeView: NSView {
    var downAt: Date?
    var upAt: Date?
    var downPoint = NSPoint.zero
    var started = false
    /// Two points of the drag were more than 8 pt apart: the canvas draws nothing for a jump.
    var rejected = false
    var last: NSPoint?
    var endPoint: NSPoint?
    var points = 0
    var deltas: [(Double, Double)] = []
    var clickCounts: [Int] = []
    /// A mouseMoved came before the press.
    var movedBeforePress = false
    var moves = 0

    override func mouseDown(with event: NSEvent) {
        downAt = Date()
        downPoint = event.locationInWindow
        last = event.locationInWindow
        movedBeforePress = moves > 0
        clickCounts.append(event.clickCount)
    }

    override func mouseMoved(with event: NSEvent) { moves += 1 }

    override func mouseDragged(with event: NSEvent) {
        deltas.append((Double(event.deltaX), Double(event.deltaY)))
        let here = event.locationInWindow
        if let last, hypot(here.x - last.x, here.y - last.y) > 8 { rejected = true }
        last = here
        guard !rejected else { return }
        points += 1
        if hypot(here.x - downPoint.x, here.y - downPoint.y) > 4 { started = true }
        if started { endPoint = here }
    }

    override func mouseUp(with event: NSEvent) { upAt = Date() }
}

/// Feeds the live-built events to the view with the plan's real pauses. Nothing is posted to the system.
private final class ViewPointer: DesktopPointerDriver {
    let view: DragProbeView
    init(_ view: DragProbeView) { self.view = view }
    func location() -> DesktopPoint? { nil }
    func post(_ event: DesktopMouseEvent) -> Bool {
        guard let cg = LiveSystemPointer.cgEvent(for: event, source: nil), let ns = NSEvent(cgEvent: cg) else { return false }
        switch event.phase {
        case .down: view.mouseDown(with: ns)
        case .drag: view.mouseDragged(with: ns)
        case .up: view.mouseUp(with: ns)
        case .move: view.mouseMoved(with: ns)
        }
        return true
    }
    func scroll(_ event: DesktopScrollEvent) -> Bool { true }
    func warp(to point: DesktopPoint) {}
    func pause(_ seconds: TimeInterval) { if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } }
    func display(at point: DesktopPoint) -> DesktopDisplay? { nil }
}

@MainActor
final class DesktopHumanDragTests: XCTestCase {
    /// S457, S523, S535: a canvas that samples the path takes the default plan of a drag, with no minimum time with the button down.
    func testACanvasThatSamplesThePathSeesTheDefaultStraightDrag() {
        let view = DragProbeView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let report = DesktopDragRunner.run(DesktopMouse.dragPlan(from: DesktopPoint(x: 100, y: 100), to: DesktopPoint(x: 340, y: 160)),
                                           driver: ViewPointer(view), beforeDown: { true }, shouldContinue: { true })
        XCTAssertEqual(report.outcome, .done)
        XCTAssertFalse(view.rejected, "two points of the drag were more than 8 pt apart")
        XCTAssertTrue(view.started, "the view never saw a drag")
        XCTAssertNotNil(view.endPoint)
        XCTAssertTrue(view.deltas.contains { $0.0 != 0 || $0.1 != 0 }, "every drag event had a zero delta")
        XCTAssertNotNil(view.upAt)
    }

    /// S523: a long straight line is sampled by the canvas; today's 32 steps are too far apart for it.
    func testALongStraightDragStaysWithinTheSamplingOfACanvas() {
        let view = DragProbeView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        _ = DesktopDragRunner.run(DesktopMouse.dragPlan(from: DesktopPoint(x: 100, y: 100), to: DesktopPoint(x: 380, y: 100)),
                                  driver: ViewPointer(view), beforeDown: { true }, shouldContinue: { true })
        XCTAssertFalse(view.rejected, "a point of the drag was more than 8 pt from the one before")
        XCTAssertTrue(view.started)
    }

    /// S458
    func testAClickHoldsTheButtonAndADoubleClickCountsTwo() {
        let view = DragProbeView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let pointer = ViewPointer(view)
        DesktopPointerInput.click(button: .left, count: 2, flags: [], at: DesktopPoint(x: 50, y: 50), home: nil, driver: pointer)
        XCTAssertEqual(view.clickCounts, [1, 2])
        XCTAssertGreaterThanOrEqual(view.upAt?.timeIntervalSince(view.downAt ?? .distantFuture) ?? 0, 0.055, "down to up spans the hold")
    }

    /// S456
    func testEveryDragAndMoveEventCarriesItsDelta() throws {
        let event = DesktopMouseEvent(phase: .drag, button: .left, clickState: 1, flags: [], point: DesktopPoint(x: 10, y: 10), deltaX: 3, deltaY: -2)
        let cg = try XCTUnwrap(LiveSystemPointer.cgEvent(for: event, source: nil))
        XCTAssertEqual(cg.getIntegerValueField(.mouseEventDeltaX), 3)
        XCTAssertEqual(cg.getIntegerValueField(.mouseEventDeltaY), -2)
        let move = DesktopMouseEvent(phase: .move, button: .left, clickState: 0, flags: [], point: DesktopPoint(x: 10, y: 10), deltaX: 1, deltaY: 1)
        XCTAssertEqual(try XCTUnwrap(LiveSystemPointer.cgEvent(for: move, source: nil)).getIntegerValueField(.mouseEventDeltaX), 1)
        let down = try XCTUnwrap(LiveSystemPointer.cgEvent(for: DesktopMouseEvent(phase: .down, button: .left, clickState: 1, flags: [], point: DesktopPoint(x: 1, y: 1)), source: nil))
        XCTAssertEqual(down.getIntegerValueField(.mouseEventClickState), 1)
    }

    /// S533: the drag's events come from a private source with no suppression interval, so the window server does not hold back the
    /// real pointer after them.
    func testTheDragEventsComeFromAPrivateSourceWithNoSuppression() throws {
        let source = try XCTUnwrap(LiveSystemPointer.makeSource())
        // A private source has a state of its own, so it is neither the combined session nor the HID system state.
        XCTAssertNotEqual(source.sourceStateID, .combinedSessionState)
        XCTAssertNotEqual(source.sourceStateID, .hidSystemState)
        XCTAssertEqual(source.localEventsSuppressionInterval, 0)
    }
}
