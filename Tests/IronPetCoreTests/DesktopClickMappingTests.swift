import XCTest
@testable import IronPetCore

/// Clicks that missed in Calendar on a display with scale 1 (S121 to S124).
final class DesktopClickMappingTests: XCTestCase {
    private let window = DesktopRect(x: 194, y: 131, width: 1844, height: 1244)

    func testTheCaptureAsksForTheWindowsOwnPixels() {
        let one = DesktopShotFill.pixelSize(contentWidth: 1844, contentHeight: 1244, pointPixelScale: 1)
        XCTAssertEqual(one.width, 1844)
        XCTAssertEqual(one.height, 1244)
        let two = DesktopShotFill.pixelSize(contentWidth: 1844, contentHeight: 1244, pointPixelScale: 2)
        XCTAssertEqual(two.width, 3688)
        XCTAssertEqual(two.height, 2488)
        XCTAssertEqual(DesktopShotFill.pixelSize(contentWidth: 100, contentHeight: 50, pointPixelScale: 0).width, 100, "no scale means 1")
    }

    func testAPixelLandsOnTheSamePointAtScale1AndScale2() throws {
        let one = try XCTUnwrap(DesktopShotMap(pixelWidth: 1844, pixelHeight: 1244, window: window))
        let two = try XCTUnwrap(DesktopShotMap(pixelWidth: 3688, pixelHeight: 2488, window: window))
        let a = one.screenPoint(x: 465, y: 305), b = two.screenPoint(x: 930, y: 610)
        XCTAssertEqual(a.x, 659, accuracy: 0.01)
        XCTAssertEqual(a.y, 436, accuracy: 0.01)
        XCTAssertEqual(a.x, b.x, accuracy: 0.01)
        XCTAssertEqual(a.y, b.y, accuracy: 0.01)
    }

    func testHisNumbersTheOldPictureHalvedTheDistance() throws {
        // The old 2x request on his scale 1 display: the window drawn in the top-left quarter of a 3688 wide capture, then reduced to 1600.
        // Treating that picture as the whole window put pixel (465, 305) at (729.9, 482.6). The window really covered 800 of its 1600 pixels.
        let wrong = try XCTUnwrap(DesktopShotMap(pixelWidth: 1600, pixelHeight: 1079, window: window)).screenPoint(x: 465, y: 305)
        XCTAssertEqual(wrong.x, 729.9, accuracy: 0.1)
        XCTAssertEqual(wrong.y, 482.6, accuracy: 0.1)
        let scale = 1600.0 / 3688.0
        XCTAssertEqual(194 + 465 / scale, 1266, accuracy: 1, "where the Gym event really was")
        XCTAssertEqual(131 + 305 / scale, 834, accuracy: 1)
    }

    func testTheWhatsAppNumbersFromTheSameBug() throws {
        // Window (0,31) 3440 x 1409, picture 1600 x 655 with the window in its top-left 800 x 328.
        let frame = DesktopRect(x: 0, y: 31, width: 3440, height: 1409)
        let wrong = try XCTUnwrap(DesktopShotMap(pixelWidth: 1600, pixelHeight: 655, window: frame)).screenPoint(x: 160, y: 282)
        XCTAssertEqual(wrong.x, 344, accuracy: 0.1)
        XCTAssertEqual(wrong.y, 637.6, accuracy: 0.1, "another contact's row")
        let scale = 800.0 / 3440.0
        XCTAssertEqual(160 / scale, 688, accuracy: 1)
        XCTAssertEqual(31 + 282 / scale, 1244, accuracy: 1, "the message bubble")
        XCTAssertFalse(DesktopShotFill.fills(width: 1600, height: 655) { x, y in x < 800 && y < 328 })
    }

    func testAPictureTheWindowDoesNotFillIsRefused() {
        // 1600 x 1079, with window pixels only in the top-left 800 x 540.
        XCTAssertFalse(DesktopShotFill.fills(width: 1600, height: 1079) { x, y in x < 800 && y < 540 })
        XCTAssertTrue(DesktopShotFill.fills(width: 1600, height: 1079) { _, _ in true })
        XCTAssertTrue(DesktopShotFill.fills(width: 1844, height: 1244) { x, y in !(x < 6 && y < 6) }, "rounded corners are fine")
    }

    func testALandingOnAContainerIsSaidToTheModel() throws {
        let note = try XCTUnwrap(DesktopLanding.note(role: "List", name: "Tuesday", found: true))
        XCTAssertTrue(note.contains("list \"Tuesday\""))
        XCTAssertTrue(note.contains("Do not repeat the same pixel"))
        XCTAssertNotNil(DesktopLanding.note(role: "AXGroup", name: "", found: true))
        XCTAssertNil(DesktopLanding.note(role: "Button", name: "Save", found: true))
        XCTAssertNil(DesktopLanding.note(role: "StaticText", name: "Gym", found: true))
        XCTAssertNil(DesktopLanding.note(role: "", name: "", found: false))
    }

    // MARK: The tree keeps the content (S123)

    private func calendar(days: Int) -> AXNode {
        let grid = AXNode(role: "Group", children: (0..<days).map { AXNode(role: "StaticText", value: "\(($0 % 31) + 1)") })
        let events = AXNode(role: "Group", children: [
            AXNode(role: "StaticText", value: "Gym. Starts on 17. December 2026 at 12:30 and ends at 13:30."),
            AXNode(role: "StaticText", value: "Lunch with Nora. Starts on 18. December 2026 at 12:00 and ends at 13:00."),
        ])
        return AXNode(role: "Window", children: [AXNode(role: "Group", children: [grid, grid, grid, events])])
    }

    func testEventsStillListAfterTwoHundredDayNumbers() {
        let rendered = DesktopTreeText.render(calendar(days: 84), app: "Calendar", window: "Dec", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("Gym. Starts on 17. December 2026 at 12:30"), "the event reaches the model")
        XCTAssertTrue(rendered.text.contains("Lunch with Nora"))
        let gym = rendered.items.values.first { $0.label.hasPrefix("Gym.") }
        XCTAssertNotNil(gym, "with an id, so it can be pressed or dragged")
        XCTAssertTrue(rendered.text.contains("bare numbers left out"))
    }

    func testOneContainerCannotUseUpTheStaticTextOfTheOthers() {
        let words = AXNode(role: "Group", children: (0..<200).map { AXNode(role: "StaticText", value: "word number \($0) in a long list") })
        let after = AXNode(role: "Group", children: [AXNode(role: "StaticText", value: "The important line after the long list")])
        let rendered = DesktopTreeText.render(AXNode(role: "Window", children: [words, after]), app: "A", window: "", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("The important line after the long list"))
    }

    func testSmallNumberGroupsAreKept() {
        let few = AXNode(role: "Group", children: (1...3).map { AXNode(role: "StaticText", value: "\($0)") })
        let rendered = DesktopTreeText.render(AXNode(role: "Window", children: [few]), app: "A", window: "", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("\"2\""), "three numbers may be a count or a rating, so they stay")
    }

    func testATextDroppedForTheCapIsSaidToBeTrimmed() {
        let words = AXNode(role: "Group", children: (0..<60).map { AXNode(role: "StaticText", value: "line \($0) of the list") })
        let rendered = DesktopTreeText.render(AXNode(role: "Window", children: [words]), app: "A", window: "", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("(tree trimmed)"))
    }
}
