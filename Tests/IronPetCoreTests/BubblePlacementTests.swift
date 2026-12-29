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

final class BubblePlacementAvoidTests: XCTestCase {
    private let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 875)
    private let pet = DesktopRect(x: 1200, y: 100, width: 150, height: 150)
    private let size = (width: 300.0, height: 120.0)

    private func place(avoiding field: DesktopRect?) -> BubblePlacement.Result {
        BubblePlacement.place(anchor: .pet(pet), size: size, screen: screen, tailFromBottom: 28, avoid: field)
    }

    func testDefaultSpotWhenItMissesTheField() {
        let plain = BubblePlacement.place(anchor: .pet(pet), size: size, screen: screen, tailFromBottom: 28)
        XCTAssertEqual(place(avoiding: DesktopRect(x: 100, y: 400, width: 400, height: 40)), plain)
    }

    func testPetsOtherSideWhenTheDefaultHitsTheField() {
        // Default spot: x 922...1222, y 165...285, left of the pet. The field sits there.
        let field = DesktopRect(x: 900, y: 200, width: 200, height: 40)
        let placed = place(avoiding: field)
        XCTAssertTrue(placed.petOnLeft)
        XCTAssertEqual(placed.originX, 1140, accuracy: 0.01)
        XCTAssertEqual(placed.originY, 165, accuracy: 0.01)
    }

    func testAboveTheFieldWhenBothSidesHitIt() {
        // A wide field that crosses both the default spot and the other side.
        let field = DesktopRect(x: 600, y: 200, width: 840, height: 40)
        let placed = place(avoiding: field)
        XCTAssertFalse(placed.petOnLeft)
        XCTAssertEqual(placed.originX, 922, accuracy: 0.01)
        XCTAssertEqual(placed.originY, 248, accuracy: 0.01)
    }

    func testBelowTheFieldWhenAboveDoesNotFit() {
        let field = DesktopRect(x: 600, y: 800, width: 840, height: 40)
        let tall = DesktopRect(x: 0, y: 0, width: 1440, height: 875)
        let placed = BubblePlacement.place(anchor: .pet(DesktopRect(x: 1200, y: 640, width: 150, height: 150)), size: size,
                                           screen: tall, tailFromBottom: 28, avoid: field)
        XCTAssertEqual(placed.originY, 672, accuracy: 0.01)
    }

    func testDefaultWhenNothingFits() {
        let field = DesktopRect(x: 0, y: 0, width: 1440, height: 875)
        let plain = BubblePlacement.place(anchor: .pet(pet), size: size, screen: screen, tailFromBottom: 28)
        XCTAssertEqual(place(avoiding: field), plain)
    }
}
