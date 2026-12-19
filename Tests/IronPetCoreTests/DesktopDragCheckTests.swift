import XCTest
@testable import IronPetCore

/// S459: what a drag changed, from the element frame and the prints around the two ends.
final class DesktopDragCheckTests: XCTestCase {
    private let display = DesktopRect(x: 0, y: 0, width: 3200, height: 3200)
    private let start = DesktopPoint(x: 500, y: 500)
    private let end = DesktopPoint(x: 2500, y: 1500)

    private func print(_ patch: [(Int, Int, UInt8)] = []) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 100, count: 32 * 32)
        for (column, row, value) in patch { cells[row * 32 + column] = value }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    func testAnIdenticalPictureAndAnUnmovedElementIsNoEffect() {
        let frame = DesktopRect(x: 10, y: 10, width: 100, height: 20)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: frame, elementAfter: frame, before: print(), after: print(), display: display, start: start, end: end), .noEffect)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print(), display: display, start: start, end: end), .noEffect)
    }

    func testAnUnmovedElementAloneProvesNothing() {
        let frame = DesktopRect(x: 10, y: 10, width: 100, height: 20)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: frame, elementAfter: frame, before: nil, after: nil, display: display, start: start, end: end), .unknown)
    }

    func testAMovedElementIsAChange() {
        let before = DesktopRect(x: 10, y: 10, width: 100, height: 20)
        let after = DesktopRect(x: 210, y: 10, width: 100, height: 20)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: before, elementAfter: after, before: nil, after: nil, display: display, start: start, end: end), .changed(DesktopDragCheck.elementMovedText))
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: before, elementAfter: nil, before: nil, after: nil, display: display, start: start, end: end), .changed(DesktopDragCheck.elementMovedText))
    }

    func testAChangeAtTheEndPointOrNextToItCounts() {
        // The end point is in cell (25, 15); a change in the cell next to it counts, one far away does not.
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print([(26, 15, 200)]), display: display, start: start, end: end),
                       .changed(DesktopDragCheck.movedText))
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print([(5, 28, 200)]), display: display, start: start, end: end), .noEffect)
    }

    func testAChangeAtTheStartPointCountsAndNamesTheStart() {
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print([(5, 5, 20)]), display: display, start: start, end: end),
                       .changed(DesktopDragCheck.movedStartText))
    }

    func testASmallChangeUnderTheStepIsNoise() {
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print([(25, 15, 105)]), display: display, start: start, end: end), .noEffect)
    }

    func testACellInsideAMaskedWindowNeverCounts() {
        let hidden = DesktopRect(x: 2400, y: 1400, width: 400, height: 400)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: print([(25, 15, 250), (24, 14, 250), (26, 16, 250), (24, 15, 250), (26, 15, 250), (25, 14, 250), (25, 16, 250), (24, 16, 250), (26, 14, 250)]),
                                              display: display, start: start, end: end, masked: [hidden]), .noEffect)
    }

    func testWithNothingToCompareTheCheckSaysUnknown() {
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: nil, after: print(), display: display, start: start, end: end), .unknown)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: nil, elementAfter: nil, before: print(), after: DesktopPixelPrint(width: 16, height: 16, cells: [UInt8](repeating: 0, count: 256)), display: display, start: start, end: end), .unknown)
    }

    /// S468
    func testASavedFrameAfterADragCarriesTheDragCheck() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dragcheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let saver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        var facts = DesktopFrameFacts(app: "Calendar", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
        facts.dragCheck = "no effect"
        facts.clickOwner = "Calendar (com.apple.iCal)"
        let name = try XCTUnwrap(saver.save(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), facts: facts, screenBlock: "", task: "20261219-003000", step: 1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name + ".json"))) as? [String: Any])
        XCTAssertEqual(object["dragCheck"] as? String, "no effect")
        XCTAssertEqual(object["clickOwner"] as? String, "Calendar (com.apple.iCal)")
    }
}
