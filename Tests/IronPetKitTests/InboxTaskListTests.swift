import XCTest
@testable import IronPetKit

/// The rules the three Inbox screens share (#1356): due text, row text and the ticked-this-visit list.
final class InboxTaskListTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }()
    private let english = Locale(identifier: "en_GB")

    /// Wednesday 2026-12-09, 10:00 UTC. The week runs Monday 7 to Sunday 13.
    private func date(_ day: String, hour: Int = 10) -> Date {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour))!
    }

    private func due(_ text: String?) -> InboxDueText { InboxDueText.make(text, now: date("2026-12-09"), calendar: calendar, locale: english) }

    /// S9
    func testTheDueTextRule() {
        XCTAssertEqual(due(nil), InboxDueText(text: nil))
        XCTAssertEqual(due(""), InboxDueText(text: nil))
        XCTAssertEqual(due("   "), InboxDueText(text: nil))
        XCTAssertEqual(due("Friday"), InboxDueText(text: "Friday", overdue: false), "text that is not a date is shown as written, not red")
        XCTAssertEqual(due("2026-12-08"), InboxDueText(text: "Yesterday", overdue: true))
        XCTAssertEqual(due("2026-12-06"), InboxDueText(text: "6 Dec", overdue: true))
        XCTAssertEqual(due("2025-12-12"), InboxDueText(text: "12 Dec 2025", overdue: true), "last year has the year")
        XCTAssertEqual(due("2026-12-09"), InboxDueText(text: "Today"))
        XCTAssertEqual(due("2026-12-10"), InboxDueText(text: "Tomorrow"))
        XCTAssertEqual(due("2026-12-11"), InboxDueText(text: "Fri"), "a day later this week is the short weekday")
        XCTAssertEqual(due("2026-12-13"), InboxDueText(text: "Sun"), "the week ends on Sunday here")
        XCTAssertEqual(due("2026-12-14"), InboxDueText(text: "14 Dec"), "next week is the day and month")
        XCTAssertEqual(due("2027-01-05"), InboxDueText(text: "5 Jan 2027"), "next year has the year")
    }

    /// S10
    func testTheRowTextRule() {
        let created = date("2026-12-09", hour: 9)
        func text(_ mode: InboxGroupingMode, _ kind: String, _ others: String? = nil) -> String {
            InboxRowText.make(mode: mode, kind: kind, others: others, created: created, now: date("2026-12-09"), relative: { _, _ in "1 hr. ago" })
        }
        XCTAssertEqual(text(.date, "user"), "Added by you")
        XCTAssertEqual(text(.date, "email"), "Email")
        XCTAssertEqual(text(.date, "chat", "and Meeting"), "Chat and Meeting")
        XCTAssertEqual(text(.none, "meeting", "and Email, Chat"), "Meeting and Email, Chat")
        XCTAssertEqual(text(.source, "email"), "1 hr. ago")
        XCTAssertEqual(text(.source, "user", "and Chat"), "1 hr. ago")
        XCTAssertEqual(InboxRowText.relativeTime(created, created.addingTimeInterval(10)), "just now")
        XCTAssertTrue(InboxRowText.relativeTime(created, created.addingTimeInterval(3 * 3600)).contains("3"))
    }

    // MARK: S11

    private func item(_ id: String, due: String? = nil, added: String = "2026-12-09", hour: Int = 9, kind: String = "chat") -> RemoteSuggestion {
        RemoteSuggestion(id: id, title: id, created: date(added, hour: hour), origin: "automation", due: due, sources: [RemoteSource(kind: kind, ref: "x")])
    }

    private func list(_ visit: InboxVisit<RemoteSuggestion>, _ open: [RemoteSuggestion], _ mode: InboxGroupingMode = .date) -> InboxVisit<RemoteSuggestion>.List {
        visit.list(open: open, mode: mode, now: date("2026-12-09"), calendar: calendar, kind: \.groupKind, due: \.due, created: \.created)
    }

    func testATickedItemStaysInItsPlaceMarkedTickedAndLeavesTheCounts() {
        let a = item("a", due: "2026-12-09"), b = item("b", due: "2026-12-09", hour: 8), c = item("c", due: "2026-12-10")
        var visit = InboxVisit<RemoteSuggestion>()
        let before = list(visit, [a, b, c])
        XCTAssertEqual(before.groups.map(\.title), ["Today", "Tomorrow"])
        XCTAssertEqual(before.groups[0].items.map(\.id), ["a", "b"])

        visit.tick(a)
        let after = list(visit, [b, c])
        XCTAssertEqual(after.groups.map(\.title), ["Today", "Tomorrow"])
        XCTAssertEqual(after.groups[0].items.map(\.id), ["a", "b"], "the ticked row keeps its place")
        XCTAssertEqual(after.tickedIDs, ["a"])
        XCTAssertEqual(after.count(of: after.groups[0]), 1, "the group count leaves it out")
        XCTAssertEqual(after.openCount, 2)
        XCTAssertTrue(visit.isTicked("a"))
        let resolved = visit.resolvedToday([ResolvedRow(id: "a"), ResolvedRow(id: "z")])
        XCTAssertEqual(resolved.map(\.id), ["z"], "Resolved today leaves out what was ticked in this visit")
    }

    func testAReopenedItemTakesThePlaceOfTheTickedRowAndIsNotDoubled() {
        let a = item("a", due: "2026-12-09"), b = item("b", due: "2026-12-09")
        var visit = InboxVisit<RemoteSuggestion>()
        let order = list(visit, [a, b]).groups[0].items.map(\.id)
        visit.tick(a)
        // The store brings it back under a new id with the same due and created.
        var back = a
        back = RemoteSuggestion(id: InboxReopen.id(after: "a"), title: a.title, created: a.created, origin: a.origin, due: a.due, sources: a.sources)
        visit.reopened(oldID: "a", newItem: back)

        let result = list(visit, [b, back])
        XCTAssertEqual(result.tickedIDs, [])
        XCTAssertEqual(result.openCount, 2)
        XCTAssertEqual(result.count(of: result.groups[0]), 2)
        XCTAssertEqual(result.groups[0].items.count, 2, "not doubled")
        XCTAssertEqual(result.groups[0].items.map { $0.id == back.id ? "a" : $0.id }, order, "the same place")
        // Before the open list has the new item the row is gone, never shown twice.
        XCTAssertEqual(list(visit, [b]).groups[0].items.map(\.id), ["b"])
    }

    func testEndingTheVisitDropsTheTickedItems() {
        let a = item("a", due: "2026-12-09"), b = item("b", due: "2026-12-09")
        var real = InboxVisit<RemoteSuggestion>()
        real.tick(a)
        real.end()
        let result = list(real, [b])
        XCTAssertEqual(result.groups[0].items.map(\.id), ["b"])
        XCTAssertEqual(result.tickedIDs, [])
        XCTAssertEqual(real.resolvedToday([ResolvedRow(id: "a")]).map(\.id), ["a"])
    }

    func testTheSamePresenterWorksByGroupAndWithAnyItemType() {
        struct Row: Identifiable, Equatable { var id: String; var kind: String; var created: Date }
        var visit = InboxVisit<Row>()
        let rows = [Row(id: "1", kind: "email", created: date("2026-12-09", hour: 9)), Row(id: "2", kind: "chat", created: date("2026-12-09", hour: 8))]
        visit.tick(rows[0])
        let result = visit.list(open: [rows[1]], mode: .source, now: date("2026-12-09"), calendar: calendar, kind: \.kind, due: { _ in nil }, created: \.created)
        XCTAssertEqual(result.groups.map(\.kind), ["email", "chat"])
        XCTAssertEqual(result.count(of: result.groups[0]), 0)
        XCTAssertEqual(result.openCount, 1)
    }

    private struct ResolvedRow: Identifiable { var id: String }

    /// The text built without RelativeDateTimeFormatter (Linux, Windows) matches the Mac's for the ages a row shows.
    func testThePlainRelativeTextMatchesTheMacsFormatter() async throws {
        let created = date("2026-12-09", hour: 9)
        #if canImport(Darwin)
        let now = created
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.locale = Locale(identifier: "en_US")
        let ages: [TimeInterval] = [90, 6 * 60, 59 * 60, 3600, 3 * 3600, 23 * 3600, 86_400, 2 * 86_400, 6 * 86_400, 7 * 86_400, 21 * 86_400, 45 * 86_400, 400 * 86_400]
        for seconds in ages {
            let date = now.addingTimeInterval(-seconds)
            XCTAssertEqual(InboxRowText.plainRelativeTime(date, now), formatter.localizedString(for: date, relativeTo: now), "\(seconds) s")
        }
        #endif
        XCTAssertEqual(InboxRowText.plainRelativeTime(created, created.addingTimeInterval(6 * 60)), "6m ago")
    }
}
