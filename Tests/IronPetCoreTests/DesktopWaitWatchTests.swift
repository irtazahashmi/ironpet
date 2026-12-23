import XCTest
@testable import IronPetCore

/// A clock the tests move by sleeping, so a wait of 15 minutes takes no time.
private struct WaitTime {
    var time: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: 1_000_000 + time) }
    mutating func advance(_ seconds: TimeInterval) { time += seconds }
}

/// S177 to S181: the pure watch of the `wait` tool on synthetic 32 x 32 prints, with an injected clock.
@MainActor
final class DesktopWaitWatchTests: XCTestCase {
    private func print(_ value: UInt8 = 100, _ patch: [Int: UInt8] = [:]) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: value, count: 1024)
        for (index, v) in patch { cells[index] = v }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    private func cell(_ row: Int, _ column: Int) -> Int { row * 32 + column }

    private func snapshot(_ lines: [String], _ pixels: DesktopPixelPrint? = nil) -> DesktopChangeSnapshot {
        DesktopChangeSnapshot(app: "browser", lines: lines, pixels: pixels)
    }

    private func screen(_ patch: [Int: UInt8]) -> DesktopChangeSnapshot { snapshot([], print(100, patch)) }

    private func wait(_ max: Double? = 60, minInterval: Double = 0, now: Date) -> DesktopWait {
        DesktopWait(maxSeconds: max, until: nil, minInterval: minInterval, deadline: max.map { now.addingTimeInterval($0) })
    }

    /// Runs one wait on a screen that is a function of the time in seconds since the wait began.
    private func run(_ clock: inout WaitTime, wait make: (Date) -> DesktopWait, lastWake: ((Date) -> Date)? = nil,
                     screen: @escaping (TimeInterval) -> DesktopChangeSnapshot, spoke: @escaping (TimeInterval) -> Bool = { _ in false },
                     stopped: @escaping (TimeInterval) -> Bool = { _ in false }) async -> DesktopWaitWatch.Result {
        let began = clock.time
        var local = clock
        let result = await DesktopWaitWatch.run(
            wait: make(local.now), lastWake: lastWake?(local.now) ?? local.now,
            sample: { screen(local.time - began) }, stopped: { stopped(local.time - began) }, spoke: { spoke(local.time - began) },
            now: { local.now }, sleep: { local.advance($0) })
        clock = local
        return result
    }

    // S177
    func testAChangeThatHoldsStillForASecondWakesAtTheFirstSampleAfterIt() async {
        var clock = WaitTime()
        let result = await run(&clock, wait: { self.wait(now: $0) }, screen: { self.screen($0 >= 2 ? [self.cell(4, 26): 200] : [:]) })
        XCTAssertEqual(result.reason, .change)
        XCTAssertEqual(result.elapsed, 3, "the change shows at 2 s and has held still at 3 s")
        XCTAssertNil(result.note)
    }

    func testAChangeThatKeepsFlippingNeverWakesAndEndsAtTimeUp() async {
        var clock = WaitTime()
        // A third of the screen flips on every sample: a video. More than 5 % of the grid, so it is never masked.
        let result = await run(&clock, wait: { self.wait(20, now: $0) }, screen: { self.playing($0) })
        XCTAssertEqual(result.reason, .timeUp)
        XCTAssertEqual(result.elapsed, 20)
        XCTAssertTrue(result.pending, "the screen was changing when the time ran out")
        XCTAssertFalse(result.heldStill)
    }

    func testAClockAndACursorAreMaskedAndARealChangeIsReported() async {
        // A 2 x 3 clock block that flips every second, plus real cells from 6 s on.
        func busy(_ time: TimeInterval, real: Bool) -> DesktopChangeSnapshot {
            var patch: [Int: UInt8] = [:]
            for row in 20...21 { for column in 5...7 { patch[self.cell(row, column)] = Int(time) % 2 == 0 ? 100 : 180 } }
            if real && time >= 6 { for row in 4...5 { for column in 26...27 { patch[self.cell(row, column)] = 160 } } }
            return self.screen(patch)
        }
        var quiet = WaitTime()
        let none = await run(&quiet, wait: { self.wait(10, now: $0) }, screen: { busy($0, real: false) })
        XCTAssertEqual(none.reason, .timeUp)
        XCTAssertEqual(none.mask, Set((20...21).flatMap { row in (5...7).map { self.cell(row, $0) } }), "the clock block is masked")
        var clock = WaitTime()
        let found = await run(&clock, wait: { self.wait(20, now: $0) }, screen: { busy($0, real: true) })
        XCTAssertEqual(found.reason, .change)
        XCTAssertEqual(found.elapsed, 7, "the change shows at 6 s and has held still at 7 s")
        let cells = DesktopWaitChange.changedCells(before: found.before, after: found.after, mask: found.mask)
        var real = Set<Int>()
        for row in 4...5 { for column in 26...27 { real.insert(self.cell(row, column)) } }
        XCTAssertEqual(Set(cells), real)
    }

    func testTheMaskHoldsOnlyWhileItCoversAtMostFivePercent() async {
        let base = snapshot([], print())
        func tracker(flipping count: Int) -> DesktopChangeTracker {
            var tracker = DesktopChangeTracker(baseline: base, at: 0)
            for step in 1...5 {
                let patch = Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, UInt8(step % 2 == 0 ? 100 : 180)) })
                _ = tracker.add(snapshot([], print(100, patch)), at: Double(step))
            }
            return tracker
        }
        XCTAssertEqual(tracker(flipping: 51).mask.count, 51, "51 of 1,024 cells is still a mask")
        XCTAssertTrue(tracker(flipping: 52).mask.isEmpty, "52 cells are a real change, so nothing is masked")
    }

    func testAGreyDeltaUnderSixteenIsNoChange() async {
        var clock = WaitTime()
        let result = await run(&clock, wait: { self.wait(10, now: $0) }, screen: { _ in self.screen([self.cell(4, 4): 115]) })
        XCTAssertEqual(result.reason, .timeUp)
        XCTAssertFalse(result.pending)
    }

    // The tracker, as before: lines and cells, settle and restart.
    func testAChangeIsReportedOnceItHasHeldStillForASecond() async throws {
        let base = ["Game", "White to move"]
        var tracker = DesktopChangeTracker(baseline: snapshot(base), at: 0)
        XCTAssertNil(tracker.add(snapshot(base), at: 1))
        let after = ["Game", "Black played e5", "White to move"]
        XCTAssertNil(tracker.add(snapshot(after), at: 2))
        XCTAssertNotNil(tracker.latest, "the change is known before it has held still")
        let change = try XCTUnwrap(tracker.add(snapshot(after), at: 3))
        XCTAssertEqual(change.added, ["Black played e5"])
        XCTAssertEqual(change.removed, [])
    }

    func testAnotherChangeRestartsTheSettle() async throws {
        var tracker = DesktopChangeTracker(baseline: snapshot(["Game", "White to move"]), at: 0)
        XCTAssertNil(tracker.add(snapshot(["Game", "Black played e5", "White to move"]), at: 2))
        let later = ["Game", "Black played e5", "Check", "White to move"]
        XCTAssertNil(tracker.add(snapshot(later), at: 2.5))
        XCTAssertNil(tracker.add(snapshot(later), at: 3.25))
        XCTAssertEqual(try XCTUnwrap(tracker.add(snapshot(later), at: 3.5)).added, ["Black played e5", "Check"])
    }

    func testADigitChangeIsNoChange() async {
        var tracker = DesktopChangeTracker(baseline: snapshot(["Time 10:02"]), at: 0)
        for step in 1...6 { XCTAssertNil(tracker.add(snapshot(["Time 10:0\(step)"]), at: Double(step))) }
    }

    func testTheTreeLinesSkipHiddenAndPasswordNodes() async {
        let root = AXNode(role: "Window", title: nil, children: [
            AXNode(role: "Heading", title: "Game"),
            AXNode(role: "StaticText", value: "White to move"),
            { var n = AXNode(role: "StaticText", value: "secret"); n.hidden = true; return n }(),
            AXNode(role: "TextField", subrole: "AXSecureTextField", value: "hunter2"),
            AXNode(role: "Button", title: "Resign"),
        ])
        let lines = DesktopWaitWatch.treeLines(in: root)
        XCTAssertEqual(lines, ["Heading: Game", "StaticText: White to move", "Button: Resign"])
        XCTAssertEqual(DesktopWaitWatch.key("10:02"), DesktopWaitWatch.key("10:03"))
    }

    // S178
    /// A video over 30 % of the screen: every frame differs from the one before and from the first screen.
    private func playing(_ time: TimeInterval) -> DesktopChangeSnapshot {
        guard time >= 1 else { return screen([:]) }
        let levels: [UInt8] = [0, 40, 200, 255, 160]
        let value = levels[(Int(time) - 1) % levels.count]
        return screen(Dictionary(uniqueKeysWithValues: (0..<307).map { ($0, value) }))
    }

    func testAVideoWakesOncePerIntervalCountedFromTheLastWake() async {
        var clock = WaitTime()
        let taskStart = clock.now
        let first = await run(&clock, wait: { self.wait(120, minInterval: 10, now: $0) }, lastWake: { _ in taskStart }, screen: playing)
        XCTAssertEqual(first.reason, .change)
        XCTAssertEqual(first.elapsed, 10)
        XCTAssertEqual(first.note, "(the screen kept changing; changes in between were skipped)")
        let wake = clock.now
        let second = await run(&clock, wait: { self.wait(120, minInterval: 10, now: $0) }, lastWake: { _ in wake }, screen: playing)
        XCTAssertEqual(second.reason, .change)
        XCTAssertEqual(second.elapsed, 10, "called at once, it wakes ten seconds after the last wake, not sooner")
    }

    func testAChangeThatHoldsStillInsideTheIntervalIsNotLost() async {
        var clock = WaitTime()
        let taskStart = clock.now
        let result = await run(&clock, wait: { self.wait(120, minInterval: 10, now: $0) }, lastWake: { _ in taskStart },
                               screen: { self.screen($0 >= 3 ? [self.cell(4, 26): 200] : [:]) })
        XCTAssertEqual(result.reason, .change)
        XCTAssertEqual(result.elapsed, 10, "held back to the end of the interval")
        XCTAssertEqual(result.note, "(changes during the min_interval pause were skipped; this is the latest screen)")
    }

    func testAChangeAfterTheIntervalHasEndedWakesOnceAsWithoutAnInterval() async {
        var clock = WaitTime(time: 100)
        let longAgo = clock.now.addingTimeInterval(-50)
        let result = await run(&clock, wait: { self.wait(120, minInterval: 10, now: $0) }, lastWake: { _ in longAgo },
                               screen: { self.screen($0 >= 3 ? [self.cell(4, 26): 200] : [:]) })
        XCTAssertEqual(result.reason, .change)
        XCTAssertEqual(result.elapsed, 4)
        XCTAssertNil(result.note)
    }

    func testWithoutAnIntervalTheVideoWakesOnlyAtTimeUp() async {
        var clock = WaitTime()
        let result = await run(&clock, wait: { self.wait(30, now: $0) }, screen: playing)
        XCTAssertEqual(result.reason, .timeUp)
        XCTAssertTrue(result.pending)
    }

    func testAnIntervalLongerThanTheWaitEndsAtTimeUpAndNamesThePendingChange() async {
        var clock = WaitTime()
        let taskStart = clock.now
        let result = await run(&clock, wait: { self.wait(20, minInterval: 100, now: $0) }, lastWake: { _ in taskStart },
                               screen: { self.screen($0 >= 3 ? [self.cell(4, 26): 200] : [:]) })
        XCTAssertEqual(result.reason, .timeUp)
        XCTAssertTrue(result.heldStill)
        let text = DesktopAgent.waitText(result, before: ("", ""), after: ("", ""))
        XCTAssertTrue(text.contains("A change was pending, held back by min_interval_seconds."), text)
    }

    func testVoiceDuringThePauseWakesAtOnce() async {
        var clock = WaitTime()
        let taskStart = clock.now
        let result = await run(&clock, wait: { self.wait(120, minInterval: 10, now: $0) }, lastWake: { _ in taskStart },
                               screen: playing, spoke: { $0 >= 5 })
        XCTAssertEqual(result.reason, .voice)
        XCTAssertEqual(result.elapsed, 5)
    }

    // S179
    func testVoiceBeatsTimeUpAndTimeUpBeatsAChange() async {
        var clock = WaitTime()
        let voice = await run(&clock, wait: { self.wait(4, now: $0) }, screen: { _ in self.screen([:]) }, spoke: { $0 >= 4 })
        XCTAssertEqual(voice.reason, .voice, "both at 4 s: voice first")
        clock = WaitTime()
        let timeUp = await run(&clock, wait: { self.wait(3, now: $0) }, screen: { self.screen($0 >= 2 ? [self.cell(4, 26): 200] : [:]) })
        XCTAssertEqual(timeUp.reason, .timeUp, "the change would hold still at 3 s, the time is up at 3 s")
    }

    func testTheResultTextNamesTheReasonAndOneLineOfWhatChanged() async {
        func result(_ reason: DesktopWaitWatch.Result, elapsed: TimeInterval) -> DesktopWaitWatch.Result { var r = reason; r.elapsed = elapsed; return r }
        let base = DesktopWaitWatch.Result(reason: .change, note: nil, elapsed: 0, before: nil, after: nil, mask: [], treeOnly: false,
                                           linesChanged: 0, pending: false, heldStill: false)
        var top = Set<Int>(), middle = Set<Int>()
        for row in 0...10 { for column in 22...31 { top.insert(cell(row, column)) } }
        for row in 11...21 { for column in 11...21 { middle.insert(cell(row, column)) } }
        var patch: [Int: UInt8] = [:]
        for index in top.union(middle) { patch[index] = 220 }
        var changed = result(base, elapsed: 252)
        changed.before = print()
        changed.after = print(100, patch)
        let text = DesktopAgent.waitText(changed, before: ("Mail", ""), after: ("Safari", "YouTube"))
        XCTAssertEqual(text, "woke: change after 4 min 12 s.\nChanged: top right and middle, about 23 % of the screen. Now in front: Safari, window \"YouTube\".")
        var quiet = result(base, elapsed: 900)
        quiet.reason = .timeUp
        XCTAssertEqual(DesktopAgent.waitText(quiet, before: ("", ""), after: ("", "")), "woke: time up after 15 min.\nNothing changed.")
        var spoke = result(base, elapsed: 38)
        spoke.reason = .voice
        XCTAssertTrue(DesktopAgent.waitText(spoke, before: ("", ""), after: ("", "")).hasPrefix("woke: voice after 38 s.\n"))
        var treeOnly = result(base, elapsed: 5)
        treeOnly.treeOnly = true
        treeOnly.linesChanged = 3
        XCTAssertEqual(DesktopAgent.waitText(treeOnly, before: ("", ""), after: ("", "")),
                       "woke: change after 5 s.\nChanged: 3 lines in the front window. Watched the front window's elements only: no picture of the screen could be taken.")
    }

    func testTheDurationText() async {
        XCTAssertEqual(DesktopWait.durationText(38), "38 s")
        XCTAssertEqual(DesktopWait.durationText(252), "4 min 12 s")
        XCTAssertEqual(DesktopWait.durationText(900), "15 min")
        XCTAssertEqual(DesktopWait.durationText(3720), "1 h 2 min")
    }

    // S181
    func testStopEndsTheWatchWithinOneSample() async {
        var clock = WaitTime()
        let result = await run(&clock, wait: { self.wait(600, now: $0) }, screen: { _ in self.screen([:]) }, stopped: { $0 >= 3 })
        XCTAssertEqual(result.reason, .stopped)
        XCTAssertLessThanOrEqual(clock.time, 4)
    }

    func testWithNothingToReadTheWaitSaysSo() async {
        var local = WaitTime()
        let result = await DesktopWaitWatch.run(wait: wait(now: local.now), lastWake: local.now, sample: { nil }, stopped: { false },
                                                spoke: { false }, now: { local.now }, sleep: { local.advance($0) })
        XCTAssertEqual(result.reason, .noWindow)
    }

    func testAnEndTimeThatHasPassedReturnsAtOnce() async {
        var local = WaitTime()
        let past = DesktopWait(maxSeconds: nil, until: local.now.addingTimeInterval(-5), minInterval: 0, deadline: local.now.addingTimeInterval(-5))
        let result = await DesktopWaitWatch.run(wait: past, lastWake: local.now, sample: { self.screen([:]) }, stopped: { false },
                                                spoke: { false }, now: { local.now }, sleep: { local.advance($0) })
        XCTAssertEqual(result.reason, .timeUp)
        XCTAssertEqual(result.elapsed, 0)
    }
}
