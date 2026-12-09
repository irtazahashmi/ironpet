import XCTest
@testable import IronPetKit

final class InboxGroupingModeTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        return calendar
    }()

    /// Wednesday 2026-12-09, 10:00 UTC. The week runs Monday 7 to Sunday 13.
    private var now: Date { date("2026-12-09", hour: 10) }

    private func date(_ day: String, hour: Int = 12) -> Date {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour))!
    }

    private func item(_ id: String, due: String? = nil, added: String = "2026-12-09", kind: String = "chat") -> RemoteSuggestion {
        RemoteSuggestion(id: id, title: id, created: date(added), origin: "automation", due: due, sources: [RemoteSource(kind: kind, ref: "x")])
    }

    private func groups(_ items: [RemoteSuggestion], _ mode: InboxGroupingMode) -> [InboxGroup<RemoteSuggestion>] {
        RemoteSuggestion.groups(items, mode: mode, now: now, calendar: calendar)
    }

    /// S1: the date buckets in order, each with its count, and items without a due date last.
    func testByDateUsesTheSixBucketsInOrder() {
        let result = groups([item("later", due: "2026-12-20"), item("none"), item("week", due: "2026-12-12"), item("tomorrow", due: "2026-12-10"),
                             item("today", due: "2026-12-09"), item("over", due: "2026-12-01")], .date)
        XCTAssertEqual(result.map(\.title), ["Overdue", "Today", "Tomorrow", "This week", "Later", "No due date"])
        XCTAssertEqual(result.map(\.items.count), [1, 1, 1, 1, 1, 1])
        XCTAssertEqual(result.map(\.items).map { $0.map(\.id) }, [["over"], ["today"], ["tomorrow"], ["week"], ["later"], ["none"]])
    }

    func testABucketWithNoItemsIsLeftOut() {
        XCTAssertEqual(groups([item("a", due: "2026-12-09")], .date).map(\.title), ["Today"])
        XCTAssertTrue(groups([], .date).isEmpty)
    }

    /// S2
    func testAnItemDueYesterdayIsOverdue() {
        XCTAssertEqual(groups([item("a", due: "2026-12-08")], .date).map(\.title), ["Overdue"])
    }

    func testThisWeekStopsAtTheEndOfTheCalendarWeek() {
        XCTAssertEqual(groups([item("sun", due: "2026-12-13")], .date).map(\.title), ["This week"])
        XCTAssertEqual(groups([item("mon", due: "2026-12-14")], .date).map(\.title), ["Later"])
    }

    func testInsideABucketTheEarliestDueDayComesFirstThenTheNewestAdded() {
        let result = groups([item("c", due: "2026-12-12", added: "2026-12-01"), item("b", due: "2026-12-11", added: "2026-12-02"),
                             item("a", due: "2026-12-11", added: "2026-12-05")], .date)
        XCTAssertEqual(result[0].items.map(\.id), ["a", "b", "c"])
    }

    /// S1: no due date, and a due text that is not a date, sit under No due date, split by the day added.
    func testItemsWithoutADateAreSplitByTheDayTheyWereAdded() {
        let result = groups([item("old", added: "2026-11-20"), item("today"), item("yest", added: "2026-12-08"), item("text", due: "Friday", added: "2026-12-07"),
                             item("bad", due: "2026-13-45", added: "2026-12-09")], .date)
        XCTAssertEqual(result.map(\.title), ["No due date"])
        XCTAssertEqual(result[0].added.map(\.title), ["Today", "Yesterday", "This week", "Older"])
        XCTAssertEqual(result[0].added.map { $0.items.map(\.id) }, [["today", "bad"].sorted(by: >), ["yest"], ["text"], ["old"]])
        XCTAssertEqual(result[0].items.count, 5)
    }

    func testOnlyTheNoDueDateGroupHasAddedSubgroups() {
        XCTAssertTrue(groups([item("a", due: "2026-12-09")], .date)[0].added.isEmpty)
    }

    /// S3
    func testNoGroupingIsOneListNewestFirstWithNoHeadings() {
        let result = groups([item("a", added: "2026-12-01"), item("b", added: "2026-12-05", kind: "meeting"), item("c", added: "2026-12-03")], .none)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].items.map(\.id), ["b", "c", "a"])
        XCTAssertFalse(InboxGroupingMode.none.showsHeadings)
        XCTAssertTrue(groups([], .none).isEmpty)
    }

    func testBySourceKeepsTheOriginGroups() {
        let result = groups([item("a", kind: "meeting"), item("b", kind: "chat")], .source)
        XCTAssertEqual(Set(result.map(\.kind)), ["meeting", "chat"])
        XCTAssertTrue(InboxGroupingMode.source.showsHeadings)
    }

    /// S5: the filter is applied before grouping, so changing the mode never brings an item back.
    func testALabelFilterStillAppliesInEveryMode() {
        let items = [RemoteSuggestion(id: "a", title: "a", due: "2026-12-09", labels: ["Car"]), RemoteSuggestion(id: "b", title: "b", due: "2026-12-01")]
        let shown = RemoteSuggestion.filter(items, label: "car")
        for mode in InboxGroupingMode.allCases {
            XCTAssertEqual(groups(shown, mode).flatMap(\.items).map(\.id), ["a"], "\(mode)")
        }
    }

    /// S4: each device keeps its own mode under its own key, and a missing or unknown value is By source.
    func testTheStoreRemembersTheModePerKey() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "InboxGroupingModeTests"))
        defaults.removePersistentDomain(forName: "InboxGroupingModeTests")
        defer { defaults.removePersistentDomain(forName: "InboxGroupingModeTests") }
        let mac = InboxGroupingStore(defaults: defaults, key: InboxGroupingStore.macKey)
        let phone = InboxGroupingStore(defaults: defaults, key: InboxGroupingStore.phoneKey)
        XCTAssertEqual(mac.mode, .source)
        mac.mode = .date
        XCTAssertEqual(InboxGroupingStore(defaults: defaults, key: InboxGroupingStore.macKey).mode, .date)
        XCTAssertEqual(phone.mode, .source)
        phone.mode = .none
        XCTAssertEqual(mac.mode, .date)
        defaults.set("bogus", forKey: InboxGroupingStore.macKey)
        XCTAssertEqual(mac.mode, .source)
    }
}
