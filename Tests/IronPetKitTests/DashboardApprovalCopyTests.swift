import XCTest
@testable import IronPetKit

/// #1214: the Mac sheet and the phone card ask the same thing, in the same words.
final class DashboardApprovalCopyTests: XCTestCase {
    private func vault(decided: Bool, isNew: Bool) -> RemoteDashboard {
        RemoteDashboard(id: "vault", title: "Vault", icon: "lock.shield", approval: "pending",
                        capabilities: [RemoteDashboardCapability(kind: "run", title: "Run commands", detail: "vault status", isNew: isNew)],
                        pendingTokens: ["run:vault status"], decided: decided)
    }

    func testANewDashboardAsksToAddIt() {
        let copy = DashboardApprovalCopy(vault(decided: false, isNew: true), decidedBefore: false)
        XCTAssertFalse(copy.isEdit)
        XCTAssertEqual(copy.title, "Add dashboard \"Vault\"?")
        XCTAssertEqual(copy.intro, "The pet made this dashboard. It runs only what you allow here. Until you approve, none of it runs.")
        XCTAssertEqual(copy.denyLine, "Deny adds the dashboard with none of these.")
    }

    func testAnEditAsksToAllowMore() {
        let copy = DashboardApprovalCopy(vault(decided: true, isNew: true), decidedBefore: true)
        XCTAssertTrue(copy.isEdit)
        XCTAssertEqual(copy.title, "Allow more for \"Vault\"?")
        XCTAssertEqual(copy.intro, "This dashboard's code changed and it now asks for more. The other capabilities were approved before.")
        XCTAssertEqual(copy.denyLine, "Deny keeps what you approved before. The new capabilities stay off.")
    }

    func testDecidedBeforeWithNothingNewReadsAsNew() {
        let copy = DashboardApprovalCopy(vault(decided: true, isNew: false), decidedBefore: true)
        XCTAssertFalse(copy.isEdit)
        XCTAssertEqual(copy.title, "Add dashboard \"Vault\"?")
    }
}
