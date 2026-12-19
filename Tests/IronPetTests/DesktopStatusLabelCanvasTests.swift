import XCTest
@testable import IronPet
@testable import IronPetCore

/// The label under the flame is the overlay's own label layer (S249 to S251).
@MainActor
final class DesktopStatusLabelCanvasTests: XCTestCase {
    func testTheLabelIsOneStaticTextElementWithItsValueAndHidesWithNil() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let rect = CGRect(x: 100, y: 100, width: 80, height: 24)
        canvas.setStatus("Thinking", frame: rect)
        // S465: the canvas is never an element, so a hit test anywhere on the display cannot land on it. The label is a child with
        // the label's own frame.
        XCTAssertFalse(canvas.isAccessibilityElement(), "the canvas is as large as the display")
        let child = try? XCTUnwrap((canvas.accessibilityChildren() as? [NSAccessibilityElement])?.first)
        XCTAssertEqual(canvas.accessibilityChildren()?.count, 1)
        XCTAssertEqual(child?.accessibilityRole(), .staticText)
        XCTAssertEqual(child?.accessibilityLabel(), "Desktop helper status")
        XCTAssertEqual(child?.accessibilityValue() as? String, "Thinking")
        XCTAssertEqual(child?.accessibilityFrame(), NSAccessibility.screenRect(fromView: canvas, rect: rect), "the label's own frame only")
        canvas.setStatus(nil, frame: nil)
        XCTAssertFalse(canvas.isAccessibilityElement())
        XCTAssertTrue(canvas.accessibilityChildren()?.isEmpty ?? true)
    }

    func testAHitTestOutsideTheLabelNeverReturnsTheCanvas() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        canvas.setStatus("Thinking", frame: CGRect(x: 100, y: 100, width: 80, height: 24))
        let far = NSAccessibility.screenRect(fromView: canvas, rect: CGRect(x: 300, y: 20, width: 1, height: 1)).origin
        XCTAssertFalse(canvas.accessibilityHitTest(far) as AnyObject? === canvas, "a point far from the label landed on the canvas")
    }

    func testAnOutlineNoLongerDrawsALabelBesideTheTarget() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        canvas.show(.outline(CGRect(x: 100, y: 100, width: 80, height: 24)), drop: nil, effect: .none, calm: false)
        XCTAssertFalse(canvas.isAccessibilityElement(), "no text was set, so no label shows")
    }

    func testTheWidthIsTheMeasuredTextWidth() async {
        XCTAssertLessThan(DesktopOverlayCanvas.statusWidth(of: "Done"), DesktopOverlayCanvas.statusWidth(of: "Waiting for a change"))
        XCTAssertGreaterThan(DesktopOverlayCanvas.statusWidth(of: "Done"), 18)
    }

    func testTheAnchorIsTheFlamesCentre() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        XCTAssertNil(canvas.statusAnchor)
        canvas.anchor = CGPoint(x: 50, y: 60)
        XCTAssertEqual(canvas.statusAnchor, CGPoint(x: 50, y: 60))
        canvas.drawStillFlame(at: CGPoint(x: 214, y: 114))
        XCTAssertEqual(canvas.statusAnchor, CGPoint(x: 214, y: 114), "the label hangs from the flame's centre")
    }
}
