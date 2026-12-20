import XCTest
@testable import IronPetCore

/// S171 to S173: the chip of the running task, and the cost the Helper log shows for it.
@MainActor
final class DesktopTaskChipTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    func testTheChipHasTheTaskAndTheTimeAndAnX() async {
        let task = DesktopTask(text: "play chess until the game ends", startedAt: t0)
        let chip = DesktopTaskChip.make(task: task, now: t0.addingTimeInterval(12 * 60 + 5), showTime: true)
        XCTAssertEqual(chip.task, "play chess until the game ends")
        XCTAssertEqual(chip.running, "12 min")
        XCTAssertTrue(chip.closable)
        let card = chip.card
        XCTAssertEqual(card.kind, .task)
        XCTAssertTrue(card.buttons.isEmpty)
        XCTAssertEqual(card.taskLines?.task, "play chess until the game ends")
        XCTAssertEqual(card.taskLines?.running, "12 min")
    }

    /// S301: the setting defaults to off, an old config decodes to off, and the key is written.
    func testShowTaskTimeIsOffByDefaultAndOldConfigsDecodeToOff() async throws {
        XCTAssertFalse(Config.DesktopControl().showTaskTime)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertFalse(old.showTaskTime)
        let on = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"showTaskTime":true}"#.utf8))
        XCTAssertTrue(on.showTaskTime)
        let encoded = String(decoding: try JSONEncoder().encode(Config.DesktopControl()), as: UTF8.self)
        XCTAssertTrue(encoded.contains("\"showTaskTime\":false"))
    }

    /// S302: with the time off the card is the task text only, at every age; with it on the text is today's.
    func testWithTheTimeOffTheChipShowsOnlyTheTaskAtEveryAge() async {
        let task = DesktopTask(text: "watch me for 3 minutes", startedAt: t0)
        for seconds in [10.0, 59, 3_600, 86_400] {
            let chip = DesktopTaskChip.make(task: task, now: t0.addingTimeInterval(seconds), showTime: false)
            XCTAssertNil(chip.running, "\(seconds) s")
            XCTAssertEqual(chip.card.text, "watch me for 3 minutes")
            XCTAssertEqual(chip.card.taskLines?.task, "watch me for 3 minutes")
            XCTAssertNil(chip.card.taskLines?.running)
        }
        let shown = [10.0: "under 1 min", 720: "12 min", 3_900: "1 h 5 min"]
        for (seconds, text) in shown {
            let chip = DesktopTaskChip.make(task: task, now: t0.addingTimeInterval(seconds), showTime: true)
            XCTAssertEqual(chip.running, text)
            XCTAssertEqual(chip.card.taskLines?.running, text)
        }
    }

    /// S304: only the task chip reads the setting. The other texts that carry a time do not take a setting.
    func testTheClockLineAndChatTimestampsDoNotDependOnTheSetting() async {
        XCTAssertEqual(DesktopTaskChip.runningText(seconds: 5), "under 1 min")
        XCTAssertEqual(DesktopCard.notice("Done.").taskLines == nil, true)
    }

    func testALongTaskIsCutTo48CharactersWithAnEllipsis() async {
        let task = DesktopTask(text: String(repeating: "word ", count: 30), startedAt: t0)
        let chip = DesktopTaskChip.make(task: task, now: t0, showTime: true)
        XCTAssertLessThanOrEqual(chip.task.count, DesktopTaskChip.maxCharacters)
        XCTAssertTrue(chip.task.hasSuffix("…"))
        XCTAssertEqual(chip.running, "under 1 min")
    }

    func testTheRunningTimeCountsHours() async {
        XCTAssertEqual(DesktopTaskChip.runningText(seconds: 59), "under 1 min")
        XCTAssertEqual(DesktopTaskChip.runningText(seconds: 60), "1 min")
        XCTAssertEqual(DesktopTaskChip.runningText(seconds: 65 * 60), "1 h 5 min")
        XCTAssertEqual(DesktopTaskChip.runningText(seconds: 120 * 60), "2 h")
    }

    func testOnlyATaskCardHasTaskLines() async {
        XCTAssertNil(DesktopCard.notice("Done.").taskLines)
        XCTAssertNil(DesktopCard.question("Which one?").taskLines)
    }

    func testTheChipFramesBelowACardAtTheHelpersSide() async {
        let screens = [DesktopRect(x: 0, y: 0, width: 1440, height: 900)]
        let pet = DesktopRect(x: 1000, y: 100, width: 120, height: 120)
        let card = DesktopCardPlacement.frame(size: (330, 90), anchor: DesktopRect(x: 1120, y: 120, width: 40, height: 40), target: nil, screens: screens,
                                              side: .right, pet: pet)
        let chip = DesktopCardPlacement.frame(size: (250, 50), anchor: DesktopRect(x: 1120, y: 120, width: 40, height: 40), target: card, screens: screens,
                                              side: .right, pet: pet)
        XCTAssertFalse(DesktopCardPlacement.overlap(chip, card) > 0, "the chip stays off the card")
        XCTAssertTrue(screens[0].contains(DesktopPoint(x: chip.x, y: chip.y)))
    }

    private func entry(steps: Int, cost: Double?, tokens: Int?, running: Bool) -> DesktopActivity.Entry {
        let activity = DesktopActivity()
        activity.start(request: "play chess", source: .voice, at: t0)
        for index in 0..<steps { activity.step(DesktopStepRecord(step: index + 1, firstToken: nil, model: 1, actions: 0, settle: 0, picture: 0, usage: nil)) }
        activity.addCost(cost: cost, tokens: tokens)
        if !running { activity.finish(kind: .done, summary: "Done.", at: t0) }
        return activity.entries(at: t0)[0]
    }

    func testTheCostShowsAsAnEstimateWhileRunningAndAfter() async {
        XCTAssertEqual(DesktopHelperLog.costText(entry(steps: 2, cost: 0.08, tokens: 5_000, running: true)), "Cost so far about $0.08 (estimate)")
        XCTAssertEqual(DesktopHelperLog.costText(entry(steps: 2, cost: 0.31, tokens: 5_000, running: false)), "Cost about $0.31 (estimate)")
    }

    func testWithoutAPriceTheLogShowsTokensAndWithNothingItSaysSo() async {
        XCTAssertEqual(DesktopHelperLog.costText(entry(steps: 1, cost: nil, tokens: 52_000, running: true)), "Used about 52,000 tokens so far")
        XCTAssertEqual(DesktopHelperLog.costText(entry(steps: 1, cost: nil, tokens: nil, running: false)), "Cost not reported")
        XCTAssertNil(DesktopHelperLog.costText(entry(steps: 0, cost: nil, tokens: nil, running: false)), "a request with no model step has no cost line")
    }

    func testTheCostReachesTheHelperLogRow() async {
        let rows = DesktopHelperLog.rows(from: [entry(steps: 1, cost: 0.08, tokens: 1_000, running: true)], now: t0)
        XCTAssertEqual(rows.first?.cost, "Cost so far about $0.08 (estimate)")
        XCTAssertEqual(rows.first?.ending, "Running")
    }
}
