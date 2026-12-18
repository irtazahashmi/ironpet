import XCTest
@testable import IronPet
@testable import IronPetCore

/// The label under the flame is the overlay's own label layer (S249 to S251).
@MainActor
final class DesktopStatusLabelCanvasTests: XCTestCase {
    func testTheLabelIsOneStaticTextElementWithItsValueAndHidesWithNil() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        canvas.setStatus("Thinking", frame: CGRect(x: 100, y: 100, width: 80, height: 24))
        XCTAssertTrue(canvas.isAccessibilityElement())
        XCTAssertEqual(canvas.accessibilityRole(), .staticText)
        XCTAssertEqual(canvas.accessibilityLabel(), "Desktop helper status")
        XCTAssertEqual(canvas.accessibilityValue() as? String, "Thinking")
        canvas.setStatus(nil, frame: nil)
        XCTAssertFalse(canvas.isAccessibilityElement())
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

    func testTheAnchorIsTheFlameOrTheRestingSpot() async {
        let canvas = DesktopOverlayCanvas(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        XCTAssertNil(canvas.statusAnchor)
        canvas.home = CGPoint(x: 50, y: 60)
        XCTAssertEqual(canvas.statusAnchor, CGPoint(x: 50, y: 60))
        canvas.flyFlame(to: CGPoint(x: 200, y: 100), duration: 0, fade: false)
        XCTAssertEqual(canvas.statusAnchor, CGPoint(x: 214, y: 114), "the flame rests on the corner of the target")
    }
}
