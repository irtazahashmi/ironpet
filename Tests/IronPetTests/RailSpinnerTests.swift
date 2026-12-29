import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class RailSpinnerTests: XCTestCase {
    typealias SpinnerView = RailSpinner.SpinnerView

    private func host(_ view: SpinnerView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        view.frame = NSRect(x: 0, y: 0, width: 9, height: 9)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        addTeardownBlock { @MainActor in
            view.removeFromSuperview()
            window.close()
        }
        return window
    }

    // MARK: Metrics (S1) and mapping (S2)

    func testTheSpinnerSitsWhereTheAttentionDotSitsInsideTheIconAndClearOfTheFace() {
        let icon = RailMarkMetrics.iconBounds
        let spinner = RailMarkMetrics.spinnerFrame
        let dot = RailMarkMetrics.dotFrame
        XCTAssertEqual(icon.size, CGSize(width: 40, height: 38))
        XCTAssertTrue(icon.contains(spinner))
        XCTAssertEqual(spinner.midX, dot.midX, accuracy: 1)
        XCTAssertEqual(spinner.midY, dot.midY, accuracy: 1)
        XCTAssertTrue((8...10).contains(spinner.width))
        XCTAssertFalse(spinner.intersects(RailMarkMetrics.faceCore))
        XCTAssertGreaterThan(spinner.minY, 0)
    }

    func testAMarkForEachRowState() {
        XCTAssertEqual(RailMark(for: .none), .none)
        XCTAssertEqual(RailMark(for: .working), .spinner)
        XCTAssertEqual(RailMark(for: .attention), .dot)
    }

    func testTheNamedSidebarKeepsItsDots() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/IronPet/Pet/IronPetWindow.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("PulsingDots()"))
        XCTAssertTrue(source.contains("petDot(row.petState, size: 7)"))
    }

    // MARK: Animation (S3)

    func testHostingInAWindowTurnsTheArc() throws {
        try CISkip.unlessLocal()
        let view = SpinnerView()
        view.reduceMotionOverride = false
        XCTAssertEqual(view.arc.animationKeys() ?? [], [])
        let window = host(view)
        withExtendedLifetime(window) {}
        XCTAssertEqual(view.arc.animationKeys(), [SpinnerView.animationKey])
        let turn = try XCTUnwrap(view.arc.animation(forKey: SpinnerView.animationKey) as? CABasicAnimation)
        XCTAssertEqual(turn.keyPath, "transform.rotation.z")
        XCTAssertEqual(turn.duration, SpinnerView.cycle)
        XCTAssertEqual(turn.repeatCount, .infinity)
    }

    func testReduceMotionPulsesOpacityAndDoesNotRotate() throws {
        try CISkip.unlessLocal()
        let view = SpinnerView()
        view.reduceMotionOverride = true
        let window = host(view)
        withExtendedLifetime(window) {}
        XCTAssertEqual(view.arc.animationKeys(), [SpinnerView.animationKey])
        let pulse = try XCTUnwrap(view.arc.animation(forKey: SpinnerView.animationKey) as? CAKeyframeAnimation)
        XCTAssertEqual(pulse.keyPath, "opacity")
        XCTAssertEqual(pulse.duration, 2.6)
        XCTAssertNil(view.arc.animation(forKey: "transform.rotation.z"))
    }

    func testLeavingTheWindowStopsTheAnimation() throws {
        try CISkip.unlessLocal()
        let view = SpinnerView()
        view.reduceMotionOverride = false
        let window = host(view)
        withExtendedLifetime(window) {}
        view.removeFromSuperview()
        XCTAssertEqual(view.arc.animationKeys() ?? [], [])
        window.contentView?.addSubview(view)
        XCTAssertEqual(view.arc.animationKeys(), [SpinnerView.animationKey])
    }

    func testTheViewIsOneAccessibleElementCalledWorking() {
        let view = SpinnerView()
        XCTAssertEqual(view.accessibilityLabel(), "Working")
        XCTAssertTrue(view.isAccessibilityElement())
    }
}
