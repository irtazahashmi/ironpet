import XCTest
@testable import IronPetCore

/// S163: a date or time field has no name, and the tree still lists it with its value so the agent can see and change it.
final class DesktopDateFieldTreeTests: XCTestCase {
    func testADateTimeAreaIsListedWithALabelAndItsValue() {
        let root = AXNode(role: "Window", title: "New Event", children: [AXNode(role: "DateTimeArea", value: "2026-12-17 14:00")])
        let rendered = DesktopTreeText.render(root, app: "Calendar", window: "New Event", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("datetimearea \"date or time\""), rendered.text)
        XCTAssertTrue(rendered.text.contains("2026-12-17 14:00"), rendered.text)
        XCTAssertTrue(rendered.items.values.contains { $0.role == "DateTimeArea" }, "it gets an id the agent can act on")
    }

    func testANamedDateTimeAreaKeepsItsOwnName() {
        let root = AXNode(role: "Window", children: [AXNode(role: "DateTimeArea", title: "Starts", value: "2026-12-17 14:00")])
        let text = DesktopTreeText.render(root, app: "Calendar", window: "W", registry: DesktopIdRegistry()).text
        XCTAssertTrue(text.contains("\"Starts\""), text)
        XCTAssertFalse(text.contains("date or time"), text)
    }
}
