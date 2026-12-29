import XCTest
@testable import IronPetKit

/// What a row of the iPhone Inbox says, and the state of its short form (#1356).
final class InboxPhoneRowTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }()
    private let english = Locale(identifier: "en_GB")
    /// Wednesday 2026-12-09, 10:00 UTC.
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))! }

    private func item(due: String?, kind: String = "email") -> RemoteSuggestion {
        RemoteSuggestion(id: "a", title: "Reply to Sam", created: now.addingTimeInterval(-360), due: due, sources: [RemoteSource(kind: kind, ref: "x")])
    }

    private func row(_ item: RemoteSuggestion, _ mode: InboxGroupingMode, _ kind: String, ticked: Bool = false) -> InboxPhoneRow {
        InboxPhoneRow(item: item, mode: mode, groupKind: kind, ticked: ticked, now: now, calendar: calendar, locale: english)
    }

    /// S9: the checkbox says Mark done or Reopen, and a row offers three actions.
    func testTheCheckboxAndTheActionsAreNamed() {
        XCTAssertEqual(row(item(due: nil), .date, "due-5").checkboxLabel, "Mark done")
        XCTAssertEqual(row(item(due: nil), .date, "due-5", ticked: true).checkboxLabel, "Reopen")
        XCTAssertEqual(InboxPhoneRow.accessibilityActions, ["Show details", "Change date", "Remove"])
    }

    /// Assumption: By date leaves out the due text when the heading says it.
    func testByDateLeavesOutADueTextTheHeadingSays() {
        XCTAssertNil(row(item(due: "2026-12-09"), .date, "due-1").due)
        XCTAssertNil(row(item(due: "2026-12-10"), .date, "due-2").due)
        XCTAssertEqual(row(item(due: "2026-12-11"), .date, "due-3").due, "Fri")
        let overdue = row(item(due: "2026-12-08"), .date, "due-0")
        XCTAssertEqual([overdue.due, "\(overdue.overdue)"], ["Yesterday", "true"])
        XCTAssertEqual(row(item(due: "2026-12-09"), .source, "email").due, "Today", "By source keeps the due text")
        XCTAssertEqual(row(item(due: nil), .date, "due-5").detail, "Email")
    }

    func testTheSpokenRowNamesTheStateTheDueDateAndTheSource() {
        XCTAssertEqual(row(item(due: "2026-12-08"), .date, "due-0").spoken, "Reply to Sam. Overdue, Yesterday. Email")
        XCTAssertEqual(row(item(due: nil), .date, "due-5", ticked: true).spoken, "Reply to Sam. Done. Email")
    }

    /// S4: the short form.
    func testTheShortFormNeedsATitleAndOneDueChoiceThatASecondTapClears() {
        var form = InboxPhoneQuickAdd()
        XCTAssertNil(form.due, "nothing is picked when it opens")
        XCTAssertFalse(form.canAdd)
        form.title = "Book a room"
        form.toggle(.today)
        XCTAssertEqual(form.due, .today)
        form.toggle(.tomorrow)
        XCTAssertEqual(form.due, .tomorrow, "one choice at a time")
        form.toggle(.tomorrow)
        XCTAssertNil(form.due, "a second tap clears it")
        form.toggle(.tomorrow)
        form.addLabel("car")
        let values = form.form(now: now, calendar: calendar)
        XCTAssertEqual([values.title, values.due ?? "", values.labels.joined()], ["Book a room", "2026-12-10", "car"])
    }
}
