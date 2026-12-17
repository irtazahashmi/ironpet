import XCTest
@testable import IronPetCore

/// S164: reading the date and time forms an agent types, and the digit groups sent as key events. A fixed UTC calendar keeps the
/// result the same on every Mac.
final class DesktopDateTextTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func parse(_ text: String, current: Date? = nil) -> Date? { DesktopDateText.parse(text, current: current, calendar: calendar) }

    func testAFullDateAndTimeParsesWithoutACurrentValue() {
        XCTAssertEqual(parse("2026-12-17 14:00"), date(2026, 12, 17, 14, 0))
        XCTAssertEqual(parse("2026-12-17T09:30"), date(2026, 12, 17, 9, 30))
        XCTAssertEqual(parse("  2026-12-17 14:00  "), date(2026, 12, 17, 14, 0))
    }

    func testATimeAloneKeepsTheDayOfTheCurrentValue() {
        let current = date(2026, 12, 17, 9, 0)
        XCTAssertEqual(parse("14:30", current: current), date(2026, 12, 17, 14, 30))
        XCTAssertEqual(parse("7:05", current: current), date(2026, 12, 17, 7, 5))
    }

    func testADayAloneKeepsTheTimeOfTheCurrentValue() {
        let current = date(2026, 12, 17, 9, 45)
        XCTAssertEqual(parse("2026-12-18", current: current), date(2026, 12, 18, 9, 45))
    }

    func testTwelveHourTimesParse() {
        let current = date(2026, 12, 17, 9, 0)
        XCTAssertEqual(parse("2:30 pm", current: current), date(2026, 12, 17, 14, 30))
        XCTAssertEqual(parse("2:30pm", current: current), date(2026, 12, 17, 14, 30))
        XCTAssertEqual(parse("11:15 AM", current: current), date(2026, 12, 17, 11, 15))
        XCTAssertEqual(parse("3 pm", current: current), date(2026, 12, 17, 15, 0))
        XCTAssertEqual(parse("9am", current: current), date(2026, 12, 17, 9, 0))
        XCTAssertEqual(parse("p.m. 2:30", current: current), nil, "stray words are not a time")
    }

    func testJunkGivesNil() {
        let current = date(2026, 12, 17, 9, 0)
        for text in ["", "tomorrow", "soon", "25:00", "2026-13-40", "14:75", "noon-ish"] {
            XCTAssertNil(parse(text, current: current), text)
        }
    }

    func testAPartialValueNeedsACurrentValue() {
        XCTAssertNil(parse("14:30"), "no day to keep")
        XCTAssertNil(parse("2026-12-18"), "no time to keep")
    }

    func testTheShownTextRoundTrips() {
        let value = date(2026, 1, 5, 8, 7)
        let text = DesktopDateText.text(value, calendar: calendar)
        XCTAssertEqual(text, "2026-01-05 08:07")
        XCTAssertEqual(parse(text), value)
    }

    func testDigitGroupsSplitAtEveryNonDigit() {
        XCTAssertEqual(DesktopDateText.digitGroups("14:30"), [["1", "4"], ["3", "0"]])
        XCTAssertEqual(DesktopDateText.digitGroups("2026-12-17 14:00"),
                       [["2", "0", "2", "6"], ["1", "2"], ["1", "7"], ["1", "4"], ["0", "0"]])
        XCTAssertEqual(DesktopDateText.digitGroups("9"), [["9"]])
        XCTAssertEqual(DesktopDateText.digitGroups("2::3"), [["2"], ["3"]], "a run of separators makes one split")
        XCTAssertEqual(DesktopDateText.digitGroups("noon"), [])
        XCTAssertEqual(DesktopDateText.digitGroups(""), [])
    }

    func testOnlyAsciiDigitsCount() {
        XCTAssertEqual(DesktopDateText.digitGroups("\u{0661}\u{0662}:30"), [["3", "0"]], "Arabic-Indic digits are not typed")
    }
}
