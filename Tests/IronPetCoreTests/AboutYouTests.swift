@testable import IronPetKit
import XCTest
@testable import IronPetCore

@MainActor
final class AboutYouTests: XCTestCase {
    private var store: EntityMemoryStore!

    // The setUp and every test are async: on Linux a sync method of a @MainActor XCTestCase cannot be cast to a plain test function and the runner aborts at discovery.
    override func setUp() async throws {
        try await super.setUp()
        TestMemory.isolate()
        store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
    }

    private func answered(hours: [String] = [AboutYou.weekdays9to6], hoursOther: String = "", nudging: [String] = [AboutYou.quietly],
                          days: String = "Meetings and email, with focused work in between",
                          offload: [String] = ["Staying on top of email", "Remembering follow-ups"],
                          forgetting: String = "Replying to people after meetings") -> AboutYou {
        var chat = AboutYou()
        chat.answer(other: days)
        chat.answer(picks: hours, other: hoursOther)
        chat.answer(picks: nudging)
        chat.answer(picks: offload)
        chat.answer(other: forgetting)
        return chat
    }

    private var memoryFacts: [String] { store.claims(of: "me").map(\.text) }

    // MARK: S1 the summary reflects the answers and they reach memory

    func testAfterFiveAnswersTheChatShowsASummaryOfThreeOrFourLines() async {
        let chat = answered()
        XCTAssertEqual(chat.phase, .summary)
        XCTAssertTrue((3...4).contains(chat.summary.count), "\(chat.summary)")
        XCTAssertTrue(chat.summary.contains { $0.contains("email") })
        XCTAssertTrue(chat.summary.contains { $0.contains("follow-ups") })
        XCTAssertTrue(chat.summary.contains { $0.contains("Replying to people after meetings") })
        XCTAssertTrue(chat.summary.last?.contains("stay quiet") == true)
        XCTAssertTrue(chat.summary.last?.contains("weekdays 9 to 6") == true)
    }

    func testTheQuestionsComeInTheDesignOrder() async {
        var chat = AboutYou()
        var asked: [AboutYouQuestion] = []
        while let q = chat.question {
            asked.append(q)
            chat.answer(picks: [q.chips[0]])
        }
        XCTAssertEqual(asked, [.days, .hours, .nudging, .offload, .forgetting])
    }

    func testSavingWritesOneFactPerAnswerToTheAboutMePage() async {
        let saved = answered().save(into: store)
        XCTAssertEqual(saved.count, 5)
        XCTAssertEqual(Set(memoryFacts), [
            "Spends most days on: Meetings and email, with focused work in between",
            "Usually works: Weekdays, 9 to 6",
            "Prefers to be nudged: Quietly, only when it matters",
            "Would like help with: Staying on top of email, Remembering follow-ups",
            "Often forgets or drops: Replying to people after meetings",
        ])
    }

    func testSavingTwiceDoesNotDuplicateFacts() async {
        let chat = answered()
        chat.save(into: store)
        XCTAssertEqual(chat.save(into: store).count, 5)
        XCTAssertEqual(memoryFacts.count, 5)
    }

    func testMemoryAPISavesTheAnswers() async {
        let api = MemoryAPI(services: { nil }, pages: { self.store })
        XCTAssertEqual(api.saveAboutYou(answered()).count, 5)
        XCTAssertEqual(api.claims(of: "me").count, 5)
    }

    // MARK: S2 change one answer

    func testChangeSomethingAsksOneQuestionAgainAndTheSummaryUpdates() async {
        var chat = answered()
        let before = chat.summary
        chat.change(.offload)
        XCTAssertEqual(chat.phase, .asking(.offload))
        chat.answer(picks: ["Prepping for meetings"])
        XCTAssertEqual(chat.phase, .summary, "goes straight back to the summary")
        XCTAssertNotEqual(chat.summary, before)
        XCTAssertTrue(chat.summary.contains { $0.contains("meeting") && !$0.contains("follow-ups you promised") })
        XCTAssertFalse(chat.summary.contains { $0.contains("email") })
        XCTAssertEqual(chat.answers[.offload]?.picks, ["Prepping for meetings"])
        XCTAssertEqual(chat.answers[.days]?.text, "Meetings and email, with focused work in between", "the other answers stay")
    }

    func testCancellingAChangeKeepsTheOldAnswer() async {
        var chat = answered()
        chat.change(.nudging)
        chat.cancelChange()
        XCTAssertEqual(chat.phase, .summary)
        XCTAssertEqual(chat.answers[.nudging]?.picks, [AboutYou.quietly])
    }

    func testChangedAnswerIsWhatMemoryReceives() async {
        var chat = answered()
        chat.change(.forgetting)
        chat.answer(picks: ["Deadlines"])
        chat.save(into: store)
        XCTAssertTrue(memoryFacts.contains("Often forgets or drops: Deadlines"))
        XCTAssertFalse(memoryFacts.contains { $0.contains("Replying to people") })
    }

    func testChangingAnAnswerAfterSavingEditsTheFactInsteadOfAddingOne() async {
        var chat = answered()
        let first = chat.save(into: store)
        chat.change(.forgetting)
        chat.answer(picks: ["Deadlines"])
        let second = chat.save(into: store, previous: first)
        XCTAssertNotNil(second[.forgetting])
        XCTAssertEqual(second.count, 5)
        XCTAssertEqual(memoryFacts.count, 5)
        XCTAssertTrue(memoryFacts.contains("Often forgets or drops: Deadlines"))
        XCTAssertFalse(memoryFacts.contains { $0.contains("Replying to people") })
    }

    // MARK: S3 settings from the answers

    func testQuietAndWeekdaysNineToSixSetTheNudgeSettings() async {
        let nudges = answered().nudges(over: Config.Nudges())
        XCTAssertEqual(nudges.mode, .quiet)
        XCTAssertEqual(nudges.workHours, Config.Nudges.WorkHours(enabled: true, start: "09:00", end: "18:00", weekdays: ["mon", "tue", "wed", "thu", "fri"]))
    }

    func testNoNudgeOutsideTheWorkHours() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!   // 16 Nov 2026 is a Monday
        }
        var nudges = answered().nudges(over: Config.Nudges())
        XCTAssertTrue(nudges.allowsReminder(at: at(16, 10), calendar: calendar))
        XCTAssertTrue(nudges.allowsReminder(at: at(16, 9), calendar: calendar), "the start is inside")
        XCTAssertFalse(nudges.allowsReminder(at: at(16, 8, 59), calendar: calendar))
        XCTAssertFalse(nudges.allowsReminder(at: at(16, 18), calendar: calendar), "the end is outside")
        XCTAssertFalse(nudges.allowsReminder(at: at(16, 22), calendar: calendar))
        XCTAssertFalse(nudges.allowsReminder(at: at(21, 11), calendar: calendar), "Saturday")
        XCTAssertFalse(nudges.allowsReminder(at: at(22, 11), calendar: calendar), "Sunday")
        // Quiet mode also holds back the optional bubbles inside the hours, which reminders ignore.
        XCTAssertFalse(nudges.allowsAnnouncement(at: at(16, 10), calendar: calendar))
        nudges.mode = .proactive
        XCTAssertTrue(nudges.allowsAnnouncement(at: at(16, 10), calendar: calendar))
        XCTAssertFalse(nudges.allowsAnnouncement(at: at(16, 20), calendar: calendar))
    }

    func testTheDefaultsNudgeAtAnyTime() async {
        let nudges = Config.Nudges()
        XCTAssertEqual(nudges.mode, .proactive)
        XCTAssertTrue(nudges.allowsReminder(at: Date(timeIntervalSince1970: 0)))
        XCTAssertTrue(nudges.allowsAnnouncement(at: Date(timeIntervalSince1970: 0)))
    }

    func testAWindowPastMidnightBelongsToTheDayItStarts() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let hours = Config.Nudges.WorkHours(enabled: true, start: "22:00", end: "02:00", weekdays: ["mon"])
        func at(_ day: Int, _ hour: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour))! }
        XCTAssertTrue(hours.contains(at(16, 23), calendar: calendar))
        XCTAssertTrue(hours.contains(at(17, 1), calendar: calendar), "Tuesday 01:00 is still Monday's window")
        XCTAssertFalse(hours.contains(at(16, 1), calendar: calendar), "Monday 01:00 belongs to Sunday's window")
        XCTAssertFalse(hours.contains(at(17, 23), calendar: calendar))
    }

    func testFreeTextHoursAreParsed() async {
        XCTAssertEqual(AboutYou.parseHours("Weekdays, 9 to 6, with a long lunch"),
                       Config.Nudges.WorkHours(enabled: true, start: "09:00", end: "18:00"))
        XCTAssertEqual(AboutYou.parseHours("weekends 10am-4pm")?.weekdays, ["sat", "sun"])
        XCTAssertEqual(AboutYou.parseHours("8:30 until 5:30 every day")?.start, "08:30")
        XCTAssertEqual(AboutYou.parseHours("8:30 until 5:30 every day")?.end, "17:30")
        XCTAssertNil(AboutYou.parseHours("whenever I feel like it"))
    }

    func testFreeTextHoursWithNoTimeLeaveTheSettingsAlone() async {
        let current = Config.Nudges(mode: .proactive, workHours: .init(enabled: true, start: "07:00", end: "15:00"))
        let nudges = answered(hours: [], hoursOther: "late, mostly", nudging: []).nudges(over: current)
        XCTAssertEqual(nudges, current)
    }

    func testAnyTimeTurnsTheWorkHoursOff() async {
        let current = Config.Nudges(mode: .quiet, workHours: .init(enabled: true))
        XCTAssertFalse(answered(hours: [AboutYou.anyTime], nudging: [AboutYou.proactively]).nudges(over: current).workHours.enabled)
        XCTAssertEqual(answered(hours: [AboutYou.anyTime], nudging: [AboutYou.proactively]).nudges(over: current).mode, .proactive)
    }

    func testNudgesSurviveTheConfigFileAndAreClamped() async throws {
        var config = Config()
        config.nudges = answered().nudges(over: config.nudges)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-nudges-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try config.save(to: file)
        XCTAssertEqual(Config.load(from: file).config.nudges, config.nudges)

        try Data(#"{"nudges":{"workHours":{"enabled":true,"start":"25:00","end":"nope","weekdays":["MON","funday","mon"]}}}"#.utf8).write(to: file)
        let hours = Config.load(from: file).config.nudges.workHours
        XCTAssertEqual(hours.start, "09:00")
        XCTAssertEqual(hours.end, "18:00")
        XCTAssertEqual(hours.weekdays, ["mon"])
    }

    // MARK: S4 skipping saves nothing

    func testASkippedStepLeavesMemoryAndSettingsAlone() async {
        let before = memoryFacts
        var flow = OnboardingFlow(steps: [.welcome, .aboutYou, .ready])
        flow.next()
        XCTAssertEqual(flow.current, .aboutYou)
        flow.skip()   // the chat is dropped without save() or nudges(over:)
        XCTAssertEqual(memoryFacts, before)
        XCTAssertEqual(flow.current, .ready)
        let row = flow.summary.first { $0.step == .aboutYou }
        XCTAssertNil(row?.detail)
        XCTAssertEqual(row?.settingsPage, "memory", "the ready screen offers Set up in Settings")
    }

    func testAnEmptyAnswerIsIgnored() async {
        var chat = AboutYou()
        chat.answer(picks: [], other: "   ")
        XCTAssertEqual(chat.phase, .asking(.days))
        XCTAssertTrue(chat.answers.isEmpty)
    }

    // MARK: S5 free text in the user's words

    func testFreeTextIsStoredVerbatim() async {
        let words = "Juggling Q4 planning, a baby, and way too many Slack threads"
        var chat = AboutYou()
        chat.answer(other: words)
        XCTAssertEqual(chat.answers[.days]?.other, words)
        chat.save(into: store)
        XCTAssertEqual(memoryFacts, ["Spends most days on: \(words)"])
    }

    func testFreeTextSitsNextToPickedChips() async {
        var chat = answered(offload: ["Writing and replies"])
        chat.change(.offload)
        chat.answer(picks: ["Writing and replies"], other: "Expense reports")
        chat.save(into: store)
        XCTAssertTrue(memoryFacts.contains("Would like help with: Writing and replies, Expense reports"))
        XCTAssertTrue(chat.summary.contains { $0.contains("\"Expense reports\"") })
    }
}
