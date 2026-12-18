import XCTest
@testable import IronPetCore

/// The one label under the flame (S243 to S248, S252).
@MainActor
final class DesktopStatusLabelTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/Amsterdam")!

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(id: "c", name: name, args: args) }

    private func text(_ state: DesktopStatusState) -> String? { DesktopStatusLabel.text(for: state, timeZone: zone) }

    func testTheStatesHaveTheirWords() async {
        XCTAssertEqual(text(.listening), "Listening")
        XCTAssertEqual(text(.thinking), "Thinking")
        XCTAssertEqual(text(.checking), "Checking")
        XCTAssertEqual(text(.waiting(until: nil)), "Waiting for a change")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let at = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 17, minute: 15))!
        XCTAssertEqual(text(.waiting(until: at)), "Waiting until 17:15")
    }

    func testPressAndClickSayClickingAndKeysKeepPressing() async {
        XCTAssertEqual(text(.acting(call("press"), label: "Send", secure: false)), "Clicking \u{201C}Send\u{201D}")
        XCTAssertEqual(text(.acting(call("click"), label: "", secure: false)), "Clicking a button")
        XCTAssertEqual(text(.acting(call("key", ["combo": "cmd+t"]), label: "", secure: false)), "Pressing cmd+t")
        XCTAssertEqual(text(.acting(call("open_url", ["url": "https://www.youtube.com/watch?v=abc"]), label: "", secure: false)), "Opening youtube.com")
        XCTAssertEqual(text(.acting(call("scroll", ["direction": "down"]), label: "", secure: false)), "Scrolling down")
        XCTAssertEqual(text(.acting(call("wait"), label: "", secure: false)), "Waiting for a change")
        XCTAssertNil(text(.acting(call("done"), label: "", secure: false)), "the end text replaces Finishing up")
    }

    func testTypedTextAndPasswordLabelsNeverAppear() async {
        let typed = text(.acting(call("type_text", ["text": "hunter2 my secret"]), label: "Search", secure: false))
        XCTAssertEqual(typed, "Typing into \u{201C}Search\u{201D}")
        XCTAssertFalse((typed ?? "").contains("hunter2"))
        let secure = text(.acting(call("set_value", ["value": "hunter2"]), label: "Password", secure: true))
        XCTAssertEqual(secure, "Filling in a field")
        let url = text(.acting(call("open_url", ["url": "https://user:pw@example.com/private/path?token=1"]), label: "", secure: false))
        XCTAssertEqual(url, "Opening example.com")
    }

    func testEveryEndHasItsWord() async {
        func word(_ reason: DesktopEndReason, _ check: DesktopEndCheck.Result = .passed) -> String? { text(.ended(reason, check: check)) }
        XCTAssertEqual(word(.done(.done)), "Done")
        XCTAssertEqual(word(.done(.done), .notRun), "Not checked")
        XCTAssertEqual(word(.done(.done), .failed), "Not done")
        XCTAssertEqual(word(.done(.partial)), "Partly done")
        XCTAssertEqual(word(.done(.wrongResult)), "Wrong result")
        XCTAssertEqual(word(.done(.notFound)), "Not found")
        XCTAssertEqual(word(.done(.failed)), "Failed")
        XCTAssertEqual(word(.stopped(by: .esc)), "Stopped: Esc")
        XCTAssertEqual(word(.stopped(by: .helperX)), "Stopped: x")
        XCTAssertEqual(word(.stopped(by: .shortcut)), "Stopped: shortcut")
        XCTAssertEqual(word(.stopped(by: .voice)), "Stopped: you said stop")
        XCTAssertEqual(word(.stopped(by: .mainAgent)), "Stopped: main assistant")
        XCTAssertEqual(word(.moneyLimit(10)), "Money limit reached")
        XCTAssertEqual(word(.noProgress(why: "x")), "No progress")
        XCTAssertEqual(word(.declined), "Cancelled")
        XCTAssertEqual(word(.modelStalled), "Model stopped answering")
        XCTAssertEqual(word(.handedOver("Ghost")), "Passed to Ghost")
    }

    func testALongTextIsCutAt28CharactersAndKeepsItsClosingQuote() async {
        let long = text(.acting(call("press"), label: "Save and continue to the next page", secure: false)) ?? ""
        XCTAssertLessThanOrEqual(long.count, DesktopStatusLabel.maxLength + 1, long)
        XCTAssertTrue(long.contains("\u{2026}"), long)
        XCTAssertTrue(long.hasSuffix("\u{2026}\u{201D}"), "the closing quote stays: \(long)")
        XCTAssertEqual(DesktopStatusLabel.cut("Short"), "Short")
        let plain = DesktopStatusLabel.cut(String(repeating: "x", count: 40))
        XCTAssertEqual(plain.count, 28)
        XCTAssertTrue(plain.hasSuffix("\u{2026}"))
    }

    // MARK: placement

    private let display = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
    private let size = DesktopPoint(x: 120, y: 24)

    private func place(flame: DesktopRect, size: DesktopPoint? = nil, display: DesktopRect? = nil) -> DesktopRect {
        DesktopStatusPlacement.frame(flame: flame, size: size ?? self.size, display: display ?? self.display)
    }

    private func overlaps(_ a: DesktopRect, _ b: DesktopRect) -> Bool {
        a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
    }

    private func flame(atCentre x: Double, _ y: Double) -> DesktopRect { DesktopRect(x: x - 12, y: y - 14, width: 24, height: 28) }

    func testTheLabelSitsCentredSixPointsUnderTheFlame() async {
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let frame = place(flame: flame)
        XCTAssertEqual(frame.y, 400 + 28 + 6)
        XCTAssertEqual(frame.x + frame.width / 2, 312, accuracy: 0.01)
    }

    /// S311, at rest: a card beside the resting flame reaches under it. The label still sits centred under the flame, because the
    /// placement takes no avoid list any more: the card makes room instead.
    func testACardNextToTheRestingFlameDoesNotMoveTheLabel() async {
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let card = DesktopRect(x: 332, y: 380, width: 240, height: 120)
        let label = place(flame: flame)
        XCTAssertEqual(label.y, 400 + 28 + 6, "under the flame, not above or beside")
        XCTAssertEqual(label.x + label.width / 2, 312, accuracy: 0.01)
        let moved = DesktopCardPlacement.frame(size: (240, 120), anchor: DesktopRect(x: 296, y: 394, width: 40, height: 40), target: nil,
                                               screens: [display], side: .right, keepClear: [label])
        XCTAssertFalse(overlaps(moved, label), "the card makes room for the label: \(moved)")
        _ = card
    }

    func testItNeverGoesAboveOrBesideAtAnyPositionAndOnlySlidesSideways() async {
        for (x, y) in [(6.0, 400.0), (1414.0, 400.0), (720.0, 12.0), (720.0, 880.0), (300.0, 450.0)] {
            let f = flame(atCentre: x, y)
            let frame = place(flame: f)
            XCTAssertGreaterThanOrEqual(frame.y, f.y + f.height + 6 - 0.01 - max(0, f.y + f.height + 6 + 24 + 4 - 900), "(\(x), \(y)) is under the flame")
            XCTAssertGreaterThanOrEqual(frame.x, 4)
            XCTAssertLessThanOrEqual(frame.x + frame.width, 1440 - 4)
            if x > 130, x < 1310 { XCTAssertEqual(frame.x + frame.width / 2, x, accuracy: 0.01) }
        }
        let left = place(flame: flame(atCentre: 6, 400))
        XCTAssertEqual(left.x, 4, "clamped at the left edge")
        XCTAssertEqual(left.y, 386 + 28 + 6, "still in the flame's row below it")
        let right = place(flame: flame(atCentre: 1414, 400))
        XCTAssertEqual(right.x + right.width, 1436)
    }

    func testAShortDisplayMovesItUpByTheLeastAmountAndKeepsItInside() async {
        let flame = flame(atCentre: 600, 880)
        let frame = place(flame: flame)
        XCTAssertEqual(frame.y + frame.height, 900 - 4, accuracy: 0.01, "inside the display's bottom")
        XCTAssertLessThan(frame.y, 880 + 14 + 6)
    }

    func testItUsesTheDisplaysOwnEdgesOnASecondDisplay() async {
        let second = DesktopRect(x: -1920, y: -300, width: 1920, height: 1080)
        let near = place(flame: DesktopRect(x: -1915, y: 100, width: 24, height: 28), display: second)
        XCTAssertGreaterThanOrEqual(near.x, -1920 + 4)
        let wide = place(flame: DesktopRect(x: -1915, y: 100, width: 24, height: 28), size: DesktopPoint(x: 300, y: 24), display: second)
        XCTAssertGreaterThanOrEqual(wide.x, -1920 + 4)
        XCTAssertEqual(wide.y, 134)
    }

    func testTheFlameKeepsRoomForTheLabelAboveTheBottomEdge() async {
        XCTAssertEqual(DesktopStatusPlacement.labelRoom, 34)
        // Helper at rest (AppKit coordinates, origin bottom left), pet at the very bottom of the display.
        let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        for petY in [0.0, 10, 200] {
            let spot = DesktopHelperPlacement.place(pet: DesktopRect(x: 600, y: petY, width: 80, height: 80), screens: [screen], current: nil)
            let flameBottom = spot.centerY - 14
            XCTAssertGreaterThanOrEqual(flameBottom, 34 - 0.01, "pet at y \(petY)")
        }
        // The flame beside the pointer, at each bottom corner and the middle (top-left coordinates, bottom is the larger y).
        for x in [2.0, 720, 1438] {
            let anchor = DesktopPointerCompanion.anchor(pointer: DesktopPoint(x: x, y: 899), displays: [screen], current: nil)
            XCTAssertLessThanOrEqual(anchor.point.y + 14 + 34, 900 + 0.01, "pointer at x \(x)")
        }
    }

    func testTheLabelUnderThePointerFollowingFlameNeverCoversTheCursor() async {
        let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let label = DesktopPoint(x: 224, y: 24) // 28 characters wide
        var checked = 0
        for px in [2.0, 40, 400, 720, 1000, 1400, 1438] {
            for py in [2.0, 40, 450, 800, 860, 898] {
                for side in [DesktopHelperSide?.none, .left, .right] {
                    let anchor = DesktopPointerCompanion.anchor(pointer: DesktopPoint(x: px, y: py), displays: [screen], current: side)
                    let f = flame(atCentre: anchor.point.x, anchor.point.y)
                    let frame = place(flame: f, size: label)
                    let cursor = DesktopRect(x: px - 12, y: py - 12, width: 24, height: 24)
                    XCTAssertFalse(overlaps(frame, cursor), "pointer (\(px), \(py)) label \(frame)")
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 126)
    }

    func testTheRestingFlameIsNeverCoveredByTheCardOrTheLabelOverlapsIt() async {
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let label = place(flame: flame)
        XCTAssertFalse(overlaps(label, flame))
    }

    // MARK: throttle

    func testATextStaysForAtLeastSixTenthsAndTheLatestWins() async {
        var throttle = DesktopStatusThrottle()
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(throttle.offer("Thinking", at: t0), "Thinking")
        throttle.markDrawn("Thinking", at: t0)
        XCTAssertNil(throttle.offer("Clicking \u{201C}A\u{201D}", at: t0.addingTimeInterval(0.1)))
        XCTAssertNil(throttle.offer("Clicking \u{201C}B\u{201D}", at: t0.addingTimeInterval(0.2)))
        XCTAssertNil(throttle.due(at: t0.addingTimeInterval(0.5)))
        XCTAssertEqual(throttle.due(at: t0.addingTimeInterval(0.6)), "Clicking \u{201C}B\u{201D}", "only the latest shows, with no flicker through A")
        XCTAssertNil(throttle.due(at: t0.addingTimeInterval(5)))
    }

    func testTheSameTextDoesNotRestartTheTimerAndAnEndShowsAtOnce() async {
        var throttle = DesktopStatusThrottle()
        let t0 = Date(timeIntervalSince1970: 1_000)
        _ = throttle.offer("Thinking", at: t0)
        throttle.markDrawn("Thinking", at: t0)
        XCTAssertNil(throttle.offer("Thinking", at: t0.addingTimeInterval(0.5)))
        XCTAssertEqual(throttle.offer("Checking", at: t0.addingTimeInterval(0.61)), "Checking", "measured from the first time Thinking showed")
        XCTAssertEqual(throttle.offer("Done", at: t0.addingTimeInterval(0.62), immediate: true), "Done")
    }

    // MARK: setting

    func testTheSettingIsOnByDefaultAndAnOldConfigDecodesToOn() async throws {
        XCTAssertTrue(Config.DesktopControl().showStatusLabel)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertTrue(old.showStatusLabel)
        let off = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"showStatusLabel":false}"#.utf8))
        XCTAssertFalse(off.showStatusLabel)
        let round = try JSONDecoder().decode(Config.DesktopControl.self, from: JSONEncoder().encode(off))
        XCTAssertFalse(round.showStatusLabel)
    }
}
