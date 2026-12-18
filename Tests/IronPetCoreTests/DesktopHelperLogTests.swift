import XCTest
@testable import IronPetCore

/// S46: the rows of the Helper log window, from synthetic entries with injected times.
@MainActor
final class DesktopHelperLogTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!
    private let us = Locale(identifier: "en_US")

    private func make() -> DesktopActivity {
        let activity = DesktopActivity()
        activity.start(request: "an hour ago", source: .voice, at: now.addingTimeInterval(-61 * 60))
        activity.finish(kind: .done, summary: "Old.", at: now.addingTimeInterval(-61 * 60))
        activity.start(request: "open Calendar", source: .voice, at: now.addingTimeInterval(-12 * 60))
        activity.action("open_app \"Calendar\"")
        activity.action("press \"Today\"")
        activity.finish(kind: .done, summary: "Opened.", at: now.addingTimeInterval(-12 * 60))
        activity.start(request: "click Merge", source: .chat, at: now.addingTimeInterval(-5 * 60))
        activity.finish(kind: .failed, summary: "No Merge button.", at: now.addingTimeInterval(-5 * 60))
        activity.start(request: "why did the build fail", source: .voice, at: now.addingTimeInterval(-60))
        activity.action("passed the request to Bunny: needs an answer")
        activity.handedOver(to: "Bunny")
        activity.finish(kind: .done, summary: "Passed to Bunny", at: now.addingTimeInterval(-60))
        activity.start(request: "close the tab", source: .voice, at: now)
        return activity
    }

    private func rows(_ activity: DesktopActivity) -> [DesktopHelperLog.Row] {
        DesktopHelperLog.rows(from: activity.entries(limit: DesktopActivity.maxEntries, at: now), now: now, timeZone: utc, locale: us)
    }

    func testFourRowsInOrderWithTheirSourceEndingAndAge() async {
        let list = rows(make())
        XCTAssertEqual(list.map(\.words), ["close the tab", "why did the build fail", "click Merge", "open Calendar"])
        XCTAssertEqual(list.map(\.source), ["Spoken", "Spoken", "Sent by the main agent", "Spoken"])
        XCTAssertEqual(list.map(\.ending), ["Running", "Handed over to Bunny", "Failed", "Done"])
        XCTAssertEqual(list.map(\.ago), ["just now", "1 min ago", "5 min ago", "12 min ago"])
        XCTAssertEqual(list.map(\.answer), [nil, "Passed to Bunny", "No Merge button.", "Opened."])
        XCTAssertEqual(list[3].actions, ["open_app \"Calendar\"", "press \"Today\""])
        XCTAssertEqual(list[0].actions, [])
    }

    func testTheClockTimeUsesTheGivenZoneAndLocale() async {
        let list = rows(make())
        // 1_800_000_000 is 2027-01-15 08:00:00 UTC.
        // The locale puts a narrow no-break space before AM.
        XCTAssertEqual(list[0].time.replacingOccurrences(of: "\u{202F}", with: " "), "8:00 AM")
        XCTAssertEqual(list[3].time.replacingOccurrences(of: "\u{202F}", with: " "), "7:48 AM")
    }

    func testStoppedAndDeclinedHaveTheirOwnEnding() async {
        let activity = DesktopActivity()
        for (kind, name) in [(DesktopAgentResult.Kind.stopped, "a"), (.declined, "b")] {
            activity.start(request: name, source: .voice, at: now)
            activity.finish(kind: kind, summary: "s", at: now)
        }
        XCTAssertEqual(rows(activity).map(\.ending), ["Declined", "Stopped"])
    }

    func testTwentyFiveFinishedEntriesStopAtTwentyWithUniqueIDs() async {
        let activity = DesktopActivity()
        for index in 0..<25 {
            // Two requests share each second, so a clash would show.
            let at = now.addingTimeInterval(-Double(index / 2) - 1)
            activity.start(request: "r\(index)", source: .voice, at: at)
            activity.finish(kind: .done, summary: "ok", at: at)
        }
        let list = rows(activity)
        XCTAssertEqual(list.count, 20)
        XCTAssertEqual(Set(list.map(\.id)).count, 20)
        XCTAssertEqual(list.map(\.id), rows(activity).map(\.id), "stable between reads")
    }

    // S69
    func testDroppedSentencesAreRowsMergedByTime() async {
        let activity = make()
        func decision(_ ago: TimeInterval, _ text: String, _ source: VoiceGateDecision.Source, _ confidence: Float, _ outcome: VoiceGateDecision.Outcome) -> VoiceGateDecision {
            VoiceGateDecision(at: now.addingTimeInterval(-ago), source: source, text: text,
                              verdict: VoiceGateVerdict(basis: .model, label: .noise, confidence: confidence), outcome: outcome)
        }
        let log = VoiceGateLog()
        log.record(decision(8 * 60, "Bon app\u{00E9}tit", .helper, 0.91, .dropped))
        log.record(decision(4 * 60, "the weather", .voiceMode, 0.90, .dropped))
        log.record(decision(3 * 60, "open Safari", .helper, 0.10, .sent))
        log.record(decision(2 * 60, "Mm-hmm.", .helper, 0.97, .dropped))
        let list = DesktopHelperLog.rows(from: activity.entries(limit: DesktopActivity.maxEntries, at: now),
                                         dropped: log.droppedHelperSentences(at: now), now: now, timeZone: utc, locale: us)
        XCTAssertEqual(list.map(\.words), ["close the tab", "why did the build fail", "Mm-hmm.", "click Merge", "Bon app\u{00E9}tit", "open Calendar"])
        let dropped = list.filter { $0.ending.hasPrefix("Dropped") }
        XCTAssertEqual(dropped.map(\.ending), ["Dropped by the voice gate (noise 0.97)", "Dropped by the voice gate (noise 0.91)"])
        XCTAssertTrue(dropped.allSatisfy { $0.source == "Spoken" && $0.actions.isEmpty && $0.answer == nil })
        XCTAssertEqual(Set(list.map(\.id)).count, list.count)
    }

    func testTheS46RowsStandWithNoDroppedSentences() async {
        let activity = make()
        XCTAssertEqual(DesktopHelperLog.rows(from: activity.entries(limit: 20, at: now), dropped: [], now: now, timeZone: utc, locale: us),
                       rows(activity))
    }

    func testNoEntriesNoRows() async {
        XCTAssertEqual(rows(DesktopActivity()), [])
    }
}
