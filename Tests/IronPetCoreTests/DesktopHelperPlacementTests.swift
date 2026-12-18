import XCTest
@testable import IronPetCore

/// S72 to S76: the helper rests on the side of the pet that faces the middle of the pet's display.
final class DesktopHelperPlacementTests: XCTestCase {
    private let main = DesktopRect(x: 0, y: 0, width: 1440, height: 875)
    private let second = DesktopRect(x: -1920, y: -300, width: 1920, height: 1055)

    private func pet(x: Double, y: Double = 200) -> DesktopRect { DesktopRect(x: x, y: y, width: 120, height: 120) }
    private func place(_ pet: DesktopRect, _ screens: [DesktopRect]? = nil, current: DesktopHelperSide? = nil) -> DesktopHelperSpot {
        DesktopHelperPlacement.place(pet: pet, screens: screens ?? [main], current: current)
    }

    // S72
    func testTheHelperGoesToTheSideFacingTheMiddle() {
        let right = place(pet(x: 1100))
        XCTAssertEqual(right.side, .left)
        XCTAssertEqual(right.frame, DesktopRect(x: 1076, y: 198, width: 40, height: 40))
        let left = place(pet(x: 200))
        XCTAssertEqual(left.side, .right)
        XCTAssertEqual(left.frame, DesktopRect(x: 304, y: 198, width: 40, height: 40))
        XCTAssertEqual(left.centerX, 324)
        XCTAssertEqual(left.centerY, 218)
    }

    // S73
    func testTheMiddleCountsAsTheRightHalf() {
        XCTAssertEqual(place(pet(x: 660)).side, .left)
        XCTAssertEqual(place(pet(x: 659)).side, .right)
    }

    // S74
    func testEachDisplayHasItsOwnMiddle() {
        let both = [main, second]
        XCTAssertEqual(place(pet(x: -560), both).side, .left, "centre -500 is in the right half of the second display")
        XCTAssertEqual(place(pet(x: -1560), both).side, .right, "centre -1500 is in its left half")
        XCTAssertEqual(place(pet(x: -100), both).side, .left, "a pet over both displays uses the one it overlaps most (the second)")
        XCTAssertEqual(place(pet(x: -20), both).side, .right, "and here the main display")
        let beyond = place(DesktopRect(x: 2000, y: 200, width: 120, height: 120), both)
        XCTAssertEqual(beyond.side, .left, "a pet on no display uses the nearest one")
    }

    // S75
    func testTheFrameStaysInsideTheDisplayInsetByFour() {
        let low = place(pet(x: 200, y: -10))
        XCTAssertEqual(low.frame.y, main.y + 28, "S308: the flame keeps the label's room above the bottom edge")
        let edge = place(DesktopRect(x: 1380, y: 200, width: 120, height: 120))
        XCTAssertEqual(edge.side, .left)
        XCTAssertLessThanOrEqual(edge.frame.x + edge.frame.width, main.x + main.width - 4)
        let top = place(pet(x: 200, y: 900))
        XCTAssertLessThanOrEqual(top.frame.y + top.frame.height, main.y + main.height - 4)
        let narrow = DesktopRect(x: 0, y: 0, width: 30, height: 30)
        let tiny = place(pet(x: 0), [narrow])
        XCTAssertEqual(tiny.frame.x, 4)
        XCTAssertEqual(tiny.frame.y, 4)
        XCTAssertEqual(tiny.centerX, 24)
    }

    // S76
    func testTheSideFlipsOnlyPastTheHysteresis() {
        var side: DesktopHelperSide? = .left
        var seen: [DesktopHelperSide] = []
        for centre in [760.0, 730, 700, 690, 740, 750] {
            let spot = place(pet(x: centre - 60), current: side)
            side = spot.side
            seen.append(spot.side)
        }
        XCTAssertEqual(seen, [.left, .left, .left, .right, .right, .left])
    }

    func testWithNoDisplayThereIsNoClamp() {
        let spot = DesktopHelperPlacement.place(pet: pet(x: 100, y: -50), screens: [], current: nil)
        XCTAssertEqual(spot.side, .right)
        XCTAssertEqual(spot.frame.y, -52)
    }
}
