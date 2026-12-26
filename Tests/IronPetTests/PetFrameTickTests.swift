import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class PetFrameTickTests: XCTestCase {
    private func makeView() throws -> PetView {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion changes what tick does")
        let view = PetView(atlas: nil, size: CGSize(width: 120, height: 120))
        // A view outside a window ignores needsDisplay.
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = view
        windows.append(window)
        return view
    }

    private var windows: [NSWindow] = []

    func testSleepingPetIsNotRedrawnWhenNothingChanges() throws {
        let view = try makeView()
        view.show(.sleeping, badge: 0)
        view.tick(1)
        let before = view.displayRequests
        for _ in 0..<10 { view.tick(1) }
        XCTAssertEqual(view.displayRequests, before)
    }

    func testIdlePetRedrawsOnlyWhenTheFrameChanges() throws {
        let view = try makeView()
        view.show(.idle, badge: 0)
        view.tick(0.001)
        let before = view.displayRequests
        view.tick(0.01)
        XCTAssertEqual(view.displayRequests, before, "still inside the first frame")
        view.tick(0.3)
        XCTAssertEqual(view.displayRequests, before + 1, "the frame changed")
    }

    func testTickReportsTimeToTheNextFrameBoundary() throws {
        let view = try makeView()
        view.show(.idle, badge: 0)
        view.tick(0.001)
        let state = view.tick(0.1)
        let remaining = try XCTUnwrap(state.untilNextFrame)
        XCTAssertEqual(remaining, AtlasRow.idle.durations[0] - 0.101, accuracy: 0.001)
        XCTAssertFalse(state.dragging)
        XCTAssertGreaterThan(PetFrameClock.nextDelay(state), 0.03)
    }

    func testDragKeepsTheTimerSmooth() throws {
        let view = try makeView()
        var kicks = 0
        view.onNeedsTick = { kicks += 1 }
        view.run(direction: 1)
        XCTAssertEqual(kicks, 1)
        let state = view.tick(0.01)
        XCTAssertTrue(state.dragging)
        XCTAssertEqual(PetFrameClock.nextDelay(state), 1.0 / 30, accuracy: 1e-9)
    }

    func testAMoodChangeWakesTheTimer() throws {
        let view = try makeView()
        var kicks = 0
        view.onNeedsTick = { kicks += 1 }
        view.show(.working, badge: 0)
        view.show(.working, badge: 0)
        XCTAssertEqual(kicks, 1)
    }
}
