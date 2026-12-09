import XCTest
import IronPetKit
@testable import IronPet

/// The Mac's approval sheet stays open only while something is pending, so a decision made on the iPhone closes it.
@MainActor
final class DashboardApprovalSheetTests: XCTestCase {
    func testTheSheetClosesOnceNothingIsPending() {
        var dashboard = RemoteDashboard(id: "focus", title: "Focus", icon: "scope", approval: "pending", pendingTokens: ["run:x"], decided: false)
        XCTAssertFalse(DashboardPage.closesApproval(dashboard))
        dashboard.approval = "approved"
        dashboard.pendingTokens = []
        XCTAssertTrue(DashboardPage.closesApproval(dashboard))
    }
}
