import XCTest
@testable import IronPetCore

/// S171 to S173: the chip of the running task, and the cost the Helper log shows for it.
@MainActor
final class DesktopTaskChipTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    func testTheChipHasTheTaskAndTheTimeAndAnX() async {
        let task = DesktopTask(text: "play chess until the game ends", startedAt: t0)
        let chip = DesktopTaskChip.make(task: task, now: t0.addingTimeInterval(12 * 60 + 5))
        XCTAssertEqual(chip.task, "play chess until the game ends")
        XCTAssertEqual(chip.running, "12 min")
        XCTAssertTrue(chip.closable)
        let card = chip.card
        XCTAssertEqual(card.kind, .task)
        XCTAssertTrue(card.buttons.isEmpty)
        XCTAssertEqual(card.taskLines?.task, "play chess until the game ends")
        XCTAssertEqual(card.taskLines?.running, "12 min")
    }

    func testALongTaskIsCutTo48CharactersWithAnEllipsis() async {
        let task = DesktopTask(text: String(repeating: "word ", count: 30), startedAt: t0)
        let chip = DesktopTaskChip.make(task: task, now: t0)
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
