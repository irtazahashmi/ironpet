import XCTest
@testable import IronPetCore

/// The current screen of the helper's model: the pixel map (S137), the element list (S138), the screen text (S139), the settle wait
/// (S140), the stream policy (S141) and the blanking (S144).
@MainActor
final class DesktopScreenPictureTests: XCTestCase {
    /// An image limit with a 1,280 px long edge and no patch limit, so these tests pin the pixel map and not the table.
    private static let fixedWidth = DesktopImageLimit(name: "test-1280", maxLongEdge: 1_280, maxPatches: 1_000_000, patch: 28, tokensPerPatch: 1)

    private func map(_ frame: DesktopRect, number: Int = 1, count: Int = 1) -> DesktopPictureMap {
        let size = DesktopPictureMap.pictureSize(display: frame, limit: Self.fixedWidth)
        return DesktopPictureMap(display: frame, displayNumber: number, displayCount: count, width: size.width, height: size.height)
    }

    // MARK: S137

    func testANonRetinaDisplayMapsPixelsAndPoints() async {
        let frame = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let size = DesktopPictureMap.pictureSize(display: frame, limit: Self.fixedWidth)
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 800)
        let map = map(frame)
        XCTAssertEqual(map.point(x: 640, y: 400), DesktopPoint(x: 720, y: 450))
        let pixel = map.pixel(of: DesktopPoint(x: 720, y: 450))
        XCTAssertEqual(pixel?.x, 640)
        XCTAssertEqual(pixel?.y, 400)
    }

    func testARetinaDisplayGivesTheSamePictureAndPointsAsTheSamePointSizeAtScaleOne() async {
        let frame = DesktopRect(x: 0, y: 0, width: 1512, height: 982)
        let size = DesktopPictureMap.pictureSize(display: frame, limit: Self.fixedWidth)
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 831)
        let map = map(frame)
        XCTAssertEqual(map.point(x: 1280, y: 831), DesktopPoint(x: 1512, y: 982))
        // The frame is in points whatever the backing scale: the map never sees the native pixel size.
        XCTAssertEqual(DesktopPictureMap.pictureSize(display: frame, limit: Self.fixedWidth).width, DesktopPictureMap.pictureSize(display: DesktopRect(x: 0, y: 0, width: 1512, height: 982), limit: Self.fixedWidth).width)
    }

    func testASecondDisplayLeftOfTheMainOne() async {
        let frame = DesktopRect(x: -1920, y: -300, width: 1920, height: 1080)
        let size = DesktopPictureMap.pictureSize(display: frame, limit: Self.fixedWidth)
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 720)
        let map = map(frame, number: 2, count: 2)
        XCTAssertEqual(map.point(x: 0, y: 0), DesktopPoint(x: -1920, y: -300))
        XCTAssertEqual(map.point(x: 640, y: 360), DesktopPoint(x: -960, y: 240))
    }

    func testASmallDisplayIsNeverUpscaledAndAPortraitOneIsScaled() async {
        let small = DesktopPictureMap.pictureSize(display: DesktopRect(x: 0, y: 0, width: 1024, height: 768), limit: Self.fixedWidth)
        XCTAssertEqual(small.width, 1024)
        XCTAssertEqual(small.height, 768)
        let portrait = DesktopPictureMap.pictureSize(display: DesktopRect(x: 0, y: 0, width: 1080, height: 1920), limit: Self.fixedWidth)
        XCTAssertEqual(portrait.width, 720)
        XCTAssertEqual(portrait.height, 1280)
        let smallMap = map(DesktopRect(x: 100, y: 50, width: 1024, height: 768))
        XCTAssertEqual(smallMap.point(x: 10, y: 20), DesktopPoint(x: 110, y: 70))
    }

    func testAPixelOutsideThePictureGivesNilAndRoundTripsStayWithinAPoint() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertNil(map.point(x: 1281, y: 10))
        XCTAssertNil(map.point(x: -1, y: 10))
        XCTAssertTrue(map.outsideText.contains("1280 by 800"))
        for x in stride(from: 0.0, through: 1440, by: 97) {
            for y in stride(from: 0.0, through: 900, by: 83) {
                let pixel = try? XCTUnwrap(map.pixel(of: DesktopPoint(x: x, y: y)))
                let back = map.point(x: Double(pixel?.x ?? 0), y: Double(pixel?.y ?? 0))
                XCTAssertLessThanOrEqual(abs((back?.x ?? 9_999) - x), 1.0)
                XCTAssertLessThanOrEqual(abs((back?.y ?? 9_999) - y), 1.0)
            }
        }
    }

    // MARK: S144

    func testBlankingRoundsOutwardClipsAndDropsOtherDisplays() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1440, height: 900))
        let rects = DesktopPictureBlanking.rects(windows: [DesktopRect(x: 100, y: 100, width: 400, height: 300),
                                                           DesktopRect(x: 1400, y: 850, width: 200, height: 200),
                                                           DesktopRect(x: -1600, y: 0, width: 800, height: 600)],
                                                 secure: [], map: map)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(rects[0], DesktopRect(x: 88, y: 88, width: 357, height: 268))
        XCTAssertEqual(rects[1].x + rects[1].width, 1280, "clipped at the right edge")
        XCTAssertEqual(rects[1].y + rects[1].height, 800, "clipped at the bottom edge")
    }

    // MARK: S138

    private func element(_ id: Int, _ role: String, _ label: String, x: Double, y: Double, secure: Bool = false, actionable: Bool = true) -> DesktopScreenElement {
        DesktopScreenElement(id: id, role: role, label: label, frame: DesktopRect(x: x, y: y, width: 40, height: 20), secure: secure, actionable: actionable)
    }

    func testTheElementListHasOneLinePerElementInReadingOrder() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1280, height: 800))
        let lines = DesktopScreenElements.list(items: [
            element(2, "AXButton", "Second", x: 300, y: 100),
            element(1, "AXButton", "Search", x: 600, y: 104),
            element(3, "AXTextField", "A very long label that goes on and on and on past forty characters", x: 100, y: 300),
            element(7, "AXTextField", "secret", x: 100, y: 500, secure: true),
            element(8, "AXButton", "Off display", x: 5_000, y: 100),
            element(9, "AXButton", "Hidden", x: 700, y: 700),
        ], map: map, blanked: [DesktopRect(x: 650, y: 650, width: 200, height: 100)])
        XCTAssertEqual(lines[0], "[2] button \"Second\" 320,110", "centres within 8 px are one row, left to right")
        XCTAssertEqual(lines[1], "[1] button \"Search\" 620,114")
        XCTAssertEqual(lines[2], "[3] textfield \"A very long label that goes on and on a…\" 120,310")
        XCTAssertTrue(lines[2].contains("…\""))
        XCTAssertEqual(lines[3], "[7] textfield (password)")
        XCTAssertEqual(lines.count, 4, "the off-display and the blanked element are left out")
    }

    /// S714: an element's AXHelp, which is where a tooltip's text lives, shows as `help "<text>"`.
    func testAnElementsHelpShowsAfterItsLabelCutAtEightyCharacters() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1280, height: 800))
        var key = element(4, "AXImage", "Passwords", x: 100, y: 100, actionable: false)
        key.help = "2314"
        var long = element(5, "AXButton", "Info", x: 300, y: 100)
        long.help = String(repeating: "x", count: 120)
        let lines = DesktopScreenElements.list(items: [key, long, element(6, "AXButton", "Plain", x: 500, y: 100)], map: map, blanked: [])
        XCTAssertEqual(lines[0], "[4] image \"Passwords\" help \"2314\" 120,110")
        XCTAssertEqual(lines[1], "[5] button \"Info\" help \"\(String(repeating: "x", count: 80))\" 320,110")
        XCTAssertEqual(lines[2], "[6] button \"Plain\" 520,110", "no help, no help part")
    }

    func testHelpIsShownOnlyWhenItIsNotEmptyAndDiffersFromTheTitleAndTheDescription() async {
        XCTAssertEqual(DesktopScreenElements.shownHelp("2314", title: "Passwords", description: nil), "2314")
        XCTAssertNil(DesktopScreenElements.shownHelp("  ", title: nil, description: nil))
        XCTAssertNil(DesktopScreenElements.shownHelp(nil, title: nil, description: nil))
        XCTAssertNil(DesktopScreenElements.shownHelp("Save", title: "save", description: nil), "same as the title, any case")
        XCTAssertNil(DesktopScreenElements.shownHelp("Save the file", title: nil, description: "Save the file"))
        XCTAssertEqual(DesktopScreenElements.shownHelp("a\n\"b\"", title: nil, description: nil), "a 'b'", "one line, no double quotes")
    }

    func testMoreThanFortyElementsKeepTheActionableOnesAndSayHowManyAreLeft() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1280, height: 800))
        var items: [DesktopScreenElement] = []
        for index in 0..<63 {
            items.append(element(index + 1, "AXButton", "B\(index)", x: Double((index % 9) * 100), y: Double((index / 9) * 100)))
        }
        for index in 0..<20 {
            items.append(element(200 + index, "AXStaticText", "text \(index)", x: Double(index * 50), y: 780, actionable: false))
        }
        let lines = DesktopScreenElements.list(items: items, map: map, blanked: [])
        XCTAssertEqual(lines.last, "(43 more: read_window lists them all)")
        XCTAssertEqual(lines.filter { $0.contains("statictext") }.count, 0, "actionable elements win")
        XCTAssertLessThanOrEqual(lines.dropLast().count, 40)
        XCTAssertLessThanOrEqual(lines.joined(separator: "\n").utf8.count, 2_000)
    }

    func testATreeOfThreeHundredElementsFitsTwoThousandBytes() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1280, height: 800))
        let items = (0..<300).map { element($0 + 1, "AXButton", "A fairly long button label number \($0)", x: Double(($0 % 30) * 40), y: Double(($0 / 30) * 70)) }
        let lines = DesktopScreenElements.list(items: items, map: map, blanked: [])
        XCTAssertLessThanOrEqual(lines.joined(separator: "\n").utf8.count, 2_000)
        XCTAssertTrue(lines.last?.hasSuffix("read_window lists them all)") == true)
    }

    // MARK: S139

    func testTheScreenTextOfASettledScreenIsWordForWord() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1440, height: 900), number: 1, count: 2)
        let text = DesktopScreenBlock.text(map: map, front: (app: "Safari", window: "YouTube"), pointer: .at(x: 512, y: 300), settle: .settled(after: 0.4),
                                          elements: ["[12] button \"Search\" 640,88"], failure: nil, listOn: true, pictureMissing: false)
        XCTAssertEqual(text, """
        Current screen after your last actions (settled after 0.4 s). Picture of display 1 of 2, 1280x800 pixels. click_at, hover and drag take pixels of this picture.
        Front: Safari, window "YouTube". Pointer at 512,300.
        Elements in the front window (id, role, label, centre in pixels):
        [12] button "Search" 640,88
        """)
    }

    func testTheScreenTextVariants() async {
        let map = map(DesktopRect(x: 0, y: 0, width: 1440, height: 900))
        let front = (app: "Safari", window: "YouTube")
        func text(settle: DesktopScreenBlock.Settle = .settled(after: 0.4), pointer: DesktopScreenBlock.PointerPlace = .unknown, failure: String? = nil,
                  listOn: Bool = true, missing: Bool = false) -> String {
            DesktopScreenBlock.text(map: map, front: front, pointer: pointer, settle: settle, elements: ["[1] button \"A\" 1,1"], failure: failure, listOn: listOn, pictureMissing: missing)
        }
        XCTAssertTrue(text(settle: .stillChanging(after: 1.5)).hasPrefix("Current screen after your last actions (still changing after 1.5 s)."))
        XCTAssertTrue(text(settle: .first).hasPrefix("Current screen. Picture of display 1 of 1, 1280x800 pixels."))
        XCTAssertFalse(text(settle: .first).contains("settled"))
        XCTAssertTrue(text(missing: true).contains("No picture: Screen Recording access is off. Work from the elements, read_window and element_at."))
        XCTAssertFalse(text(missing: true).contains("Picture of display"))
        XCTAssertTrue(text(listOn: false).contains("Element list off. read_window lists the elements and element_at names what is at a pixel."))
        XCTAssertFalse(text(listOn: false).contains("[1] button"))
        XCTAssertTrue(text(pointer: .otherDisplay).contains("Pointer is on another display."))
        let failed = text(failure: "could not read Safari's window.")
        XCTAssertTrue(failed.hasSuffix("could not read Safari's window."))
        XCTAssertFalse(failed.contains("Elements in the front window"))
    }

    // MARK: S140

    private final class Clock { var time = 0.0 }

    private func print(_ value: UInt8) -> DesktopPixelPrint { DesktopPixelPrint(width: 2, height: 2, cells: [value, 0, 0, 0]) }

    private func settle(_ clock: Clock) -> DesktopSettle {
        DesktopSettle(now: { clock.time }, sleep: { clock.time += $0 })
    }

    private func run(prints: @escaping (Double) -> DesktopPixelPrint?, stopAt: Double? = nil) async -> DesktopSettle.Result {
        let clock = Clock()
        return await settle(clock).run(sample: { prints(clock.time) }, stopped: { stopAt.map { clock.time >= $0 } ?? false })
    }

    func testAScreenThatNeverChangesSettlesAfterTheQuietTime() async {
        let result = await run { _ in self.print(10) }
        guard case .settled(let after) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertGreaterThanOrEqual(after, 0.4)
        XCTAssertLessThan(after, 0.6)
        XCTAssertFalse(result.changed)
    }

    func testAScreenThatStopsChangingSettlesQuietTimeAfterTheLastChange() async {
        let result = await run { time in self.print(time < 0.5 ? UInt8(min(255, 40 + Int(time * 100) * 20)) : 200) }
        guard case .settled(let after) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertGreaterThanOrEqual(after, 0.9)
        XCTAssertLessThan(after, 1.2)
        XCTAssertTrue(result.changed)
    }

    func testAScreenThatKeepsChangingEndsAtTheCap() async {
        // Content that moves across the screen: a different cell changes at every sample, so no cell flips often enough to be masked.
        let result = await run { time in
            let step = Int((time / 0.15).rounded())
            var cells = [UInt8](repeating: 0, count: 16)
            cells[step % 16] = UInt8(40 + step * 10)
            return DesktopPixelPrint(width: 4, height: 4, cells: cells)
        }
        XCTAssertEqual(result.outcome, .stillChanging)
        XCTAssertGreaterThan(result.elapsed, 1.4)
    }

    func testAFlickeringCellIsMaskedSoItDoesNotKeepTheWaitOpen() async {
        // A clock cell flips every sample while the rest of the screen holds still after the first change.
        let result = await run { time in
            let flip: UInt8 = Int(time / 0.15) % 2 == 0 ? 0 : 200
            return DesktopPixelPrint(width: 2, height: 2, cells: [flip, time < 0.3 ? 0 : 90, 0, 0])
        }
        guard case .settled = result.outcome else { return XCTFail("\(result.outcome)") }
    }

    func testStoppedAndNoSource() async {
        let stopped = await run(prints: { _ in self.print(10) }, stopAt: 0.2)
        XCTAssertEqual(stopped.outcome, .stopped)
        let none = await run { _ in nil }
        XCTAssertEqual(none.outcome, .noSource)
        XCTAssertNil(none.first)
    }

    // MARK: S141

    func testTheStreamRunsOnlyWhileATaskRuns() async {
        var policy = DesktopScreenFeedPolicy()
        XCTAssertEqual(policy.taskEnded(), .none, "desktop mode alone starts nothing")
        XCTAssertEqual(policy.taskStarted(granted: true), .start(display: nil))
        XCTAssertTrue(policy.streaming)
        XCTAssertEqual(policy.taskEnded(), .stop)
        XCTAssertFalse(policy.streaming)
        XCTAssertEqual(policy.taskEnded(), .none)
    }

    func testNoStreamWithoutScreenRecordingAndNoPictureEither() async {
        var policy = DesktopScreenFeedPolicy()
        XCTAssertEqual(policy.taskStarted(granted: false), .none)
        XCTAssertNil(policy.take(display: 1, granted: false)?.take)
    }

    func testATakeForAnotherDisplayChangesTheFilter() async {
        var policy = DesktopScreenFeedPolicy()
        _ = policy.taskStarted(granted: true)
        let first = policy.take(display: 1, granted: true)
        XCTAssertEqual(first?.take, .stream)
        XCTAssertEqual(first?.action, DesktopScreenFeedPolicy.Action.none)
        let second = policy.take(display: 2, granted: true)
        XCTAssertEqual(second?.take, .stream)
        XCTAssertEqual(second?.action, .changeDisplay(2))
    }

    func testAPictureOutsideATaskIsOneShot() async {
        var policy = DesktopScreenFeedPolicy()
        XCTAssertEqual(policy.take(display: 1, granted: true)?.take, .oneShot)
    }

    func testTwoStreamErrorsWithinAMinuteSwitchToOneShotUntilTheModeTurnsOff() async {
        var policy = DesktopScreenFeedPolicy()
        let t = Date(timeIntervalSince1970: 1_000)
        _ = policy.taskStarted(granted: true)
        policy.streamFailed(at: t)
        XCTAssertEqual(policy.restartIfNeeded(granted: true), .start(display: nil), "one error: the next take starts it again")
        policy.streamFailed(at: t.addingTimeInterval(30))
        XCTAssertTrue(policy.oneShotOnly)
        XCTAssertEqual(policy.take(display: 1, granted: true)?.take, .oneShot)
        XCTAssertEqual(policy.restartIfNeeded(granted: true), .none)
        policy.modeTurnedOff()
        XCTAssertFalse(policy.oneShotOnly)
    }

    func testTwoErrorsAMinuteApartDoNotSwitch() async {
        var policy = DesktopScreenFeedPolicy()
        let t = Date(timeIntervalSince1970: 1_000)
        _ = policy.taskStarted(granted: true)
        policy.streamFailed(at: t)
        policy.streamFailed(at: t.addingTimeInterval(90))
        XCTAssertFalse(policy.oneShotOnly)
    }
}
