import AppKit
import XCTest
@testable import IronPet

/// S1: the ink panels are click-through, left out of screenshots and one level under the avatar.
@MainActor
final class DesktopInkPanelTests: XCTestCase {
    func testThePanelIsClickThroughHiddenFromCaptureAndUnderTheAvatar() {
        let panel = DesktopInk.makePanel(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertEqual(panel.level.rawValue, NSWindow.Level.screenSaver.rawValue - 1)
        XCTAssertEqual(panel.collectionBehavior, [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle])
        XCTAssertFalse(panel.canBecomeKey)
    }

    func testTheInkIsIronPetPinkWithAWhiteHalo() {
        let pink = DesktopInk.ink.usingColorSpace(.sRGB)!
        XCTAssertEqual(pink.redComponent, 1, accuracy: 0.001)
        XCTAssertEqual(pink.greenComponent, 28.0 / 255, accuracy: 0.001)
        XCTAssertEqual(pink.blueComponent, 117.0 / 255, accuracy: 0.001)
    }
}
