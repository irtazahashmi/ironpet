import XCTest
@testable import IronPetCore

/// CHANGE57: the difference of two prints over the front window only (round 11's test 17 and round 5's test 4).
final class DesktopPrintRegionTests: XCTestCase {
    /// A 20 x 10 print of a 2000 x 1000 point display: each cell is 100 x 100 points.
    private let display = DesktopRect(x: 0, y: 0, width: 2_000, height: 1_000)
    private let window = DesktopRect(x: 0, y: 0, width: 1_000, height: 1_000)
    private func print(_ changes: [(Int, Int, UInt8)] = []) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 100, count: 200)
        for (column, row, value) in changes { cells[row * 20 + column] = value }
        return DesktopPixelPrint(width: 20, height: 10, cells: cells)
    }

    /// S750: a game's board moves inside the window.
    func testAChangeInsideTheWindowCounts() {
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 200)]), inside: window, display: display, pointer: nil, masked: []), true)
    }

    /// S751: a clock outside the window, or a list that did not move, is not a change of the window.
    func testAChangeOutsideTheWindowDoesNot() {
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(15, 4, 200)]), inside: window, display: display, pointer: nil, masked: []), false)
    }

    func testGreyNoiseBelowTheStepDoesNot() {
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 104)]), inside: window, display: display, pointer: nil, masked: []), false)
    }

    func testThePointerBoxAndMaskedWindowsAreLeftOut() {
        let moved = print([(3, 4, 200)])
        // The cell at column 3, row 4 is the points 300 to 400, 400 to 500: its centre is (350, 450).
        XCTAssertEqual(DesktopPixelPrint.changed(print(), moved, inside: window, display: display, pointer: DesktopPoint(x: 340, y: 440), masked: []), false)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), moved, inside: window, display: display, pointer: nil,
                                                 masked: [DesktopRect(x: 300, y: 400, width: 100, height: 100)]), false)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), moved, inside: window, display: display, pointer: DesktopPoint(x: 900, y: 900), masked: []), true)
    }

    /// S752: the working region replaces the window.
    func testTheWorkingRegionIsUsedWhenItIsGiven() {
        let board = DesktopRect(x: 600, y: 500, width: 200, height: 200)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 200)]), inside: board, display: display, pointer: nil, masked: []), false)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(6, 5, 200)]), inside: board, display: display, pointer: nil, masked: []), true)
    }

    func testPrintsOfAnotherSizeOrAnEmptyRegionGiveNoAnswer() {
        let other = DesktopPixelPrint(width: 10, height: 10, cells: [UInt8](repeating: 100, count: 100))
        XCTAssertNil(DesktopPixelPrint.changed(print(), other, inside: window, display: display, pointer: nil, masked: []))
        XCTAssertNil(DesktopPixelPrint.changed(print(), print(), inside: DesktopRect(x: 5_000, y: 0, width: 100, height: 100), display: display, pointer: nil, masked: []))
    }

    /// Bench round 14, test 17: ironpet keeps a window as large as the display (the overlay the flame flies in). Masked, it hid every
    /// cell, the compare gave no answer and the game's turns counted as no change. A mask that covers most of the region is no mask.
    func testAnOwnWindowAsLargeAsTheRegionIsNotMasked() {
        let overlay = DesktopRect(x: 0, y: 0, width: 2_000, height: 1_000)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 200)]), inside: window, display: display, pointer: nil, masked: [overlay]), true)
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 100)]), inside: window, display: display, pointer: nil, masked: [overlay]), false)
        // A small own window still hides what is under it.
        XCTAssertEqual(DesktopPixelPrint.changed(print(), print([(3, 4, 200)]), inside: window, display: display, pointer: nil,
                                                 masked: [overlay, DesktopRect(x: 300, y: 400, width: 100, height: 100)]), false)
    }
}
