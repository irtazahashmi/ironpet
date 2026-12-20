import XCTest
@testable import IronPetCore

/// CHANGE56: locking, sleeping, restarting, shutting down and logging out ask with a plain question; they are never refused outright.
final class DesktopSystemActionTests: XCTestCase {
    private func stroke(_ text: String) -> DesktopKeyStroke {
        guard case .success(let value) = DesktopKeys.parse(text) else { fatalError(text) }
        return value
    }

    func testTheLockAndLogOutChordsAskWithAPlainQuestion() {
        XCTAssertEqual(DesktopSystemAction.chordQuestion(stroke("ctrl+cmd+q")), "This locks the Mac and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(DesktopSystemAction.chordQuestion(stroke("shift+cmd+q")), "This logs you out and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(DesktopSystemAction.chordQuestion(stroke("opt+shift+cmd+q")), "This logs you out and ends what the helper is doing. Go ahead?")
        XCTAssertNil(DesktopSystemAction.chordQuestion(stroke("cmd+q")))
        XCTAssertNil(DesktopSystemAction.chordQuestion(stroke("shift+q")))
        XCTAssertNil(DesktopSystemAction.chordQuestion(stroke("ctrl+cmd+w")))
    }

    func testTheChordsAlreadyNeedApproval() {
        for chord in ["ctrl+cmd+q", "shift+cmd+q", "opt+shift+cmd+q"] {
            XCTAssertNotNil(DesktopSafety.keyApprovalReason(stroke(chord), element: [], window: nil), chord)
        }
    }

    private let apple = ["About This Mac", "", "System Settings…", "App Store…", "", "Recent Items", "", "Force Quit…", "",
                         "Sleep", "Restart…", "Shut Down…", "", "Lock Screen", "Log Out Sam…"]

    func testTheAppleMenusLastGroupsAskByPositionWithTheirOwnQuestion() {
        let questions = DesktopSystemAction.menuQuestions(titles: apple)
        XCTAssertEqual(questions["Sleep"], "This puts the Mac to sleep and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(questions["Restart…"], "This restarts the Mac and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(questions["Shut Down…"], "This shuts the Mac down and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(questions["Lock Screen"], "This locks the Mac and ends what the helper is doing. Go ahead?")
        XCTAssertEqual(questions["Log Out Sam…"], "This logs you out and ends what the helper is doing. Go ahead?")
        XCTAssertNil(questions["Force Quit…"])
        XCTAssertNil(questions["System Settings…"])
    }

    func testAMenuInAnotherLanguageIsFoundByPositionToo() {
        let german = ["Über diesen Mac", "", "Systemeinstellungen…", "", "Ruhezustand", "Neustart…", "Ausschalten…", "", "Bildschirm sperren", "Abmelden…"]
        XCTAssertEqual(DesktopSystemAction.menuQuestions(titles: german)["Ruhezustand"], DesktopSystemAction.question(.sleep))
        XCTAssertEqual(DesktopSystemAction.menuQuestions(titles: german)["Abmelden…"], DesktopSystemAction.question(.logOut))
    }

    func testAnOtherCountOfPowerItemsAsksTheGeneralQuestion() {
        let questions = DesktopSystemAction.menuQuestions(titles: ["About", "", "Prefs", "", "Sleep", "Restart", "", "Lock Screen"])
        XCTAssertEqual(questions["Sleep"], DesktopSystemAction.generalQuestion)
        XCTAssertEqual(questions["Lock Screen"], DesktopSystemAction.generalQuestion)
        XCTAssertEqual(DesktopSystemAction.menuQuestions(titles: ["File", "Edit"]), [:])
    }
}
