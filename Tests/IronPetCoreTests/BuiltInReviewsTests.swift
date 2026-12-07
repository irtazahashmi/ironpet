import XCTest
@testable import IronPetCore

/// The mail and calendar checks of earlier builds: no longer added, but a kept copy carries its prompt text itself.
final class BuiltInReviewsTests: XCTestCase {
    private var directory: URL!
    private var savedDirectory: URL!

    override func setUp() {
        super.setUp()
        savedDirectory = PromptStore.directory
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("builtin-reviews-\(UUID().uuidString)")
        PromptStore.directory = directory
        PromptStore.defaultText = { Prompts.defaultText($0) }
    }

    override func tearDown() {
        PromptStore.directory = savedDirectory
        PromptStore.defaultText = { Prompts.defaultText($0) }
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testTheShippedCopyIsValidAndOff() {
        for automation in [RetiredBuiltIns.mailCalendar()] {
            XCTAssertFalse(automation.enabled, automation.id)
            XCTAssertEqual(AutomationValidator.validate(automation), [], automation.id)
        }
    }

    func testItRunsEveryHourInItsOwnSessionAndReportsToTheChat() {
        for automation in [RetiredBuiltIns.mailCalendar()] {
            XCTAssertEqual(automation.trigger.type, "interval", automation.id)
            XCTAssertEqual(automation.trigger.minutes, 60, automation.id)
            XCTAssertEqual(automation.action.effectiveSession, "own", automation.id)
            XCTAssertEqual(automation.action.effectiveReport, "chat", automation.id)
        }
    }

    // S1
    func testMailAndCalendarIsNoLongerAPrompt() {
        XCTAssertNil(Prompts.info("mail-calendar"))
        XCTAssertNil(Prompts.defaultText("mail-calendar"))
        XCTAssertFalse(Prompts.catalog.contains { $0.title == "Mail and calendar checks" })
        XCTAssertFalse(BuiltInPromptsData.all.contains { $0.id == "mail-calendar" })
    }

    // S5
    func testAKeptCopyCarriesTheDefaultTextWhenThePromptFileIsNotEdited() throws {
        var kept = RetiredBuiltIns.mailCalendar(enabled: true)
        kept.enabled = true
        let result = try XCTUnwrap(RetiredBuiltIns.inliningMailCalendarPrompt(in: [kept], userText: nil))
        XCTAssertEqual(result[0].action.prompt, RetiredBuiltIns.mailCalendarPromptText)
        XCTAssertEqual(result[0].trigger, kept.trigger)
        XCTAssertEqual(AutomationValidator.validate(result[0]), [])
        XCTAssertFalse(RetiredBuiltIns.mailCalendarPromptText.isEmpty)
    }

    // S5
    func testAKeptCopyCarriesTheUsersEditedText() throws {
        let kept = RetiredBuiltIns.mailCalendar(enabled: true)
        let result = try XCTUnwrap(RetiredBuiltIns.inliningMailCalendarPrompt(in: [kept], userText: "Only look for invoices."))
        XCTAssertEqual(result[0].action.prompt, "Only look for invoices.")
    }

    func testAnAutomationWithoutThePlaceholderIsLeftAlone() {
        var other = RetiredBuiltIns.mailCalendar(enabled: true)
        other.action.prompt = "Check my mail for invoices."
        XCTAssertNil(RetiredBuiltIns.inliningMailCalendarPrompt(in: [other], userText: "x"))
    }

    func testThePromptHasANoticeForAnEmptyOrNothingReply() {
        for automation in [RetiredBuiltIns.mailCalendar()] {
            XCTAssertEqual(automation.action.quietReplies, ["NOTHING", "NOTHING_NEW"], automation.id)
        }
    }
}

extension BuiltInReviewsTests {
    func testScreenReviewIsNoLongerAPrompt() {
        XCTAssertNil(Prompts.info("screen-review"))
        XCTAssertNil(Prompts.defaultText("screen-review"))
        for id in ["task-scan", "task-review", "task-instructions"] { XCTAssertNil(Prompts.info(id), id) }
    }
}
