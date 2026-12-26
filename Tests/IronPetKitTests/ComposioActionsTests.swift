import XCTest
@testable import IronPetKit

final class ComposioActionsTests: XCTestCase {
    func testReadsAndDraftsRunWithoutAsking() {
        for slug in ["GMAIL_FETCH_EMAILS", "LINEAR_LIST_ISSUES", "GMAIL_CREATE_EMAIL_DRAFT", "list_issues", "get_page", "searchPages", "view_board", "check_status", "count_items"] {
            XCTAssertTrue(ComposioActions.runsWithoutAsking(slug: slug), slug)
        }
    }

    func testANameWithAReadWordThatIsAlsoANounStillAsksWhenItChangesSomething() {
        for slug in ["NOTION_UPDATE_VIEW", "TRELLO_CREATE_LIST", "notion-update-view", "create_list", "SHEETS_ADD_CHECK_COLUMN", "move_view", "archive_list",
                     "editView", "setCount", "ASANA_RENAME_LIST"] {
            XCTAssertFalse(ComposioActions.runsWithoutAsking(slug: slug), slug)
        }
    }

    func testSendingPostingDeletingAndPayingStillAsk() {
        for slug in ["GMAIL_SEND_EMAIL", "SLACK_POST_MESSAGE", "delete_issue", "STRIPE_REFUND_PAYMENT", "pay_invoice", "GMAIL_SEND_DRAFT"] {
            XCTAssertFalse(ComposioActions.runsWithoutAsking(slug: slug), slug)
        }
    }

    func testADirectToolFollowsAllowedListThenHintsThenItsName() {
        func runs(_ name: String, read: Bool? = nil, destructive: Bool? = nil, allowed: [String] = []) -> Bool {
            ComposioActions.directToolRunsWithoutAsking(name: name, readOnlyHint: read, destructiveHint: destructive, allowed: allowed)
        }
        XCTAssertTrue(runs("notion-update-view", allowed: ["notion-update-view"]), "the user's allowed list wins")
        XCTAssertTrue(runs("delete_issue", destructive: true, allowed: ["delete_issue"]), "the user's allowed list wins over a hint")
        XCTAssertFalse(runs("list_issues", destructive: true), "a destructive hint always asks")
        XCTAssertFalse(runs("list_issues", read: false), "not read-only asks")
        XCTAssertFalse(runs("get_report", read: false, destructive: false))
        XCTAssertTrue(runs("create_email_draft", read: false), "a draft runs even when the server says it writes")
        XCTAssertFalse(runs("send_draft", read: false), "sending a draft is still a send")
        XCTAssertTrue(runs("run_report", read: true), "the server's read-only hint counts")
        XCTAssertTrue(runs("list_issues"), "no hints: a read name runs")
        XCTAssertFalse(runs("notion-update-view"), "no hints: a changing verb asks even beside a read word")
        XCTAssertFalse(runs("create_list"))
        XCTAssertFalse(runs("archive_issue"), "no read word")
    }
}
