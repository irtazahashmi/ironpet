import XCTest
@testable import IronPetCore

final class DesktopTargetAppTests: XCTestCase {
    private let notes = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 10)
    private let mail = CaptureApp(bundleId: "com.example.mail", name: "Mail", pid: 11)

    func testTheFrontAppIsTheTarget() {
        let targets = DesktopTargetApp()
        XCTAssertEqual(targets.target(front: notes) { _ in true }, notes)
    }

    func testAnIronpetWindowInFrontFallsBackToTheLastOtherApp() {
        let targets = DesktopTargetApp()
        targets.activated(notes, isOwn: false)
        targets.activated(mail, isOwn: false)
        targets.activated(CaptureApp(bundleId: "ai.ironpet", name: "ironpet", pid: 1), isOwn: true)
        XCTAssertEqual(targets.target(front: nil) { _ in true }, mail)
    }

    func testNothingRememberedOrAQuitAppGivesNoTarget() {
        let targets = DesktopTargetApp()
        XCTAssertNil(targets.target(front: nil) { _ in true })
        targets.activated(notes, isOwn: false)
        XCTAssertNil(targets.target(front: nil) { _ in false })
        XCTAssertEqual(DesktopTargetApp.nothingToControl, "No app to control. Click the window you want to control, then try again.")
    }

    /// Bench round 10: the Mac locked and unlocked, the login window was the last app to come to the front, and every desktop request
    /// then read "no running app matches com.apple.loginwindow".
    func testTheLoginWindowIsNeverRememberedOrChosen() {
        let login = CaptureApp(bundleId: CaptureFloor.loginWindow, name: "loginwindow", pid: 99)
        let targets = DesktopTargetApp()
        targets.activated(login, isOwn: false)
        XCTAssertNil(targets.target(front: nil) { _ in true }, "nothing else was in front before the lock")
        targets.activated(notes, isOwn: false)
        targets.activated(login, isOwn: false)
        XCTAssertEqual(targets.target(front: nil) { _ in true }, notes, "the app from before the lock stays the target")
        XCTAssertEqual(targets.target(front: login) { _ in true }, notes, "the login window in front is not a window to control")
    }
}
