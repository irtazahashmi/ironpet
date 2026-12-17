import XCTest
@testable import IronPetKit

final class MeetingTimelineTests: XCTestCase {
    private func line(_ speaker: String, _ start: TimeInterval, _ text: String) -> MeetingLine {
        MeetingLine(track: .them, start: start, text: text, speaker: speaker)
    }

    /// 10:00:00
    private let start = 36_000

    func testLinesAreSortedAndOneSpeakersRunJoins() {
        let entries = MeetingTimeline.entries(lines: [line("Ana", 30, "second."), line("Ana", 5, "First."), line("Bo", 50, "Reply.")],
                                              notes: "", startOfDay: start)
        XCTAssertEqual(entries, [.turn(label: "Ana", start: 5, text: "First. second."), .turn(label: "Bo", start: 50, text: "Reply.")])
    }

    func testNoteSplitsASpeakerRun() {
        let entries = MeetingTimeline.entries(lines: [line("Ana", 5, "One."), line("Ana", 60, "Two.")],
                                              notes: "[10:00:30] check this", startOfDay: start)
        XCTAssertEqual(entries, [.turn(label: "Ana", start: 5, text: "One."), .note(start: 30, text: "check this"),
                                 .turn(label: "Ana", start: 60, text: "Two.")])
    }

    func testNoteAtTheSameSecondAsALineGoesAfterIt() {
        let entries = MeetingTimeline.entries(lines: [line("Ana", 30, "Hello.")], notes: "[10:00:30] same time", startOfDay: start)
        XCTAssertEqual(entries, [.turn(label: "Ana", start: 30, text: "Hello."), .note(start: 30, text: "same time")])
    }

    func testNotesAfterTheLastLineAreKept() {
        let entries = MeetingTimeline.entries(lines: [line("Ana", 5, "Hi.")], notes: "[10:05:00] later", startOfDay: start)
        XCTAssertEqual(entries.last, .note(start: 300, text: "later"))
    }

    func testUntimedNoteLinesTakeThePreviousTimeOrTheMeetingStart() {
        let notes = "first\n[10:01:00] timed\nsecond untimed\n\n"
        let entries = MeetingTimeline.noteEntries(notes, startOfDay: start)
        XCTAssertEqual(entries.map(\.start), [0, 60, 60])
        XCTAssertEqual(entries.map(\.text), ["first", "timed", "second untimed"])
    }

    func testElapsedTimeWrapsPastMidnight() {
        let entries = MeetingTimeline.noteEntries("[00:10:00] after midnight", startOfDay: 23 * 3600 + 50 * 60)
        XCTAssertEqual(entries.first?.start, 1200)
    }

    func testCompactShowsTheNewestEntry() {
        let entries = MeetingTimeline.entries(lines: [line("Ana", 5, "Hi.")], notes: "[10:00:20] note", startOfDay: start)
        XCTAssertEqual(MeetingTimeline.compact(entries), .note(start: 20, text: "note"))
        XCTAssertNil(MeetingTimeline.compact([]))
    }

    func testFormat() {
        XCTAssertEqual(MeetingTimeline.format(248), "4:08")
        XCTAssertEqual(MeetingTimeline.format(3723), "1:02:03")
        XCTAssertEqual(MeetingTimeline.format(-4), "0:00")
    }

    func testAppendingStampsALineWithoutABlankLine() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 3600 * 9 + 5 * 60 + 7)
        XCTAssertEqual(MeetingNotes.appending("  hello ", at: date, to: "", calendar: calendar), "[09:05:07] hello")
        XCTAssertEqual(MeetingNotes.appending("two", at: date, to: "typed", calendar: calendar), "typed\n[09:05:07] two")
        XCTAssertEqual(MeetingNotes.appending("two", at: date, to: "typed\n", calendar: calendar), "typed\n[09:05:07] two")
        XCTAssertEqual(MeetingNotes.appending("   ", at: date, to: "typed", calendar: calendar), "typed")
    }

    func testParseAndSendRule() {
        XCTAssertEqual(MeetingNotes.entries("[09:05:07] hello\nplain\n[9:5:7] odd"),
                       [MeetingNoteEntry(wallClock: 32_707, text: "hello"), MeetingNoteEntry(wallClock: nil, text: "plain"),
                        MeetingNoteEntry(wallClock: nil, text: "[9:5:7] odd")])
        XCTAssertFalse(MeetingNotes.canSend(" \n "))
        XCTAssertTrue(MeetingNotes.canSend(" a "))
    }
}
