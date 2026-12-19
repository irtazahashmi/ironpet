import XCTest
@testable import IronPetCore

/// S262 and S263: which frames of the screen picture are sent.
final class DesktopFrameCheckTests: XCTestCase {
    private let stats = DesktopFrameCheck.Stats(width: 1280, height: 800)

    private func print(_ value: (Int, Int) -> UInt8) -> DesktopPixelPrint {
        var cells: [UInt8] = []
        for row in 0..<32 { for column in 0..<32 { cells.append(value(column, row)) } }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    func testOnlyACompleteStreamFrameIsAccepted() {
        XCTAssertTrue(DesktopFrameCheck.accept(status: .complete))
        for status in [DesktopFrameCheck.StreamStatus.idle, .blank, .suspended, .started, .stopped] {
            XCTAssertFalse(DesktopFrameCheck.accept(status: status), "\(status)")
        }
        XCTAssertEqual(DesktopFrameCheck.StreamStatus(rawValue: 0), .complete)
    }

    func testAnAllZeroAndAUniformGreyFrameAreBlank() {
        XCTAssertEqual(DesktopFrameCheck.usable(print: print { _, _ in 0 }, stats: stats, blanked: []).verdict, .blank)
        XCTAssertEqual(DesktopFrameCheck.usable(print: print { _, _ in 128 }, stats: stats, blanked: []).verdict, .blank)
    }

    func testAPictureAllPaintedOverIsUsableOnlyWhenItWasPaintedOnPurpose() {
        let all = [DesktopRect(x: 0, y: 0, width: Double(stats.width), height: Double(stats.height))]
        let black = print { _, _ in 0 }
        XCTAssertEqual(DesktopFrameCheck.usable(print: black, stats: stats, blanked: all).verdict, .usable)
        let wrong = DesktopFrameCheck.usable(print: black, stats: stats, blanked: all, onPurpose: false)
        XCTAssertEqual(wrong.verdict, .blank)
        XCTAssertEqual(wrong.blankedShare, 1)
    }

    func testAPictureAllPaintedByMistakeRunsTheRetakeAndTheOneShotThenGivesNoPicture() {
        let all = [DesktopRect(x: 0, y: 0, width: Double(stats.width), height: Double(stats.height))]
        let shot = DesktopFrameShot(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), print: print { _, _ in 0 })
        var sources: [DesktopFrameSource] = []
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: all, onPurpose: false) { source in sources.append(source); return shot }
        XCTAssertNil(outcome.picture)
        XCTAssertEqual(sources.last, .oneShot)
        XCTAssertEqual(sources.count, DesktopFrameRetake.retakes + 2)
    }

    func testAPrintWithASpreadUnderFourAndNoEdgeIsBlank() {
        XCTAssertEqual(DesktopFrameCheck.usable(print: print { column, _ in column < 16 ? 100 : 101 }, stats: stats, blanked: []).verdict, .blank)
    }

    func testContentIsUsable() {
        let content = print { column, row in (column + row) % 7 == 0 ? 220 : 40 }
        XCTAssertEqual(DesktopFrameCheck.usable(print: content, stats: stats, blanked: []).verdict, .usable)
    }

    func testADarkModeWindowIsUsable() {
        let dark = print { column, row in (row == 10 || row == 20) && column > 4 && column < 28 ? 0xD0 : 0x1E }
        XCTAssertEqual(DesktopFrameCheck.usable(print: dark, stats: stats, blanked: []).verdict, .usable)
    }

    func testAFrameThatIsBlackOnlyInsideTheBlankedRectsIsNotBlank() {
        // The left half is painted on purpose. The right half has content.
        let frame = print { column, row in column < 16 ? 0 : ((column + row) % 3 == 0 ? 200 : 60) }
        let judged = DesktopFrameCheck.usable(print: frame, stats: stats, blanked: [DesktopRect(x: 0, y: 0, width: 640, height: 800)])
        XCTAssertEqual(judged.verdict, .usable)
        XCTAssertEqual(judged.blankedShare, 0.5, accuracy: 0.05)
    }

    func testBlankIsJudgedOutsideTheBlankedRects() {
        // Content sits only inside the blanked rect, so the rest is blank.
        let frame = print { column, _ in column < 16 ? 220 : 0 }
        let judged = DesktopFrameCheck.usable(print: frame, stats: stats, blanked: [DesktopRect(x: 0, y: 0, width: 640, height: 800)])
        XCTAssertEqual(judged.verdict, .blank)
    }

    func testAWhollyHiddenPictureHasNothingToJudge() {
        let judged = DesktopFrameCheck.usable(print: print { _, _ in 0 }, stats: stats, blanked: [DesktopRect(x: 0, y: 0, width: 1280, height: 800)])
        XCTAssertEqual(judged.verdict, .usable)
        XCTAssertEqual(judged.blankedShare, 1, accuracy: 0.001)
    }

    // MARK: S263

    private func shot(_ print: DesktopPixelPrint?) -> DesktopFrameShot {
        DesktopFrameShot(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg", width: 1280, height: 800), print: print)
    }

    private var blank: DesktopPixelPrint { print { _, _ in 0 } }
    private var good: DesktopPixelPrint { print { column, row in (column + row) % 5 == 0 ? 220 : 40 } }

    func testABlankFrameIsTakenAgainTwiceThenOneShotIsUsed() {
        var takes: [DesktopFrameSource] = []
        var sleeps: [TimeInterval] = []
        let outcome = DesktopFrameRetake(sleep: { sleeps.append($0) }).run(stats: stats, blanked: []) { source in
            takes.append(source)
            return source == .oneShot ? shot(good) : shot(blank)
        }
        XCTAssertEqual(takes, [.stream, .stream, .stream, .oneShot])
        XCTAssertEqual(sleeps, [0.2, 0.2])
        XCTAssertNotNil(outcome.picture)
        XCTAssertEqual(outcome.log, ["Dropped a blank screen frame (reason: blank), retake 1", "Dropped a blank screen frame (reason: blank), retake 2",
                                     "Dropped a blank screen frame (reason: blank), no retake left", "Used a one-shot capture"])
    }

    func testAGoodRetakeEndsItWithOneDropLine() {
        var count = 0
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: []) { _ in
            count += 1
            return count == 1 ? nil : shot(good)
        }
        XCTAssertNotNil(outcome.picture)
        XCTAssertEqual(outcome.log, ["Dropped a blank screen frame (reason: incomplete), retake 1"])
    }

    func testAGoodFirstFrameLogsNothing() {
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: []) { _ in shot(good) }
        XCTAssertNotNil(outcome.picture)
        XCTAssertTrue(outcome.log.isEmpty)
    }

    func testWhenEveryCaptureIsBlankThereIsNoPictureAndTheLogSaysTheTextWasSent() {
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: []) { _ in shot(blank) }
        XCTAssertNil(outcome.picture)
        XCTAssertEqual(outcome.log.last, "No usable picture, sent the window's text")
    }

    func testAFrameWithNoPrintIsTrusted() {
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: []) { _ in shot(nil) }
        XCTAssertNotNil(outcome.picture)
    }
}
