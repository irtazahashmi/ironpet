import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class TimeSectionTests: XCTestCase {
    private func summary(_ total: Int) -> TimeSummary { TimeSummary(since: Date(), until: Date(), totalMinutes: total, apps: []) }

    func testDurationsReadAsHoursAndMinutes() {
        XCTAssertEqual(TimeFormat.duration(125), "2 h 05 m")
        XCTAssertEqual(TimeFormat.duration(60), "1 h 00 m")
        XCTAssertEqual(TimeFormat.duration(45), "45 m")
        XCTAssertEqual(TimeFormat.duration(0), "0 m")
        XCTAssertEqual(TimeFormat.duration(-5), "0 m")
        XCTAssertEqual(TimeFormat.duration(31 * 60 + 40), "31 h 40 m")
    }

    func testABarIsTheShareOfTheLongestRow() {
        XCTAssertEqual(TimeFormat.fraction(30, of: 60), 0.5)
        XCTAssertEqual(TimeFormat.fraction(60, of: 60), 1)
        XCTAssertEqual(TimeFormat.fraction(90, of: 60), 1)
        XCTAssertEqual(TimeFormat.fraction(10, of: 0), 0)
    }

    func testTheChangeAgainstTheWeekBefore() {
        XCTAssertEqual(TimeFormat.change(current: 31 * 60 + 40, previous: 29 * 60 + 10), "2 h 30 m more than the week before")
        XCTAssertEqual(TimeFormat.change(current: 100, previous: 130), "30 m less than the week before")
        XCTAssertEqual(TimeFormat.change(current: 100, previous: 100), "the same as the week before")
        XCTAssertNil(TimeFormat.change(current: 100, previous: nil))
    }

    func testTheWeekLabelAndTheSchedule() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        let monday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23))!
        XCTAssertEqual(TimeFormat.week(starting: monday, calendar: calendar), "23 to 29 Nov")
        XCTAssertEqual(TimeFormat.schedule(Config.Review(), calendar: calendar), "Friday at 16:00")
        XCTAssertEqual(TimeFormat.schedule(Config.Review(weekday: 2, hour: 9, minute: 5), calendar: calendar), "Monday at 09:05")
    }

    func testTheEmptyStateFollowsCaptureAndData() {
        XCTAssertEqual(TimeFormat.content(captureEnabled: false, today: summary(30), week: summary(30)), .captureOff)
        XCTAssertEqual(TimeFormat.content(captureEnabled: true, today: summary(0), week: summary(0)), .empty)
        XCTAssertEqual(TimeFormat.content(captureEnabled: true, today: summary(0), week: summary(30)), .list)
    }

    func testTheNextReviewLineSaysWhyItWillNotRun() {
        XCTAssertEqual(TimeFormat.nextReview(Config.Review(), captureEnabled: true), "The next review runs on Friday at 16:00.")
        XCTAssertTrue(TimeFormat.nextReview(Config.Review(), captureEnabled: false).contains("needs screen capture"))
        XCTAssertTrue(TimeFormat.nextReview(Config.Review(enabled: false), captureEnabled: true).contains("is off"))
    }

    func testSettingsExplainACaptureOffReviewAndStaySilentOtherwise() {
        XCTAssertNotNil(WeeklyReviewText.blocker(review: Config.Review(), captureEnabled: false))
        XCTAssertNil(WeeklyReviewText.blocker(review: Config.Review(), captureEnabled: true))
        XCTAssertNil(WeeklyReviewText.blocker(review: Config.Review(enabled: false), captureEnabled: false), "off needs no explanation")
        XCTAssertEqual(WeeklyReviewText.status(review: Config.Review(), captureEnabled: true), "Runs on Friday at 16:00".replacingOccurrences(of: "Friday", with: Calendar.current.weekdaySymbols[5]))
        XCTAssertEqual(WeeklyReviewText.status(review: Config.Review(enabled: false), captureEnabled: true), "Off")
        XCTAssertEqual(WeeklyReviewText.status(review: Config.Review(), captureEnabled: false), "Waiting for screen capture")
    }

    func testARuleNeedsBothFieldsAndANewPattern() {
        let rules = [Config.Review.ProjectRule(pattern: "github.com/acme/*", project: "Acme")]
        XCTAssertTrue(WeeklyReviewText.canAdd(pattern: "linear.app/acme/*", project: "Acme", to: rules))
        XCTAssertFalse(WeeklyReviewText.canAdd(pattern: "GitHub.com/acme/*", project: "Other", to: rules))
        XCTAssertFalse(WeeklyReviewText.canAdd(pattern: "  ", project: "Acme", to: rules))
        XCTAssertFalse(WeeklyReviewText.canAdd(pattern: "x", project: "", to: rules))
    }

    func testTheTimeRowListsAfterTheOthersAndOnlyWhenAsked() {
        let without = IronPetSection.shown(chat: true, transcripts: true, automations: true)
        XCTAssertFalse(without.contains(.time))
        let with = IronPetSection.shown(chat: true, transcripts: true, automations: true, today: true, time: true)
        XCTAssertEqual(with.last, .time)
        XCTAssertEqual(with.firstIndex(of: .today).map { $0 + 1 }, with.firstIndex(of: .time), "Time follows Today, so earlier rows keep their shortcut")
    }

    func testTheWindowModelFallsBackToChatWhenTimeIsHidden() {
        let model = IronPetWindowModel(defaults: UserDefaults(suiteName: "ironpet-time-tests") ?? .standard)
        model.timeShown = true
        model.section = .time
        model.timeShown = false
        XCTAssertEqual(model.section, .chat)
    }

    func testOnlyTheReviewsItemsGetAutomateThis() {
        let review = ReviewAPI()
        let ours = TaskSuggestion(id: "a", title: "Routine", origin: .automation(id: ReviewAPI.automationID, name: "Weekly review"), created: Date())
        let other = TaskSuggestion(id: "b", title: "Mail", origin: .automation(id: "gmail-watch", name: "Gmail"), created: Date())
        XCTAssertTrue(review.isReviewSuggestion(ours))
        XCTAssertFalse(review.isReviewSuggestion(other))
    }
}
