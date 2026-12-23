import XCTest
@testable import IronPetCore

/// Part AR: the flame's own resting spot (S423, S424, S431).
final class DesktopFlameHomeTests: XCTestCase {
    private let main = DesktopFlameHome.Display(id: "MAIN", visible: DesktopRect(x: 0, y: 0, width: 1440, height: 875), isMain: true)
    private let side = DesktopFlameHome.Display(id: "SIDE", visible: DesktopRect(x: 1440, y: 100, width: 1920, height: 1080), isMain: false)

    func testTheSpotRoundTripsThroughTheConfigAndAMissingKeyIsNil() throws {
        var config = Config()
        XCTAssertNil(config.desktopControl.flameHome)
        config.desktopControl.flameHome = DesktopFlameHome(displayID: "MAIN", x: 0.25, y: 0.5)
        let data = try JSONEncoder().encode(config)
        let back = try JSONDecoder().decode(Config.self, from: data)
        XCTAssertEqual(back.desktopControl.flameHome, DesktopFlameHome(displayID: "MAIN", x: 0.25, y: 0.5))
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled": true}"#.utf8))
        XCTAssertNil(old.flameHome, "a config without the key decodes to nil")
    }

    func testASpotKeepsItsDisplayAndFractions() throws {
        let home = try XCTUnwrap(DesktopFlameHome.make(point: DesktopPoint(x: 1440 + 960, y: 100 + 540), displays: [main, side]))
        XCTAssertEqual(home.displayID, "SIDE")
        XCTAssertEqual(home.x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(home.y, 0.5, accuracy: 0.0001)
        XCTAssertEqual(home.resolve(displays: [main, side]), DesktopPoint(x: 2400, y: 640))
    }

    func testAMissingDisplayMovesTheSpotToTheMainDisplayAtTheSameFractions() throws {
        let home = DesktopFlameHome(displayID: "GONE", x: 0.5, y: 0.5)
        let point = try XCTUnwrap(home.resolve(displays: [main]))
        XCTAssertEqual(point.x, 720, accuracy: 0.001)
        XCTAssertEqual(point.y, 437.5, accuracy: 0.001)
    }

    func testASmallerResolutionKeepsTheFlameInsideTheVisibleFrameWithRoomForTheLabel() throws {
        let corner = DesktopFlameHome(displayID: "MAIN", x: 1, y: 0)
        let small = DesktopFlameHome.Display(id: "MAIN", visible: DesktopRect(x: 0, y: 0, width: 800, height: 500), isMain: true)
        let point = try XCTUnwrap(corner.resolve(displays: [small]))
        XCTAssertEqual(point, DesktopFlamePosition.clamp(DesktopPoint(x: 800, y: 0), in: small.visible))
        XCTAssertGreaterThanOrEqual(point.y, DesktopStatusPlacement.labelRoom + 14)
        XCTAssertLessThanOrEqual(point.x, 800 - 4 - 12)
    }

    func testASpotUnderTheMenuBarIsClampedIntoTheVisibleFrame() throws {
        // The visible frame stops 25 pt below the top of a 900 pt display: the menu bar is outside it.
        let display = DesktopFlameHome.Display(id: "MAIN", visible: DesktopRect(x: 0, y: 0, width: 1440, height: 875), isMain: true)
        let top = DesktopFlameHome(displayID: "MAIN", x: 0.5, y: 1.4)
        let point = try XCTUnwrap(top.resolve(displays: [display]))
        XCTAssertLessThanOrEqual(point.y, 875 - 4 - 14)
    }

    func testNoDisplayGivesNoSpot() {
        XCTAssertNil(DesktopFlameHome(displayID: "MAIN", x: 0.5, y: 0.5).resolve(displays: []))
        XCTAssertNil(DesktopFlameHome.make(point: DesktopPoint(x: 1, y: 1), displays: []))
    }

    func testALayoutChangeResolvesTheSavedSpotAgain() throws {
        let home = DesktopFlameHome(displayID: "SIDE", x: 0.5, y: 0.5)
        XCTAssertEqual(try XCTUnwrap(home.resolve(displays: [main, side])).x, 2400, accuracy: 0.001)
        // The second display is unplugged: the spot moves to the main display and stays on it.
        let after = try XCTUnwrap(home.resolve(displays: [main]))
        XCTAssertTrue(main.visible.contains(after))
        // It is plugged in again: the spot goes back to it.
        XCTAssertEqual(try XCTUnwrap(home.resolve(displays: [main, side])).x, 2400, accuracy: 0.001)
    }

    func testTheLogLinesNameTheSpotAndTheReset() {
        XCTAssertEqual(DesktopFlameHome.movedLine(display: 2, point: DesktopPoint(x: 2400.4, y: 640.6)),
                       "Flame moved to a new resting spot: display 2, x 2400, y 641")
        XCTAssertEqual(DesktopFlameHome.resetLine, "Flame resting spot reset to beside the pet")
    }
}
