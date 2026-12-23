import AppKit
import SwiftUI
import XCTest
import IronPetCore
@testable import IronPet

@MainActor
final class DesktopMessageCloseTests: XCTestCase {
    // S24
    func testTheMessagePadAndItsCloseAreaAreWorkedOutByHand() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // Text 300 by 64: the pad is 368 by 100, centred, its centre 270 up from the bottom (30 % of 900).
        let frame = DesktopInk.messageFrame(textSize: CGSize(width: 300, height: 64), in: bounds)
        XCTAssertEqual(frame, CGRect(x: 536, y: 220, width: 368, height: 100))
        let area = DesktopInk.messageCloseArea(frame)
        XCTAssertEqual(area, CGRect(x: 528, y: 212, width: 384, height: 116))
        // 24 by 24, centred 16 in from the top right corner (904, 320): centre (888, 304).
        XCTAssertEqual(DesktopInk.messageCloseButton(frame), CGRect(x: 876, y: 292, width: 24, height: 24))
        XCTAssertTrue(area.contains(CGPoint(x: 528, y: 212)))
        XCTAssertFalse(area.contains(CGPoint(x: 527, y: 250)))
        XCTAssertFalse(area.contains(CGPoint(x: 912, y: 250)))
        XCTAssertFalse(area.contains(CGPoint(x: 700, y: 211)))
        XCTAssertFalse(area.contains(CGPoint(x: 700, y: 328)))
    }

    func testALongTextIsCappedTwentyPointsShortOfTheEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = DesktopInk.messageFrame(textSize: CGSize(width: 5000, height: 64), in: bounds)
        XCTAssertEqual(frame.width, 1400)
        XCTAssertEqual(frame.minX, 20)
    }

    // S26
    func testClosingTheMessageKeepsTheMarksOrEndsTheInk() throws {
        try CISkip.unlessLocal()
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let ink = DesktopInk()
        let box = DesktopDrawShape(kind: .box, rect: DesktopRect(x: 100, y: 100, width: 200, height: 100))
        ink.show(shapes: [box], message: "Change the font", frontWindow: DesktopRect(x: 50, y: 50, width: 400, height: 300))
        XCTAssertTrue(ink.showsMessage)
        XCTAssertTrue(ink.isShowing)
        XCTAssertTrue(ink.closeMessage(), "the box is left")
        XCTAssertFalse(ink.showsMessage)
        XCTAssertTrue(ink.isShowing)
        XCTAssertTrue(ink.panelsIgnoreMouse)
        ink.clear()

        let alone = DesktopInk()
        alone.show(shapes: [], message: "Look here", frontWindow: DesktopRect(x: 50, y: 50, width: 400, height: 300))
        XCTAssertTrue(alone.showsMessage)
        XCTAssertFalse(alone.closeMessage(), "only the message was up")
        XCTAssertFalse(alone.showsMessage)
        XCTAssertFalse(alone.isShowing)
        XCTAssertTrue(alone.panelsIgnoreMouse)
        XCTAssertFalse(alone.anyPanelVisible)
    }

    // S27
    func testTheCardKeepsItsSizeWhetherOrNotTheXShows() {
        let cards: [DesktopCard] = [.approval("Delete this file?"), .approval("Send this to Nora?"), .question("Which Nora do you mean?"),
                                    .failure("The window closed before the step ran.", offersSettings: false),
                                    .failure("There is no Anthropic key. Add one in Settings, under the built-in agent.", offersSettings: true)]
        for card in cards {
            let plain = NSHostingView(rootView: DesktopCardView(card: card, closeHovered: false)).fittingSize
            let hovered = NSHostingView(rootView: DesktopCardView(card: card, closeHovered: true)).fittingSize
            XCTAssertEqual(plain, hovered, "\(card.kind): the card does not jump on hover")
            XCTAssertEqual(plain.width, DesktopCard.width)
        }
    }

    // S28
    func testClosingACardHidesItAtOnceAndTellsTheModelOnce() throws {
        try CISkip.unlessLocal()
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let model = DesktopAvatarModel()
        var closed = 0
        model.onCloseCard = { closed += 1 }
        let panel = DesktopCardPanel(model: model)
        panel.present(.question("Which Nora do you mean?"), near: CGRect(x: 600, y: 400, width: 40, height: 40))
        XCTAssertTrue(panel.isVisible)
        let ignoring = panel.panel.ignoresMouseEvents
        panel.close()
        XCTAssertFalse(panel.panel.isVisible, "no 0.2 s fade")
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(panel.panel.ignoresMouseEvents, ignoring, "the card always takes clicks")
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(panel.pointerInside, "the pointer area is stopped")
    }
}
