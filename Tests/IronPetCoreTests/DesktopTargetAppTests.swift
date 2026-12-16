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
}
