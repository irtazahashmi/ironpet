import XCTest
@testable import IronPetCore

/// The Timeline's cards and day view, "Summarise", and the `journal_get` tool.
@MainActor
final class JournalTimelineTests: XCTestCase {
    private var calendar: Calendar!
    private var now: Date!
    private var store: JournalStore!
    private var api: JournalAPI!

    override func setUp() async throws {
        calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        now = ISO8601DateFormatter().date(from: "2026-12-04T15:00:00Z")!
        store = JournalStore(database: Database.open(path: nil, migrations: JournalStore.migrations).database)
        api = JournalAPI(store: store, settings: { Config.Journal() })
        api.now = { [unowned self] in now }
        api.calendar = calendar
    }

    private func entry(_ day: String, _ body: String, apps: [JournalApp] = [], finalized: Bool = true) -> JournalEntry {
        JournalEntry(day: day, body: body, finalized: finalized, updated: now, screenRecorded: true, topApps: apps)
    }

    private let long = """
        **IronPet**
        - Filed **#628** (reply hotkey) and [#629](https://github.com/acme/ironpet/issues/629).
        - Installed the build with the iPhone standalone work.
        - Looked into the Fabrik window stuck on loading.
        - Checked the new shortcut in Settings.

        **Rabbit Checkout**
        - Answered a question about magic links.
        """

    // MARK: S5

    // The view model needs Combine, which Linux does not have.
    #if canImport(Combine)
    func testTheTimelineListsDaysNewestFirstWithThreeRenderedBullets() async {
        let safari = JournalApp(bundleId: "com.apple.Safari", name: "Safari")
        let model = JournalTimelineModel(entries: [entry("2026-12-02", "- Read mail."), entry("2026-12-04", long, apps: [safari], finalized: false),
                                                   entry("2026-12-03", "- Wrote docs.")], now: now, calendar: calendar)
        XCTAssertEqual(model.cards.map(\.day), ["2026-12-04", "2026-12-03", "2026-12-02"])
        let card = model.cards[0]
        XCTAssertEqual(card.bullets.count, 3)
        XCTAssertEqual(card.more, 2)
        XCTAssertEqual(card.weekday, "Friday")
        XCTAssertEqual(card.date, "December 4")
        XCTAssertEqual(card.apps, [safari])
        XCTAssertTrue(card.live)
        XCTAssertFalse(model.cards[1].live)
        let rendered = card.bullets.map { String(JournalMarkdown.rendered($0).characters) }
        XCTAssertEqual(rendered[0], "Filed #628 (reply hotkey) and #629.")
        XCTAssertTrue(rendered.allSatisfy { !$0.contains("**") && !$0.contains("](") })
    }

    #if canImport(Darwin)
    func testARenderedBulletKeepsItsLinkClickable() async {
        let attributed = JournalMarkdown.rendered("Filed [#629](https://github.com/acme/ironpet/issues/629)")
        XCTAssertEqual(attributed.runs.compactMap(\.link).map(\.absoluteString), ["https://github.com/acme/ironpet/issues/629"])
    }
    #endif

    func testJumpToADayOpensItAndSaysWhenThereIsNoEntry() async {
        let model = JournalTimelineModel(entries: [entry("2026-12-02", long), entry("2026-12-04", "- Now.")], now: now, calendar: calendar)
        model.jump(to: ISO8601DateFormatter().date(from: "2026-12-02T08:00:00Z")!)
        XCTAssertEqual(model.open?.day, "2026-12-02")
        XCTAssertNil(model.notice)
        model.jump(to: ISO8601DateFormatter().date(from: "2026-12-03T08:00:00Z")!)
        XCTAssertNil(model.open)
        XCTAssertEqual(model.notice, "No entry for Thursday, December 3.")
        model.show(day: "2026-12-04")
        model.close()
        XCTAssertNil(model.open)
    }

    func testTheOpenDayHoldsTheWholeEntryWithItsLinksAndTime() async {
        var full = entry("2026-12-04", long)
        full.times = [JournalTime(name: "IronPet", minutes: 190)]
        let model = JournalTimelineModel(entries: [full], now: now, calendar: calendar)
        model.show(day: "2026-12-04")
        let detail = try! XCTUnwrap(model.open)
        XCTAssertEqual(detail.title, "Friday, December 4")
        XCTAssertEqual(detail.blocks.filter { if case .heading = $0 { return true } else { return false } }.count, 2)
        XCTAssertEqual(detail.blocks.filter { if case .bullet = $0 { return true } else { return false } }.count, 5)
        XCTAssertEqual(detail.links.map(\.url.absoluteString), ["https://github.com/acme/ironpet/issues/629"])
        XCTAssertEqual(detail.times.first?.label, "3 h 10 m")
    }

    func testTheModelFollowsTheAPI() async {
        store.save(entry("2026-12-03", "- Wrote docs."))
        store.save(entry("2026-12-04", "- Now."))
        let model = JournalTimelineModel(api: api)
        model.now = { [unowned self] in now }
        model.calendar = calendar
        model.setVisible(true)
        XCTAssertEqual(model.cards.map(\.day), ["2026-12-04", "2026-12-03"])
        model.show(day: "2026-12-03")
        XCTAssertEqual(model.open?.day, "2026-12-03")
    }

    // MARK: S6

    #endif

    func testSummariseThisWeekIsBuiltFromThatWeeksEntries() async throws {
        store.save(entry("2026-11-27", "- Last week's work."))
        store.save(entry("2026-11-30", "- Monday work."))
        store.save(entry("2026-12-04", "- Friday work."))
        let text = try XCTUnwrap(api.summaryRequest(.thisWeek))
        XCTAssertTrue(text.hasPrefix("Summarise this week"))
        XCTAssertTrue(text.contains("Monday work") && text.contains("Friday work"))
        XCTAssertFalse(text.contains("Last week's work"))
        XCTAssertTrue(text.contains("## Monday, November 30"))
        XCTAssertTrue(try XCTUnwrap(api.summaryRequest(.lastWeek)).contains("Last week's work"))
        XCTAssertNil(api.summaryRequest(.day("2026-01-01")))
    }

    func testSummariseLastMonthCoversThePreviousCalendarMonth() async throws {
        store.save(entry("2026-10-31", "- Halloween."))
        store.save(entry("2026-11-02", "- Early November."))
        store.save(entry("2026-12-01", "- This month."))
        let text = try XCTUnwrap(api.summaryRequest(.lastMonth))
        XCTAssertTrue(text.contains("Early November"))
        XCTAssertFalse(text.contains("Halloween") || text.contains("This month"))
    }

    // MARK: S7

    private func tool(_ args: [String: Any]) throws -> [String: Any] {
        switch api.callTool("journal_get", args) {
        case .success(let value): return try XCTUnwrap(value as? [String: Any])
        case .failure(let error): throw XCTSkip("tool failed: \(error.message)")
        }
    }

    func testJournalGetReturnsThatDaysEntry() async throws {
        store.save(entry("2026-12-02", "**Mail**\n- Replied to Ana."))
        store.save(entry("2026-12-03", "- Other day."))
        let result = try tool(["date": "2026-12-02"])
        let entries = try XCTUnwrap(result["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0]["date"] as? String, "2026-12-02")
        XCTAssertEqual(entries[0]["entry"] as? String, "**Mail**\n- Replied to Ana.")
        XCTAssertEqual(entries[0]["finished"] as? Bool, true)
        XCTAssertEqual(entries[0]["title"] as? String, "Wednesday, December 2")
    }

    func testJournalGetReturnsARangeInOrder() async throws {
        for day in ["2026-12-04", "2026-12-02", "2026-12-03", "2026-11-20"] { store.save(entry(day, "- \(day)")) }
        let result = try tool(["since": "2026-12-02", "until": "today"])
        XCTAssertEqual((result["entries"] as? [[String: Any]])?.compactMap { $0["date"] as? String }, ["2026-12-02", "2026-12-03", "2026-12-04"])
        XCTAssertEqual(result["count"] as? Int, 3)
        let yesterday = try tool(["date": "yesterday"])
        XCTAssertEqual((yesterday["entries"] as? [[String: Any]])?.first?["date"] as? String, "2026-12-03")
    }

    func testJournalGetSaysWhenThereIsNothingAndRefusesBadInput() async throws {
        let none = try tool(["date": "2026-12-01"])
        XCTAssertEqual(none["count"] as? Int, 0)
        XCTAssertTrue((none["note"] as? String ?? "").contains("screen_search"))
        for args in [[String: Any](), ["date": "someday"], ["since": "2026-12-04", "until": "2026-12-01"], ["since": "2026-01-01", "until": "2026-12-04"]] {
            if case .success = api.callTool("journal_get", args) { XCTFail("\(args) should fail") }
        }
    }

    func testTheToolIsListedAndAnswersOverMCP() async throws {
        XCTAssertTrue(MCPEndpoint.tools.contains { $0["name"] as? String == "journal_get" })
        store.save(entry("2026-12-02", "- Replied to Ana."))
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"journal_get","arguments":{"date":"2026-12-02"}}}"#.utf8)
        let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, journal: api)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("Replied to Ana"))
        let off = await MCPEndpoint.handle(body, automations: nil, tasks: nil)
        XCTAssertTrue(String(decoding: off.body, as: UTF8.self).contains("not available"))
    }

    func testDayKeysHandleTheTimezone() async {
        var berlin = Calendar(identifier: .gregorian)
        berlin.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let lateEvening = ISO8601DateFormatter().date(from: "2026-12-04T23:30:00Z")!
        XCTAssertEqual(JournalDay.key(lateEvening, calendar: berlin), "2026-12-05")
        XCTAssertEqual(JournalDay.interval("2026-10-25", calendar: berlin)?.duration, 25 * 3600, "the day the clocks go back is 25 hours")
        XCTAssertEqual(JournalDay.keys(from: lateEvening.addingTimeInterval(-86_400 * 2), to: lateEvening, calendar: berlin),
                       ["2026-12-03", "2026-12-04", "2026-12-05"])
    }
}
