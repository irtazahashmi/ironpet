import XCTest
@testable import IronPetCore

/// The helper's own key record (S113), clicks and scrolls through the real pointer (S114, S115) and the removal of the per-app paths (S118).
@MainActor
final class DesktopHidInputTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 5_000)

    private final class Pointer: DesktopPointerDriver {
        var current: DesktopPoint?
        var events: [DesktopMouseEvent] = []
        var scrolls: [DesktopScrollEvent] = []
        var warps: [DesktopPoint] = []
        /// Where a posted move leaves the pointer, to play the user moving it away.
        var landsAt: DesktopPoint?
        func location() -> DesktopPoint? { current }
        func post(_ event: DesktopMouseEvent) -> Bool {
            events.append(event)
            if event.phase == .move { current = landsAt ?? event.point }
            return true
        }
        func scroll(_ event: DesktopScrollEvent) -> Bool { scrolls.append(event); return true }
        func warp(to point: DesktopPoint) { warps.append(point); current = point }
        func pause(_ seconds: TimeInterval) {}
        func display(at point: DesktopPoint) -> DesktopDisplay? { nil }
    }

    func testAKeyTheHelperPostedIsOwnForAShortWhile() async {
        let own = DesktopOwnInput()
        own.recordKeys([53], at: t0)
        XCTAssertTrue(own.isOwn(keyCode: 53, at: t0.addingTimeInterval(0.2)))
        XCTAssertFalse(own.isOwn(keyCode: 53, at: t0.addingTimeInterval(0.6)))
        XCTAssertFalse(own.isOwn(keyCode: 36, at: t0.addingTimeInterval(0.2)))
    }

    func testThePointerIsBusyUntilJustAfterTheLastEvent() async {
        let own = DesktopOwnInput()
        XCTAssertFalse(own.pointerBusy(at: t0))
        own.beginPointer(at: t0)
        XCTAssertTrue(own.pointerBusy(at: t0.addingTimeInterval(5)))
        own.endPointer(at: t0.addingTimeInterval(1))
        XCTAssertTrue(own.pointerBusy(at: t0.addingTimeInterval(1.1)))
        XCTAssertFalse(own.pointerBusy(at: t0.addingTimeInterval(1.3)))
    }

    func testAClickMovesPressesAndPutsThePointerBack() async {
        let pointer = Pointer()
        pointer.current = DesktopPoint(x: 100, y: 100)
        let target = DesktopPoint(x: 500, y: 300)
        XCTAssertTrue(DesktopPointerInput.click(button: .left, count: 1, flags: [], at: target, home: pointer.current, driver: pointer))
        XCTAssertEqual(pointer.events.map(\.phase), [.move, .down, .up])
        XCTAssertEqual(pointer.events.map(\.clickState), [0, 1, 1])
        XCTAssertEqual(pointer.events.map(\.point), [target, target, target])
        XCTAssertEqual(pointer.warps, [DesktopPoint(x: 100, y: 100)])
    }

    func testADoubleClickCountsTwoAndARightClickUsesTheRightButton() async {
        let pointer = Pointer()
        pointer.current = DesktopPoint(x: 1, y: 1)
        let target = DesktopPoint(x: 5, y: 5)
        DesktopPointerInput.click(button: .left, count: 2, flags: [], at: target, home: pointer.current, driver: pointer)
        XCTAssertEqual(pointer.events.filter { $0.phase != .move }.map { "\($0.phase) \($0.clickState)" }, ["down 1", "up 1", "down 2", "up 2"])
        pointer.events = []
        DesktopPointerInput.click(button: .right, count: 1, flags: [], at: target, home: DesktopPoint(x: 1, y: 1), driver: pointer)
        XCTAssertTrue(pointer.events.allSatisfy { $0.button == .right })
    }

    func testThePointerStaysWhereTheUserMovedItDuringTheClick() async {
        let pointer = Pointer()
        pointer.current = DesktopPoint(x: 100, y: 100)
        pointer.landsAt = DesktopPoint(x: 900, y: 900)
        DesktopPointerInput.click(button: .left, count: 1, flags: [], at: DesktopPoint(x: 500, y: 300), home: DesktopPoint(x: 100, y: 100), driver: pointer)
        XCTAssertTrue(pointer.warps.isEmpty)
    }

    func testAScrollIsOneWheelEventInLinesAndThePointerGoesBack() async {
        let pointer = Pointer()
        pointer.current = DesktopPoint(x: 100, y: 100)
        let target = DesktopPoint(x: 500, y: 300)
        XCTAssertTrue(DesktopPointerInput.scroll(direction: .down, amount: 3, unit: .line, at: target, home: pointer.current, driver: pointer))
        XCTAssertEqual(pointer.events.map(\.phase), [.move])
        XCTAssertEqual(pointer.scrolls.count, 1)
        XCTAssertEqual(pointer.scrolls[0].vertical, -3)
        XCTAssertEqual(pointer.scrolls[0].horizontal, 0)
        XCTAssertEqual(pointer.scrolls[0].unit, .line)
        XCTAssertEqual(pointer.scrolls[0].point, target)
        XCTAssertEqual(pointer.warps, [DesktopPoint(x: 100, y: 100)])
    }

    func testTheScrollDirectionsMapToTheWheels() async {
        let point = DesktopPoint(x: 0, y: 0)
        XCTAssertEqual(DesktopScrollEvent(direction: .up, amount: 3, unit: .line, at: point).vertical, 3)
        XCTAssertEqual(DesktopScrollEvent(direction: .left, amount: 3, unit: .line, at: point).horizontal, 3)
        XCTAssertEqual(DesktopScrollEvent(direction: .right, amount: 3, unit: .line, at: point).horizontal, -3)
        XCTAssertEqual(DesktopScrollEvent(direction: .down, amount: 40, unit: .pixel, at: point).unit, .pixel)
    }

    /// S118: nothing in the sources posts to one process, and the protocol has no per-app paths.
    func testNoSourceFilePostsToOneProcess() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let sources = root.appendingPathComponent("Sources")
        guard FileManager.default.fileExists(atPath: sources.path) else { throw XCTSkip("the sources are not next to the tests") }
        var hits: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        for file in files where file.pathExtension == "swift" {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            for token in ["postToPid", "func typeText(_", "systemKeyPoster", "to app: CaptureApp) -> DesktopMouseOutcome"] where text.contains(token) {
                hits.append("\(file.lastPathComponent): \(token)")
            }
        }
        XCTAssertEqual(hits, [])
        let ax = (try? String(contentsOf: sources.appendingPathComponent("IronPetCore/Desktop/DesktopAX.swift"), encoding: .utf8)) ?? ""
        for token in ["func post(_ stroke", "func typeText(", "func scroll(_ direction", "var systemKeyPoster"] {
            XCTAssertFalse(ax.contains(token), token)
        }
    }
}
