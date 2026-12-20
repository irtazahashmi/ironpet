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

    // CHANGE53: bench test 9, round 3b: Return in a Calendar field the rule could not place held the save.
    private func review(_ move: DesktopSendGuard.Move, root: AXNode, target: AXNode) -> DesktopSendGuard.Review? {
        DesktopSendGuard.review(move: move, app: calendarApp, ownBundleId: "com.ironpet.app", windowTitle: root.title ?? "", root: root, target: target)
    }

    func testReturnOnAFocusTheRuleCannotPlaceInACalendarEditorDoesNotAsk() {
        var focus = AXNode(role: "StaticText", value: "Lunch")
        focus.focused = true
        let editor = AXNode(role: "Window", title: "Event", children: [focus, AXNode(role: "DateTimeArea", value: "11:00"), AXNode(role: "DateTimeArea", value: "12:00")])
        XCTAssertNil(review(.returnKey, root: editor, target: focus))
    }

    func testTheEditorIsTheOnePopoverOrSheetThatHoldsTheFieldNotTheWholeWindow() {
        var field = AXNode(role: "TextField", title: "Location", value: "Room 4")
        field.focused = true
        let popover = AXNode(role: "Popover", children: [field, AXNode(role: "DateTimeArea", value: "11:00")])
        let sidebar = AXNode(role: "Group", children: [AXNode(role: "StaticText", value: "Invitees: Nora")])
        let window = AXNode(role: "Window", title: "Calendar", children: [sidebar, popover])
        XCTAssertNil(review(.returnKey, root: window, target: field), "an invitee elsewhere in the window is not in this editor")
        var inside = popover
        inside.children.append(AXNode(role: "StaticText", value: "Invitees: Nora"))
        XCTAssertNotNil(review(.returnKey, root: AXNode(role: "Window", title: "Calendar", children: [inside]), target: field), "an invitee in this editor asks")
    }

    func testTheSendGuardNamesTheFieldItsClassAndTheDateFieldInItsDiagnosis() {
        var focus = AXNode(role: "TextField", title: "Compose message", value: "hi")
        focus.focused = true
        let tree = AXNode(role: "Window", title: "Event", children: [focus, AXNode(role: "DateTimeArea", value: "11:00")])
        let asked = review(.returnKey, root: tree, target: focus)
        XCTAssertEqual(asked?.diagnosis, "field role TextField, class compose field, date field found: yes")
    }

    /// The popover Calendar showed on the mini (bench root, calendar-editor-tree-dates.json) after the date button was pressed, node for node:
    /// the "Edit Attendees" button is the invitee control of an event with no invitees, not a listed invitee.
    private func recordedEditor() -> (root: AXNode, title: AXNode) {
        var title = AXNode(role: "TextField", value: "Bench Meeting")
        title.focused = true
        var edit = AXNode(role: "Button")
        edit.description = "Edit Attendees"
        var notes = AXNode(role: "Button", value: "Add Notes, URL, or Attachments")
        notes.description = "Add Notes, URL, or Attachments"
        var alert = AXNode(role: "PopUpButton", title: "Alert", value: "None")
        alert.description = nil
        let popover = AXNode(role: "Popover", children: [
            title, AXNode(role: "CheckBox", value: "0"), AXNode(role: "StaticText", value: "All-day:"),
            AXNode(role: "DateTimeArea", value: "2026-12-19 11:00"), AXNode(role: "DateTimeArea", value: "2026-12-19 11:00"), AXNode(role: "StaticText", value: "Starts:"),
            AXNode(role: "DateTimeArea", value: "2026-12-19 12:00"), AXNode(role: "DateTimeArea", value: "2026-12-19 12:00"), AXNode(role: "StaticText", value: "Ends:"),
            AXNode(role: "PopUpButton", value: "Never"), AXNode(role: "StaticText", value: "Repeat:"), AXNode(role: "PopUpButton", value: "None"),
            AXNode(role: "StaticText", value: "Travel Time:"), alert, AXNode(role: "StaticText", value: "Alert:"), AXNode(role: "TextField"),
            edit, AXNode(role: "PopUpButton", value: "IronPet Bench"), notes, AXNode(role: "Button", title: "Delete")])
        return (AXNode(role: "Window", title: "Calendar", children: [AXNode(role: "Toolbar"), popover]), title)
    }

    func testTheRecordedEventPopoverWithNoInviteesDoesNotAskOnReturn() {
        let tree = recordedEditor()
        XCTAssertNil(review(.returnKey, root: tree.root, target: tree.title), "Edit Attendees is the control, not an invitee")
        let popover = tree.root.children[1]
        XCTAssertNil(review(.returnKey, root: tree.root, target: popover), "the popover itself holding the focus")
    }

    func testAnAttendeeNamedInTheRecordedPopoverStillAsks() {
        var tree = recordedEditor()
        var popover = tree.root.children[1]
        popover.children.append(AXNode(role: "StaticText", value: "Attendees: Nora"))
        tree.root.children[1] = popover
        XCTAssertNotNil(review(.returnKey, root: tree.root, target: tree.title))
    }

    func testCommandReturnAndTheSendButtonAreUnchanged() {
        let send = AXNode(role: "Button", title: "Send")
        let tree = entry(extra: [send])
        XCTAssertNotNil(review(.commandReturn, in: tree, app: calendarApp))
        let pressed = DesktopSendGuard.review(move: .press, app: calendarApp, ownBundleId: "com.ironpet.app", windowTitle: "New Event", root: tree.root, target: send)
        XCTAssertNotNil(pressed)
    }
}
