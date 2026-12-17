import XCTest
@testable import IronPetCore

/// S167: Return in the unnamed title field of a calendar entry without invitees saves it and sends nothing, so the guard does not ask.
/// The rule holds for the system calendar only (`CaptureAppKinds.isCalendar`); any other app with the same tree still asks.
final class DesktopCalendarReturnTests: XCTestCase {
    private let calendarApp = CaptureApp(bundleId: "com.apple.iCal", name: "Calendar", pid: 20)
    private let otherApp = CaptureApp(bundleId: "com.example.talk", name: "Talk", pid: 21)

    private func entry(extra: [AXNode] = []) -> (root: AXNode, title: AXNode) {
        var title = AXNode(role: "TextField", title: "", value: "Lunch")
        title.focused = true
        let start = AXNode(role: "DateTimeArea", value: "2026-12-17 12:00")
        let end = AXNode(role: "DateTimeArea", value: "2026-12-17 13:00")
        return (AXNode(role: "Window", title: "New Event", children: [title, start, end] + extra), title)
    }

    private func review(_ move: DesktopSendGuard.Move, in tree: (root: AXNode, title: AXNode), app: CaptureApp) -> DesktopSendGuard.Review? {
        DesktopSendGuard.review(move: move, app: app, ownBundleId: "com.ironpet.app", windowTitle: tree.root.title ?? "", root: tree.root, target: tree.title)
    }

    func testTheCalendarClassifiesOnlyItsOwnBundle() {
        XCTAssertTrue(CaptureAppKinds.isCalendar("com.apple.iCal"))
        XCTAssertTrue(CaptureAppKinds.isCalendar("COM.APPLE.ICAL"))
        XCTAssertFalse(CaptureAppKinds.isCalendar("com.example.talk"))
        XCTAssertFalse(CaptureAppKinds.isCalendar(""))
    }

    func testReturnInAnEntryWithoutInviteesDoesNotAsk() {
        XCTAssertNil(review(.returnKey, in: entry(), app: calendarApp))
    }

    func testTheSameTreeInAnotherAppStillAsks() {
        XCTAssertNotNil(review(.returnKey, in: entry(), app: otherApp))
    }

    func testAListedInviteeMakesItAskAgain() {
        let invitee = AXNode(role: "StaticText", value: "Invitees: Nora")
        XCTAssertNotNil(review(.returnKey, in: entry(extra: [invitee]), app: calendarApp))
        let attendee = AXNode(role: "Row", title: "Attendee Danilo")
        XCTAssertNotNil(review(.returnKey, in: entry(extra: [attendee]), app: calendarApp))
    }

    func testAnEmptyAddInviteesFieldDoesNotMakeItAsk() {
        let add = AXNode(role: "TextField", title: "Add invitees", value: "")
        XCTAssertNil(review(.returnKey, in: entry(extra: [add]), app: calendarApp))
    }

    func testAComposeFieldMakesItAskAgain() {
        let compose = AXNode(role: "TextField", title: "Compose message", value: "hi")
        XCTAssertNotNil(review(.returnKey, in: entry(extra: [compose]), app: calendarApp))
    }

    func testAWindowWithoutADateFieldStillAsks() {
        var title = AXNode(role: "TextField", title: "", value: "Lunch")
        title.focused = true
        let tree = (root: AXNode(role: "Window", title: "Notes", children: [title]), title: title)
        XCTAssertNotNil(review(.returnKey, in: tree, app: calendarApp))
    }

    func testCommandReturnAndTheSendButtonAreUnchanged() {
        let send = AXNode(role: "Button", title: "Send")
        let tree = entry(extra: [send])
        XCTAssertNotNil(review(.commandReturn, in: tree, app: calendarApp))
        let pressed = DesktopSendGuard.review(move: .press, app: calendarApp, ownBundleId: "com.ironpet.app", windowTitle: "New Event", root: tree.root, target: send)
        XCTAssertNotNil(pressed)
    }
}
