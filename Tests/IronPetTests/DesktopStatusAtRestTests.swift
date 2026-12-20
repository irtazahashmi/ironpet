import XCTest
@testable import IronPet
@testable import IronPetCore

/// The label under the flame at rest, beside the pet with no flame in flight (S258 to S260).
@MainActor
final class DesktopStatusAtRestTests: XCTestCase {
    private func marker(home: CGPoint? = CGPoint(x: 400, y: 400)) -> DesktopMarker {
        let marker = DesktopMarker()
        addTeardownBlock { @MainActor in marker.hide() }
        marker.setFlame(at: home)
        return marker
    }

    func testTheLabelIsDrawnAtRestWithOnlyTheHomePointSet() async {
        let marker = marker()
        var drawn: [String?] = []
        marker.onStatusDrawn = { drawn.append($0) }
        marker.setStatus("Listening")
        XCTAssertTrue((marker.canvas.labelElement != nil), "the label is drawn")
        XCTAssertEqual(marker.canvas.labelElement?.accessibilityValue() as? String, "Listening")
        XCTAssertEqual(drawn, ["Listening"])
        XCTAssertEqual(marker.panel?.isVisible, true)
        XCTAssertEqual(marker.panel?.hidesOnDeactivate, false, "an app deactivation must not hide the label")
    }

    func testALabelOfferedBeforeTheHomePointIsDrawnWhenItArrives() async {
        let marker = marker(home: nil)
        var drawn: [String?] = []
        marker.onStatusDrawn = { drawn.append($0) }
        marker.setStatus("Listening")
        XCTAssertFalse((marker.canvas.labelElement != nil), "nowhere to hang from yet")
        XCTAssertTrue(drawn.isEmpty, "an undrawn text is not reported as drawn")
        marker.setFlame(at: CGPoint(x: 400, y: 400))
        XCTAssertEqual(drawn, ["Listening"])
        XCTAssertTrue((marker.canvas.labelElement != nil))
    }

    func testThePanelStaysInWhileALabelShowsAfterHideAndAClear() async {
        let marker = marker()
        marker.setStatus("Listening")
        marker.hide()
        XCTAssertEqual(marker.panel?.isVisible, true)
        XCTAssertTrue((marker.canvas.labelElement != nil))
        marker.setStatus(nil)
        XCTAssertFalse((marker.canvas.labelElement != nil))
    }

    func testTheLabelFrameIsInsideADisplayAndNonEmpty() async {
        let marker = marker()
        marker.setStatus("Listening")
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
        addTeardownBlock { @MainActor in marker.hide() }
        XCTAssertNil(marker.panel, "nothing is built before the first label")
        marker.setFlame(at: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening")
        XCTAssertNotNil(marker.panel)
        XCTAssertEqual(marker.canvas.labelElement?.accessibilityValue() as? String, "Listening")
    }

    func testADisplayChangeMovesTheLabelWithTheFlame() async {
        let marker = DesktopMarker()
        addTeardownBlock { @MainActor in marker.hide() }
        marker.setFlame(at: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening")
        let before = marker.statusFrame
        marker.setFlame(at: CGPoint(x: 500, y: 420))
        XCTAssertNotNil(marker.statusFrame)
        XCTAssertNotEqual(marker.statusFrame, before, "the label follows the new resting point")
    }

    func testTheLabelComesBackAfterTheHelperHidAndANewRequestShowsItAgain() async {
        let marker = DesktopMarker()
        addTeardownBlock { @MainActor in marker.hide() }
        marker.setFlame(at: CGPoint(x: 400, y: 400))
        marker.setStatus("Listening")
        marker.setStatus(nil)
        marker.hide()
        marker.setStatus("Listening")
        XCTAssertEqual(marker.canvas.labelElement?.accessibilityValue() as? String, "Listening")
        XCTAssertEqual(marker.panel?.isVisible, true)
    }
}
