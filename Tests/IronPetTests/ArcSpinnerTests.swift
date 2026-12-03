import AppKit
import IronPetKit
import XCTest

@MainActor
final class ArcSpinnerTests: XCTestCase {
    private func host(_ view: ArcSpinner.ArcView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        view.frame = NSRect(x: 0, y: 0, width: 10, height: 10)
        window.contentView?.addSubview(view)
        return window
    }

    func testAttachingToAWindowStartsOneEndlessTurn() throws {
        try CISkip.unlessLocal()
        let view = ArcSpinner.ArcView()
        view.reduceMotionOverride = false
        XCTAssertNil(view.spinAnimation)
        let window = host(view)
        withExtendedLifetime(window) {}
        let spin = try XCTUnwrap(view.spinAnimation as? CABasicAnimation)
        XCTAssertEqual(spin.keyPath, "transform.rotation.z")
        XCTAssertEqual(spin.duration, ArcSpinner.ArcView.cycle)
        XCTAssertEqual(spin.repeatCount, .infinity)
        XCTAssertFalse(spin.isRemovedOnCompletion)
    }

    func testReattachingReinstallsWithoutDuplicating() throws {
        try CISkip.unlessLocal()
        let view = ArcSpinner.ArcView()
        view.reduceMotionOverride = false
        let window = host(view)
        view.removeFromSuperview()
        XCTAssertNil(view.spinAnimation)
        window.contentView?.addSubview(view)
        let arc = try XCTUnwrap(view.layer?.sublayers?.first)
        XCTAssertEqual(arc.animationKeys(), [ArcSpinner.ArcView.animationKey])
    }

    func testReduceMotionTurnsSlower() {
        let normal = ArcSpinner.ArcView.animation(reduceMotion: false)
        let reduced = ArcSpinner.ArcView.animation(reduceMotion: true)
        XCTAssertGreaterThan(reduced.duration, normal.duration * 1.5)
        let view = ArcSpinner.ArcView()
        view.reduceMotionOverride = true
        let window = host(view)
        withExtendedLifetime(window) {}
        XCTAssertEqual(view.spinAnimation?.duration, ArcSpinner.ArcView.reducedMotionCycle)
    }
}
