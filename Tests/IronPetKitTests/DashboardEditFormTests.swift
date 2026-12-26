import XCTest
@testable import IronPetKit

final class DashboardEditFormTests: XCTestCase {
    func testCleanedTrimsAndRefusesEmptyOrLongNames() {
        XCTAssertNil(DashboardTitle.cleaned(""))
        XCTAssertNil(DashboardTitle.cleaned("   "))
        XCTAssertNil(DashboardTitle.cleaned("\n"))
        XCTAssertNil(DashboardTitle.cleaned(String(repeating: "a", count: 61)))
        XCTAssertEqual(DashboardTitle.cleaned("  Work  "), "Work")
        XCTAssertEqual(DashboardTitle.cleaned("Work\n"), "Work")
        XCTAssertEqual(DashboardTitle.cleaned(String(repeating: "a", count: 60))?.count, 60)
    }

    func testSaveIsOffForAnEmptyWhitespaceOrLongName() {
        var form = DashboardEditForm(title: "Work", icon: "star", color: "blue")
        XCTAssertTrue(form.canSave)
        for bad in ["", "  ", "\n", String(repeating: "a", count: 61)] {
            form.title = bad
            XCTAssertFalse(form.canSave, "\(bad.count) characters")
            XCTAssertNil(form.change)
        }
        form.title = String(repeating: "a", count: 60)
        XCTAssertTrue(form.canSave)
    }

    func testChangeHoldsOnlyTheFieldsThatDiffer() {
        var form = DashboardEditForm(title: "Work", icon: "star", color: "blue")
        XCTAssertNil(form.change, "Done with nothing changed sends nothing")
        form.title = "  Work "
        XCTAssertNil(form.change, "a name that trims to the same name is no change")
        form.title = "Projects"
        XCTAssertEqual(form.change, .init(title: "Projects", icon: nil, color: nil))
        form.icon = "hammer"
        form.color = "teal"
        XCTAssertEqual(form.change, .init(title: "Projects", icon: "hammer", color: "teal"))
        form.title = "Work"
        XCTAssertEqual(form.change, .init(title: nil, icon: "hammer", color: "teal"))
    }

    /// Cancel, Esc and a click outside only close the popup. The form is a value that Done alone turns into a request through `change`,
    /// so a dropped form writes nothing, and the next one starts from what the dashboard has.
    func testADroppedFormLeavesNothingToSendAndTheNextOneStartsFromTheStoredValues() {
        var edited = DashboardEditForm(title: "Work", icon: "star", color: "blue")
        edited.title = "Other"
        edited.icon = "bolt"
        edited.color = "red"
        XCTAssertNotNil(edited.change)
        let reopened = DashboardEditForm(title: "Work", icon: "star", color: "blue")
        XCTAssertNil(reopened.change)
        XCTAssertEqual([reopened.title, reopened.icon, reopened.color], ["Work", "star", "blue"])
        edited.title = "Work"
        edited.icon = "star"
        edited.color = "blue"
        XCTAssertNil(edited.change, "putting every field back is no change")
    }
}
