import XCTest
@testable import IronPetCore

/// S461: the part of a window that shows is its frame minus the windows in front of it.
final class DesktopVisibleAreaTests: XCTestCase {
    private let window = DesktopRect(x: 100, y: 100, width: 400, height: 300)

    private func area(_ rects: [DesktopRect]) -> Double { rects.reduce(0) { $0 + $1.width * $1.height } }

    private func apart(_ a: DesktopRect, _ b: DesktopRect) -> Bool {
        let beside = a.x >= b.x + b.width || a.x + a.width <= b.x
        let above = a.y >= b.y + b.height || a.y + a.height <= b.y
        return beside || above
    }

    func testAWindowWithNothingInFrontIsAllVisible() {
        XCTAssertEqual(DesktopVisibleArea.visible(of: window, above: []), [window])
        XCTAssertEqual(DesktopVisibleArea.visible(of: window, above: [DesktopRect(x: 900, y: 900, width: 50, height: 50)]), [window])
    }

    func testAWindowFullyCoveredHasNothingVisible() {
        XCTAssertEqual(DesktopVisibleArea.visible(of: window, above: [DesktopRect(x: 0, y: 0, width: 1440, height: 900)]), [])
        XCTAssertEqual(DesktopVisibleArea.visible(of: window, above: [DesktopRect(x: 100, y: 100, width: 400, height: 300)]), [])
    }

    func testAPartlyOverlappingWindowKeepsTheRestAsRects() {
        // The one in front covers the right half.
        let visible = DesktopVisibleArea.visible(of: window, above: [DesktopRect(x: 300, y: 50, width: 400, height: 400)])
        XCTAssertEqual(visible, [DesktopRect(x: 100, y: 100, width: 200, height: 300)])
    }

    func testSeveralWindowsInFrontEachTakeTheirShare() {
        let covers = [DesktopRect(x: 100, y: 100, width: 200, height: 150), DesktopRect(x: 250, y: 200, width: 300, height: 300)]
        let visible = DesktopVisibleArea.visible(of: window, above: covers)
        let whole = 400.0 * 300
        let first = 200.0 * 150
        let second = 250.0 * 200
        let both = 50.0 * 50
        let expected = whole - first - second + both
        XCTAssertEqual(area(visible), expected, accuracy: 1e-6)
        for rect in visible {
            for cover in covers { XCTAssertTrue(apart(rect, cover), "\(rect) lies under \(cover)") }
        }
    }

    func testAHoleInTheMiddleLeavesAFrame() {
        let visible = DesktopVisibleArea.visible(of: window, above: [DesktopRect(x: 200, y: 200, width: 100, height: 100)])
        let whole = 400.0 * 300
        XCTAssertEqual(area(visible), whole - 10_000, accuracy: 1e-6)
    }

    /// S463: which windows count as in front.
    func testOnlyNormalLayerWindowsAndCoveringBoxesCountAsInFront() {
        XCTAssertTrue(DesktopVisibleArea.counts(layer: 0))
        XCTAssertTrue(DesktopVisibleArea.counts(layer: nil))
        XCTAssertFalse(DesktopVisibleArea.counts(layer: 1000), "a click-through overlay of any app does not hide a blank")
        XCTAssertFalse(DesktopVisibleArea.counts(layer: -2_147_483_623), "the desktop picture is behind")
    }
}
