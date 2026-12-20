import XCTest
@testable import IronPetCore

/// CHANGE58: Calendar's four date and time fields all read "date or time"; the model changed the date field when asked for the time.
final class DesktopDateFieldNameTests: XCTestCase {
    /// The popover of the recorded dump (`calendar-editor-tree.json`): each label follows its fields.
    private func popover(components: Bool) -> AXNode {
        func field(_ value: String, _ parts: String) -> AXNode {
            var node = AXNode(role: "DateTimeArea", value: value)
            if components { node.dateParts = parts }
            return node
        }
        return AXNode(role: "Window", title: "Bench Meeting", children: [AXNode(role: "Popover", children: [
            AXNode(role: "TextField", value: "Bench Meeting"), AXNode(role: "CheckBox", value: "0"), AXNode(role: "StaticText", value: "All-day:"),
            field("2026-12-19 11:00", "date"), field("2026-12-19 11:00", "time"), AXNode(role: "StaticText", value: "Starts:"),
            field("2026-12-19 12:00", "date"), field("2026-12-19 12:00", "time"), AXNode(role: "StaticText", value: "Ends:"),
            AXNode(role: "Button", title: "Delete")])])
    }
    private func fieldLines(_ tree: AXNode) -> [String] {
        let text = DesktopTreeText.render(tree, app: "Calendar", window: "Bench Meeting", registry: DesktopIdRegistry()).text
        return text.split(separator: "\n").map(String.init).filter { $0.contains("DateTimeArea") || $0.contains("date") || $0.contains("time") }
    }
    private func names(_ tree: AXNode) -> [String] {
        fieldLines(tree).compactMap { line in line.split(separator: "\"", omittingEmptySubsequences: true).dropFirst().first.map(String.init) }
    }

    /// S756
    func testCalendarsFourFieldsAreNamedApartWithTheirComponents() {
        XCTAssertEqual(names(popover(components: true)), ["Starts date", "Starts time", "Ends date", "Ends time"], "\(fieldLines(popover(components: true)))")
    }

    /// S756: the same dump with the components removed names them by place.
    func testTheSameNamesComeFromThePlaceInTheRowWithoutComponents() {
        XCTAssertEqual(names(popover(components: false)), ["Starts date", "Starts time", "Ends date", "Ends time"])
    }

    /// S757
    func testALoneTimeFieldReadsTimeAndAFieldWithATitleKeepsIt() {
        var lone = AXNode(role: "DateTimeArea", value: "11:00")
        lone.dateParts = "time"
        var titled = AXNode(role: "DateTimeArea", title: "Due", value: "2026-12-19")
        titled.dateParts = "date"
        let tree = AXNode(role: "Window", title: "w", children: [lone, titled])
        XCTAssertEqual(names(tree), ["time", "Due"])
    }

    /// S758
    func testTheOpenEditRefusalIsTheAgreedTextAndNamesNoKey() {
        XCTAssertEqual(DesktopEndGuard.openEditRefusal, "Your last change is still open in the field or editor you used, and many apps save it only when you leave the field or close the editor. Finish it the way this app keeps changes, then check the value where the app shows it saved, such as the item in its list or calendar view. If the user only asked you to type into the field, call done again.")
        for key in ["Escape", "Return", "Enter", "Esc", "Tab"] { XCTAssertFalse(DesktopEndGuard.openEditRefusal.contains(key), key) }
    }

    /// S759
    func testThePromptAndTheSkillCarryTheDateAndTimeAndCalendarLines() {
        let dateLine = "- A date and its time are often two fields side by side: change the time in the field named time and the date in the field named date."
        for effort in [false, true] { XCTAssertTrue(DesktopAgentPrompt.system(effort: effort).contains(dateLine), "effort \(effort)") }
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("- com.apple.iCal: In an event's popover, press Return twice: that closes it and saves the change. After Escape the change was not saved, and Return once only ends the field you were in. Then read the event back in the calendar view."))
    }

    /// Bench round 12, test 9: a done after a set_value on Calendar's time field was not refused.
    func testTheOpenEditGuardCoversCalendarsTimeField() {
        let tree = popover(components: true)
        let nodes = DesktopSendGuard.preorder(tree)
        let target = nodes.filter { $0.role == "DateTimeArea" }[1]
        let calendar = CaptureApp(bundleId: "com.apple.iCal", name: "Calendar", pid: 5)
        XCTAssertTrue(DesktopSendGuard.opensEditGuard(app: calendar, ownBundleId: "dev.ironpet.bench", windowTitle: "Bench Meeting", root: tree, target: target))
    }
}
