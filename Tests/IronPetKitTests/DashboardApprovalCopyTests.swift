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

    func testTheCapabilitiesSheetOfADecidedDashboardSaysWhatIsAllowed() {
        var dashboard = RemoteDashboard(id: "vault", title: "Vault", icon: "lock.shield",
                                        capabilities: [RemoteDashboardCapability(kind: "run", title: "Run commands", detail: "vault status")])
        XCTAssertEqual(DashboardCapabilitiesCopy(dashboard).title, "What \"Vault\" may do")
        XCTAssertEqual(DashboardCapabilitiesCopy(dashboard).status, "All of this is allowed. Ask again to decide once more.")
        dashboard.hasDenied = true
        XCTAssertEqual(DashboardCapabilitiesCopy(dashboard).status, "You refused some of this. The rest is allowed. Ask again to decide once more.")
        dashboard.capabilities = []
        XCTAssertEqual(DashboardCapabilitiesCopy(dashboard).status, "It asks for nothing.")
    }

    func testAHostWithoutTheDeniedFlagStillDecodes() throws {
        let json = #"{"id":"v","title":"V","icon":"star","color":"blue","shows_count":false,"approval":"approved","capabilities":[]}"#
        let decoded = try JSONDecoder().decode(RemoteDashboard.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.hasDenied)
        XCTAssertTrue(decoded.decided)
    }

    func testDecidedBeforeWithNothingNewReadsAsNew() {
        let copy = DashboardApprovalCopy(vault(decided: true, isNew: false), decidedBefore: true)
        XCTAssertFalse(copy.isEdit)
        XCTAssertEqual(copy.title, "Add dashboard \"Vault\"?")
    }
}
