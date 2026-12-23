import XCTest
@testable import IronPetCore

final class BubblePlacementTests: XCTestCase {
    private let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 875)

    func testPetOnRightPlacesBubbleToItsLeft() {
        let pet = DesktopRect(x: 1200, y: 100, width: 150, height: 150)
        let placed = BubblePlacement.place(anchor: .pet(pet), size: (300, 120), screen: screen, tailFromBottom: 28)
        XCTAssertFalse(placed.petOnLeft)
        XCTAssertFalse(placed.anchoredToMenuBar)
        XCTAssertEqual(placed.originX, 922, accuracy: 0.01)
        XCTAssertEqual(placed.originY, 165, accuracy: 0.01)
    }

    func testPetOnLeftPlacesBubbleToItsRight() {
        let pet = DesktopRect(x: 100, y: 100, width: 150, height: 150)
        let placed = BubblePlacement.place(anchor: .pet(pet), size: (300, 120), screen: screen, tailFromBottom: 28)
        XCTAssertTrue(placed.petOnLeft)
        XCTAssertFalse(placed.anchoredToMenuBar)
        XCTAssertEqual(placed.originX, 228, accuracy: 0.01)
    }

    func testMenuBarAnchorPlacesBubbleBelowAndClampsToRightEdge() {
        // Status item near the top-right of the screen, sitting at y = 875 (menu bar bottom).
        let item = DesktopRect(x: 1380, y: 875, width: 32, height: 24)
        let placed = BubblePlacement.place(anchor: .menuBar(item), size: (320, 140), screen: screen, tailFromBottom: 28)
        XCTAssertTrue(placed.anchoredToMenuBar)
        XCTAssertFalse(placed.petOnLeft)
        // Centered on 1396 would overflow right edge (1440 - 8 = 1432), so it clamps to 1432 - 320 = 1112.
        XCTAssertEqual(placed.originX, 1112, accuracy: 0.01)
        // Drops below menu bar: 875 - 140 - 6 = 729, within screen maxY - 140 - 8 = 727 -> clamped to 727.
        XCTAssertEqual(placed.originY, 727, accuracy: 0.01)
    }

    func testMenuBarAnchorCenteredWhenRoomExists() {
        let item = DesktopRect(x: 900, y: 875, width: 30, height: 24)
        let placed = BubblePlacement.place(anchor: .menuBar(item), size: (300, 100), screen: screen, tailFromBottom: 28)
        XCTAssertEqual(placed.originX, 765, accuracy: 0.01)
        XCTAssertTrue(placed.anchoredToMenuBar)
    }

    func testFallbackMenuBarAnchorSitsAtTopRightOfScreen() {
        let fallback = BubblePlacement.fallbackMenuBarAnchor(in: screen)
        XCTAssertEqual(fallback.x, 1392, accuracy: 0.01)
        XCTAssertEqual(fallback.y, 875, accuracy: 0.01)
    }
}
