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

    private func place(flame: DesktopRect, target: DesktopPoint? = nil, display: DesktopRect? = nil, avoid: [DesktopRect] = []) -> DesktopRect {
        DesktopStatusPlacement.frame(flame: flame, size: size, target: target, display: display ?? self.display, avoid: avoid)
    }

    private func overlaps(_ a: DesktopRect, _ b: DesktopRect) -> Bool {
        a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
    }

    func testTheLabelSitsCentredSixPointsUnderTheFlame() async {
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let frame = place(flame: flame)
        XCTAssertEqual(frame.y, 400 + 28 + 6)
        XCTAssertEqual(frame.x + frame.width / 2, 312, accuracy: 0.01)
    }

    func testItFlipsAboveAtTheBottomEdgeAndWhenTheTargetWouldBeCovered() async {
        let bottom = place(flame: DesktopRect(x: 600, y: 860, width: 24, height: 28))
        XCTAssertLessThan(bottom.y, 860, "above the flame")
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let target = DesktopPoint(x: 280, y: 440)
        let covering = place(flame: flame, target: target)
        XCTAssertLessThan(covering.y, 400, "the target is under the flame, so the label goes above")
        XCTAssertFalse(overlaps(covering, DesktopRect(x: 268, y: 428, width: 24, height: 24)))
    }

    func testItStaysInsideTheDisplayAndUsesTheDisplaysOwnEdges() async {
        let edge = place(flame: DesktopRect(x: 1430, y: 400, width: 24, height: 28))
        XCTAssertLessThanOrEqual(edge.x + edge.width, 1440 - 4)
        let left = DesktopRect(x: -1920, y: -300, width: 1920, height: 1080)
        let second = place(flame: DesktopRect(x: -1915, y: 100, width: 24, height: 28), display: left)
        XCTAssertGreaterThanOrEqual(second.x, -1920 + 4)
    }

    func testCardsAndTheChipPushTheLabelAway() async {
        let flame = DesktopRect(x: 300, y: 400, width: 24, height: 28)
        let card = DesktopRect(x: 240, y: 436, width: 240, height: 80)
        let frame = place(flame: flame, avoid: [card])
        XCTAssertFalse(overlaps(frame, card), "\(frame)")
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
