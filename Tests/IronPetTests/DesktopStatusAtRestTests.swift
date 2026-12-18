import XCTest
@testable import IronPet
@testable import IronPetCore

/// The label under the flame at rest, beside the pet with no flame in flight (S258 to S260).
@MainActor
final class DesktopStatusAtRestTests: XCTestCase {
    private func marker(home: CGPoint? = CGPoint(x: 400, y: 400)) -> DesktopMarker {
        let marker = DesktopMarker()
        marker.setCompanion(.flame, home: home)
        return marker
    }

    func testTheLabelIsDrawnAtRestWithOnlyTheHomePointSet() async {
        let marker = marker()
        var drawn: [String?] = []
        marker.onStatusDrawn = { drawn.append($0) }
        marker.setStatus("Listening", avoid: [])
        XCTAssertTrue(marker.canvas.isAccessibilityElement(), "the label is drawn")
        XCTAssertEqual(marker.canvas.accessibilityValue() as? String, "Listening")
        XCTAssertEqual(drawn, ["Listening"])
        XCTAssertEqual(marker.panel?.isVisible, true)
        XCTAssertEqual(marker.panel?.hidesOnDeactivate, false, "an app deactivation must not hide the label")
    }

    func testALabelOfferedBeforeTheHomePointIsDrawnWhenItArrives() async {
        let marker = marker(home: nil)
        var drawn: [String?] = []
        marker.onStatusDrawn = { drawn.append($0) }
        marker.setStatus("Listening", avoid: [])
        XCTAssertFalse(marker.canvas.isAccessibilityElement(), "nowhere to hang from yet")
        XCTAssertTrue(drawn.isEmpty, "an undrawn text is not reported as drawn")
        marker.setCompanion(.flame, home: CGPoint(x: 400, y: 400))
        XCTAssertEqual(drawn, ["Listening"])
        XCTAssertTrue(marker.canvas.isAccessibilityElement())
    }

    func testThePanelStaysInWhileALabelShowsAfterHideAndAClear() async {
        let marker = marker()
        marker.setStatus("Listening", avoid: [])
        marker.hide()
        XCTAssertEqual(marker.panel?.isVisible, true)
        XCTAssertTrue(marker.canvas.isAccessibilityElement())
        marker.setStatus(nil, avoid: [])
        XCTAssertFalse(marker.canvas.isAccessibilityElement())
    }

    func testTheLabelFrameIsInsideADisplayAndNonEmpty() async {
        let marker = marker()
        marker.setStatus("Listening", avoid: [])
        let frame = marker.statusFrame
        XCTAssertNotNil(frame)
        guard let frame else { return }
        XCTAssertGreaterThan(frame.width, 18)
        XCTAssertTrue(NSScreen.screens.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(frame) } || NSScreen.screens.isEmpty)
    }
}

/// The marker builds its panel and layers on the first draw, whatever came before (S291).
@MainActor
final class DesktopStatusFirstDrawTests: XCTestCase {
    func testTheFirstDrawBuildsThePanelAndTheLabelInOnePass() async {
        let marker = DesktopMarker()
        XCTAssertNil(marker.panel, "nothing is built before the first label")
        marker.setCompanion(.flame, home: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening", avoid: [])
        XCTAssertNotNil(marker.panel)
        XCTAssertEqual(marker.canvas.accessibilityValue() as? String, "Listening")
    }

    func testADisplayChangeMovesTheLabelWithTheFlame() async {
        let marker = DesktopMarker()
        marker.setCompanion(.flame, home: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening", avoid: [])
        let before = marker.statusFrame
        marker.setCompanion(.flame, home: CGPoint(x: 500, y: 420))
        XCTAssertNotNil(marker.statusFrame)
        XCTAssertNotEqual(marker.statusFrame, before, "the label follows the new resting point")
    }

    func testTheLabelComesBackAfterTheHelperHidAndANewRequestShowsItAgain() async {
        let marker = DesktopMarker()
        marker.setCompanion(.flame, home: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening", avoid: [])
        marker.setStatus(nil, avoid: [])
        marker.hide()
        marker.setStatus("Listening", avoid: [])
        XCTAssertEqual(marker.canvas.accessibilityValue() as? String, "Listening")
        XCTAssertEqual(marker.panel?.isVisible, true)
    }
}
