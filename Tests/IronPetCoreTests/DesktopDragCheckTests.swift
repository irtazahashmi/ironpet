import XCTest
@testable import IronPetCore

/// S459, S515 to S519: what a drag changed, from the element frame and two captures of the drag's path box.
final class DesktopDragCheckTests: XCTestCase {
    private let box = DesktopRect(x: 100, y: 100, width: 400, height: 200)
    private let now = Date()

    private func crop(fresh: Bool = true, paint: ((inout [UInt8], Int, Int) -> Void)? = nil) -> DesktopCrop {
        var pixels = [UInt8](repeating: 100, count: 400 * 200 * 4)
        paint?(&pixels, 400, 200)
        return DesktopCrop(rect: box, width: 400, height: 200, pixels: pixels, capturedAt: fresh ? now : now.addingTimeInterval(-30))
    }

    private func dot(_ pixels: inout [UInt8], _ width: Int, _ x: Int, _ y: Int, value: UInt8 = 250) {
        let index = (y * width + x) * 4
        pixels[index] = value; pixels[index + 1] = value; pixels[index + 2] = value
    }

    /// An ellipse outline of 2 px, about 0.5 % of the box.
    private func ellipse(_ pixels: inout [UInt8], _ width: Int, _ height: Int) {
        for degree in 0..<720 {
            let angle = Double(degree) * .pi / 360
            let x = Int(Double(width) / 2 + cos(angle) * 150), y = Int(Double(height) / 2 + sin(angle) * 70)
            dot(&pixels, width, x, y); dot(&pixels, width, x + 1, y)
        }
    }

    /// S515
    func testAThinStrokeInsideTheBoxIsAChange() {
        let verdict = DesktopDragCheck.judge(before: crop(), after: crop(paint: ellipse), box: box, fresh: true)
        XCTAssertEqual(verdict, .changed(DesktopDragCheck.changedText))
    }

    func testAnUnchangedFreshBoxIsNoEffectOnlyWhenItIsVisible() {
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: crop(), box: box, fresh: true), .noEffect)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: crop(), box: box, fresh: false), .cannotTell, "a stale capture proves nothing")
        // Half the box is covered by a window that is left out of the comparison.
        let half = DesktopRect(x: 100, y: 100, width: 200, height: 200)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: crop(), box: box, masked: [half], fresh: true), .cannotTell)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: crop(), box: box, covered: [half], fresh: true), .cannotTell)
        // 5 % hidden is still enough to say.
        let sliver = DesktopRect(x: 100, y: 100, width: 20, height: 200)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: crop(), box: box, masked: [sliver], fresh: true), .noEffect)
    }

    /// S517
    func testAMissingOrMismatchedCaptureIsCannotTellNeverNoEffect() {
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: nil, box: box, fresh: false), .cannotTell)
        XCTAssertEqual(DesktopDragCheck.judge(before: nil, after: crop(), box: box, fresh: true), .cannotTell)
        let small = DesktopCrop(rect: box, width: 100, height: 50, grey: 100, capturedAt: now)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: small, box: box, fresh: true), .cannotTell)
    }

    func testAChangeInAMaskedWindowNeverCounts() {
        let hidden = DesktopRect(x: 200, y: 150, width: 40, height: 40)
        let after = crop { pixels, width, _ in
            for y in 50..<90 { for x in 100..<140 { self.dot(&pixels, width, x, y) } }
        }
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: after, box: box, masked: [hidden], fresh: true), .noEffect)
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: after, box: box, fresh: true), .changed(DesktopDragCheck.changedText))
    }

    func testASmallChangeUnderTheStepOrTheMinimumIsNoise() {
        let faint = crop { pixels, width, _ in for y in 50..<150 { for x in 100..<200 { self.dot(&pixels, width, x, y, value: 110) } } }
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: faint, box: box, fresh: true), .noEffect, "10 grey levels is under 24")
        let few = crop { pixels, width, _ in for x in 100..<120 { self.dot(&pixels, width, x, 50) } }
        XCTAssertEqual(DesktopDragCheck.judge(before: crop(), after: few, box: box, fresh: true), .noEffect, "20 pixels is under 30")
    }

    func testAMovedElementIsAChangeAndAnUnmovedOneProvesNothing() {
        let before = DesktopRect(x: 10, y: 10, width: 100, height: 20)
        let moved = DesktopRect(x: 210, y: 10, width: 100, height: 20)
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: before, elementAfter: moved, before: nil, after: nil, box: box, fresh: false), .changed(DesktopDragCheck.elementMovedText))
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: before, elementAfter: nil, before: nil, after: nil, box: box, fresh: false), .changed(DesktopDragCheck.elementMovedText))
        XCTAssertEqual(DesktopDragCheck.judge(elementBefore: before, elementAfter: before, before: nil, after: nil, box: box, fresh: false), .cannotTell)
    }

    /// S519
    func testTheVerdictTexts() {
        XCTAssertEqual(DesktopDragCheck.changedText, "The drag changed the picture along its path. Look at the picture to check it is what you meant.")
        XCTAssertEqual(DesktopDragCheck.cannotTellText, "ironpet could not tell whether the drag did anything. Look at the picture and decide.")
        XCTAssertTrue(DesktopDragCheck.noEffectText.hasPrefix(DesktopDragCheck.noEffectMarker))
        XCTAssertFalse(DesktopDragCheck.cannotTellText.contains(DesktopDragCheck.noEffectMarker), "cannot tell is never no effect")
    }

    /// S518: the box of a drag holds an ellipse that touches neither corner.
    func testTheBoxOfADragIsItsPointsGrownBy24() {
        let box = DesktopDragCheck.box(of: [DesktopPoint(x: 100, y: 200), DesktopPoint(x: 300, y: 150), DesktopPoint(x: 250, y: 400)])
        XCTAssertEqual(box, DesktopRect(x: 76, y: 126, width: 248, height: 298))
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

    /// S527: a drag step's JSON records the path box, the verdict, the changed share and the capture times.
    func testASavedFrameAfterADragCarriesTheBoxTheVerdictTheShareAndTheTimes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dragdetail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let saver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        var facts = DesktopFrameFacts(app: "Excalidraw", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
        facts.dragCheck = "changed"
        let before = Date(timeIntervalSince1970: 1_000), after = Date(timeIntervalSince1970: 1_002)
        facts.dragDetail = DesktopDragDetail(box: DesktopRect(x: 76, y: 126, width: 248, height: 298), verdict: "changed", changedShare: 0.017, changedPixels: 1_250,
                                             visibleShare: 1, points: 5, beforeAt: before, afterAt: after, upAt: Date(timeIntervalSince1970: 1_001))
        let name = try XCTUnwrap(saver.save(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), facts: facts, screenBlock: "", task: "20261219-110000", step: 1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(name + ".json"))) as? [String: Any])
        let detail = try XCTUnwrap(object["dragDetail"] as? [String: Any])
        XCTAssertEqual(detail["boxX"] as? Double, 76)
        XCTAssertEqual(detail["boxWidth"] as? Double, 248)
        XCTAssertEqual(detail["verdict"] as? String, "changed")
        XCTAssertEqual(detail["changedShare"] as? Double, 0.017)
        XCTAssertEqual(detail["points"] as? Int, 5)
        XCTAssertNotNil(detail["beforeAt"])
        XCTAssertNotNil(detail["afterAt"])
    }
}
