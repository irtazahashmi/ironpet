import XCTest
@testable import IronPetCore

/// S50 to S55 and S61: the pure watcher, with an injected clock.
final class DesktopChangeWatcherTests: XCTestCase {
    private func print(_ value: UInt8 = 100, _ patch: [Int: UInt8] = [:]) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: value, count: 1024)
        for (index, v) in patch { cells[index] = v }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    private func cell(_ row: Int, _ column: Int) -> Int { row * 32 + column }

    private func snapshot(_ lines: [String], _ pixels: DesktopPixelPrint? = nil) -> DesktopChangeSnapshot {
        DesktopChangeSnapshot(app: "browser", lines: lines, pixels: pixels)
    }

    // S50
    func testTheLimitHasOnlyALowerBound() {
        let limits = [nil, 120, 900, 0, -5, "abc"].map { DesktopChangeWatcher.limit(from: $0) }
        XCTAssertEqual(limits, [60, 120, 900, 3, 3, 60])
    }

    // S51
    func testTheTreeLinesSkipHiddenAndPasswordNodes() {
        let root = AXNode(role: "Window", title: nil, children: [
            AXNode(role: "Heading", title: "Game"),
            AXNode(role: "StaticText", value: "White to move"),
            AXNode(role: "StaticText", value: "10:02"),
            { var n = AXNode(role: "StaticText", value: "secret"); n.hidden = true; return n }(),
            AXNode(role: "TextField", subrole: "AXSecureTextField", value: "hunter2"),
            AXNode(role: "Button", title: "Resign"),
        ])
        let lines = DesktopChangeWatcher.treeLines(in: root)
        XCTAssertEqual(lines, ["Heading: Game", "StaticText: White to move", "StaticText: 10:02", "Button: Resign"])
        XCTAssertFalse(lines.joined().contains("secret"))
        XCTAssertFalse(lines.joined().contains("hunter2"))
        XCTAssertEqual(DesktopChangeWatcher.key("10:02"), DesktopChangeWatcher.key("10:03"))
    }

    // S52
    func testAChangeIsReportedOnceItHasHeldStillForASecond() throws {
        let base = ["Game", "White to move"]
        var tracker = DesktopChangeTracker(baseline: snapshot(base), at: 0)
        XCTAssertNil(tracker.add(snapshot(base), at: 0.5))
        XCTAssertNil(tracker.add(snapshot(base), at: 1.0))
        XCTAssertNil(tracker.add(snapshot(base), at: 1.5))
        let after = ["Game", "Black played e5", "White to move"]
        XCTAssertNil(tracker.add(snapshot(after), at: 2.0))
        XCTAssertNil(tracker.add(snapshot(after), at: 2.5))
        let change = try XCTUnwrap(tracker.add(snapshot(after), at: 3.0))
        XCTAssertEqual(change.added, ["Black played e5"])
        XCTAssertEqual(change.removed, [])
        XCTAssertFalse(change.pictureChanged)
    }

    func testAnotherChangeRestartsTheSettle() throws {
        var tracker = DesktopChangeTracker(baseline: snapshot(["Game", "White to move"]), at: 0)
        XCTAssertNil(tracker.add(snapshot(["Game", "Black played e5", "White to move"]), at: 2.0))
        let later = ["Game", "Black played e5", "Check", "White to move"]
        XCTAssertNil(tracker.add(snapshot(later), at: 2.5))
        XCTAssertNil(tracker.add(snapshot(later), at: 3.0))
        XCTAssertNil(tracker.add(snapshot(later), at: 3.25))
        XCTAssertEqual(try XCTUnwrap(tracker.add(snapshot(later), at: 3.5)).added, ["Black played e5", "Check"])
    }

    func testARemovedLineIsReported() throws {
        var tracker = DesktopChangeTracker(baseline: snapshot(["Loading", "Page"]), at: 0)
        XCTAssertNil(tracker.add(snapshot(["Page"]), at: 0.5))
        XCTAssertEqual(try XCTUnwrap(tracker.add(snapshot(["Page"]), at: 1.5)).removed, ["Loading"])
    }

    func testADigitChangeIsNoChange() {
        var tracker = DesktopChangeTracker(baseline: snapshot(["Time 10:02"]), at: 0)
        for step in 1...6 { XCTAssertNil(tracker.add(snapshot(["Time 10:0\(step)"]), at: Double(step) * 0.5)) }
    }

    // S53
    func testAPictureOnlyChangeNamesItsRegion() throws {
        let base = print()
        var tracker = DesktopChangeTracker(baseline: snapshot(["Game"], base), at: 0)
        var patch: [Int: UInt8] = [:]
        for row in 4...5 { for column in 26...27 { patch[cell(row, column)] = 160 } }
        for time in stride(from: 0.5, to: 4.0, by: 0.5) { XCTAssertNil(tracker.add(snapshot(["Game"], base), at: time)) }
        XCTAssertNil(tracker.add(snapshot(["Game"], print(100, patch)), at: 4.0))
        XCTAssertNil(tracker.add(snapshot(["Game"], print(100, patch)), at: 4.5))
        let change = try XCTUnwrap(tracker.add(snapshot(["Game"], print(100, patch)), at: 5.0))
        XCTAssertTrue(change.pictureChanged)
        XCTAssertTrue(change.added.isEmpty && change.removed.isEmpty)
        XCTAssertEqual(change.cells.count, 4)
        XCTAssertEqual(change.region, "top right")
        let outcome = DesktopChangeWatcher.Outcome(ending: .changed, change: change, elapsed: 5, limit: 60, leftApp: false, maskedAny: false, treeOnly: false)
        XCTAssertEqual(outcome.text, "The window changed after 5 seconds.\nThe picture changed near the top right of the window (4 of 1024 cells). The Accessibility tree did not change, so a screenshot of the window follows.")
    }

    func testACellThatMovesByLessThanTheDeltaIsNoChange() {
        let base = print()
        var tracker = DesktopChangeTracker(baseline: snapshot([], base), at: 0)
        let near = print(100, [cell(4, 4): 115])
        for step in 1...8 { XCTAssertNil(tracker.add(snapshot([], near), at: Double(step) * 0.5)) }
    }

    func testTheRegionNames() {
        func region(_ rows: ClosedRange<Int>, _ columns: ClosedRange<Int>) -> String {
            DesktopChange(added: [], removed: [], cells: rows.flatMap { r in columns.map { r * 32 + $0 } }, columns: 32, rows: 32).region
        }
        XCTAssertEqual(region(0...1, 0...1), "top left")
        XCTAssertEqual(region(0...1, 14...16), "top")
        XCTAssertEqual(region(14...16, 14...16), "middle")
        XCTAssertEqual(region(14...16, 0...1), "left")
        XCTAssertEqual(region(30...31, 30...31), "bottom right")
        XCTAssertEqual(region(0...31, 0...31), "most of the window")
    }

    // S54
    /// A 2 x 3 clock block that changes every second and a cursor cell that flips every half second, plus real cells from 6.0 s on.
    private func busy(_ t: TimeInterval, real: Bool) -> DesktopChangeSnapshot {
        var patch: [Int: UInt8] = [:]
        for row in 20...21 { for column in 5...7 { patch[cell(row, column)] = Int(t) % 2 == 0 ? 100 : 180 } }
        patch[cell(10, 10)] = Int(t * 2) % 2 == 0 ? 100 : 200
        if real && t >= 6 { for row in 4...5 { for column in 26...27 { patch[cell(row, column)] = 160 } } }
        return snapshot(["Game"], print(100, patch))
    }

    func testAClockAndACursorAreIgnoredAndARealChangeIsNamed() async throws {
        var quiet = Clock()
        let none = await DesktopChangeWatcher.watch(limit: 10, read: { _ in self.busy(quiet.time, real: false) }, now: { quiet.now },
                                                    sleep: { quiet.advance($0) }, shouldStop: { false }, userSpoke: { false })
        XCTAssertEqual(none.ending, .timedOut)
        XCTAssertEqual(none.text, "No change in 10 seconds. Parts that kept changing on their own, such as a clock, were ignored.")

        var clock = Clock()
        let found = await DesktopChangeWatcher.watch(limit: 20, read: { _ in self.busy(clock.time, real: true) }, now: { clock.now },
                                                     sleep: { clock.advance($0) }, shouldStop: { false }, userSpoke: { false })
        XCTAssertEqual(found.ending, .changed)
        let change = try XCTUnwrap(found.change)
        var real = Set<Int>()
        for row in 4...5 { for column in 26...27 { real.insert(cell(row, column)) } }
        XCTAssertEqual(Set(change.cells), real)
        XCTAssertEqual(Int(found.elapsed), 7)
    }

    // S55
    func testStopSpeechNoWindowLeftAppAndTreeOnly() async {
        var clock = Clock()
        let steady = snapshot(["Game"])
        var stopAt = 2.0
        var out = await DesktopChangeWatcher.watch(limit: 60, read: { _ in steady }, now: { clock.now }, sleep: { clock.advance($0) },
                                                   shouldStop: { clock.time >= stopAt }, userSpoke: { false })
        XCTAssertEqual(out.ending, .stopped)
        XCTAssertEqual(out.text, "stopped by the user")
        XCTAssertLessThanOrEqual(clock.time, 2.5)
        stopAt = 1000
        clock = Clock()
        out = await DesktopChangeWatcher.watch(limit: 60, read: { _ in steady }, now: { clock.now }, sleep: { clock.advance($0) },
                                               shouldStop: { false }, userSpoke: { clock.time >= 3 })
        XCTAssertEqual(out.ending, .userSpoke)
        XCTAssertEqual(out.text, "Stopped waiting after 3 seconds because the user spoke. Read what they said.")
        var reads = 0
        out = await DesktopChangeWatcher.watch(limit: 60, read: { _ in reads += 1; return nil }, now: { clock.now }, sleep: { clock.advance($0) },
                                               shouldStop: { false }, userSpoke: { false })
        XCTAssertEqual(out.ending, .noWindow)
        XCTAssertEqual(out.text, "error: no window to watch")
        XCTAssertEqual(reads, 1)
        // The front app at the end is another one.
        clock = Clock()
        var calls = 0
        out = await DesktopChangeWatcher.watch(limit: 3, read: { app in
            calls += 1
            if app == nil, calls > 1 { return DesktopChangeSnapshot(app: "mail", lines: ["Inbox"]) }
            return steady
        }, now: { clock.now }, sleep: { clock.advance($0) }, shouldStop: { false }, userSpoke: { false })
        XCTAssertTrue(out.text.hasSuffix(DesktopReplyWatcher.leftAppSentence), out.text)
        // No picture: the change text says so.
        clock = Clock()
        out = await DesktopChangeWatcher.watch(limit: 30, read: { _ in
            self.snapshot(clock.time >= 2 ? ["Game", "New"] : ["Game"])
        }, now: { clock.now }, sleep: { clock.advance($0) }, shouldStop: { false }, userSpoke: { false })
        XCTAssertEqual(out.ending, .changed)
        XCTAssertTrue(out.text.hasSuffix("Watched the Accessibility tree only: no picture of the window could be taken."), out.text)
    }

    // S61
    func testTheTextKeepsToItsLimits() {
        let added = (0..<50).map { "line \($0) " + String(repeating: "x", count: 300) }
        let removed = (0..<40).map { "gone \($0)" }
        let change = DesktopChange(added: added, removed: removed, cells: [], columns: 32, rows: 32)
        let text = DesktopChangeWatcher.Outcome(ending: .changed, change: change, elapsed: 4, limit: 60, leftApp: false, maskedAny: false, treeOnly: false).text
        XCTAssertLessThan(text.count, 4_000)
        XCTAssertTrue(text.contains("… 25 more"), text)
        XCTAssertTrue(text.contains("… "), text)
        let shownAdded = text.components(separatedBy: "\n").filter { $0.hasPrefix("line ") }
        XCTAssertLessThanOrEqual(shownAdded.count, 30)
        XCTAssertTrue(shownAdded.allSatisfy { $0.count <= 201 })
        XCTAssertEqual(text.components(separatedBy: "\n").filter { $0.hasPrefix("gone ") }.count, 15)
    }
}

/// A clock the tests move, so a wait runs at once.
private struct Clock {
    var time: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: 1_000_000 + time) }
    mutating func advance(_ seconds: TimeInterval) { time += seconds }
}
