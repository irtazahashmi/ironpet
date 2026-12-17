import XCTest
@testable import IronPet
@testable import IronPetCore

/// S164 to S166: a date or time field set as a date and read back, with digit keys as the fallback, typing into a date field that
/// does not change, and a double click through the agent's click tools. The app is the synthetic one from `DesktopControlTests`, so
/// whether a real Calendar popover takes AXValue is not shown here.
@MainActor
final class DesktopDateEditTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var service: DesktopService!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []

    let start = FakeEl(AXNode(role: "DateTimeArea", value: "2026-12-17 12:00"), settable: ["AXValue"])
    let button = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])

    override func setUp() async throws {
        button.frame = DesktopRect(x: -900, y: 100, width: 100, height: 40)
        start.frame = DesktopRect(x: -900, y: 160, width: 200, height: 30)
        let window = FakeEl(AXNode(role: "Window", title: "New Event"), [start, button])
        window.frame = DesktopRect(x: -1000, y: 50, width: 800, height: 600)
        ax = FakeAX(window: window)
        ax.focusedEl = start
        ax.hitTest = { [button] _ in button }
        records = []
        questions = []
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.opener = FakeOpener()
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.record = { [unowned self] in records.append($0) }
        service = DesktopService(deps)
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
    }

    private func ref() async throws -> String {
        guard case .success(.value(let value)) = await service.call("desktop_find", ["app": "Notes", "role": "DateTimeArea"]),
              let out = value as? [String: Any], let text = out["elements"] as? String,
              let last = text.split(separator: "\n").first?.split(separator: " ").last else { throw XCTSkip("no date field found") }
        return String(last)
    }

    private func setValue(_ text: String) async throws -> Result<DesktopOutput, ScreenMCP.Failure> {
        await service.call("desktop_set_value", ["ref": try await ref(), "text": text])
    }

    /// A field that takes digits one per key event and shows the new time once four have arrived (two for the hour, two for the minute).
    private func digitField(final: String) {
        var digits = ""
        ax.typeHook = { text, element in
            digits += text
            if digits.count >= 4 { element.node.value = final }
        }
    }

    // MARK: S164

    func testSetValueWritesTheDateThroughAXValueAndReadsItBack() async throws {
        let result = try await setValue("14:00")
        guard case .success(.value(let value)) = result, let out = value as? [String: Any] else { return XCTFail("\(result)") }
        XCTAssertEqual(out["verified"] as? Bool, true)
        XCTAssertEqual(start.node.value, "2026-12-17 14:00", "a time alone keeps the day")
        XCTAssertEqual(ax.dateSets.count, 1)
        XCTAssertEqual(ax.typed, [], "no key events when AXValue took it")
        let note = records.last?.note ?? ""
        XCTAssertTrue(note.contains("AXValue settable yes") && note.contains("AXValue date accepted"), note)
    }

    func testARefusedAXValueFallsBackToOneDigitKeyPerEventWithATabBetweenGroups() async throws {
        ax.dateAccepts = false
        digitField(final: "2026-12-17 14:30")
        let result = try await setValue("14:30")
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(ax.typed, ["1", "4", "3", "0"])
        XCTAssertEqual(ax.posted.map(\.0.label), ["tab"])
        let note = records.last?.note ?? ""
        XCTAssertTrue(note.contains("AXValue date refused") && note.contains("digit keys sent (2 groups)"), note)
    }

    func testAFieldThatIsNotSettableGoesStraightToDigits() async throws {
        start.settable = []
        digitField(final: "2026-12-17 09:05")
        let result = try await setValue("09:05")
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(ax.dateSets.count, 0)
        XCTAssertEqual(ax.typed.count, 4)
        XCTAssertTrue((records.last?.note ?? "").contains("AXValue settable no"), records.last?.note ?? "")
    }

    func testWhenNothingLandsTheErrorCarriesTheTrail() async throws {
        ax.dateAccepts = false
        ax.typeLands = false
        let result = try await setValue("14:30")
        guard case .failure(let failure) = result else { return XCTFail("a value that did not move must not report success") }
        XCTAssertTrue(failure.message.contains("did not change to what was asked"), failure.message)
        XCTAssertTrue(failure.message.contains("AXValue settable yes") && failure.message.contains("digit keys sent"), failure.message)
        XCTAssertEqual(start.node.value, "2026-12-17 12:00")
        XCTAssertEqual(records.last?.outcome, .failed)
    }

    func testAValueWithNoDigitsAndNoDateIsRefusedWithTheAcceptedForm() async throws {
        let result = try await setValue("soon")
        guard case .failure(let failure) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(failure.message.contains("2026-12-17 14:00"), failure.message)
        XCTAssertEqual(ax.typed, [])
    }

    // MARK: S165

    func testTypingIntoADateFieldThatDoesNotChangeIsAnErrorAndIsRecordedAsRefused() async {
        ax.typeLands = false
        let result = await service.typeFocused(app: "Notes", text: "14:00")
        guard case .failure(let failure) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(failure.message.contains("still reads \"2026-12-17 12:00\""), failure.message)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testTypingIntoADateFieldThatChangesIsOk() async {
        ax.typeHook = { _, element in element.node.value = "2026-12-17 14:00" }
        let result = await service.typeFocused(app: "Notes", text: "14:00")
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(records.last?.outcome, .done)
    }

    func testTypingIntoAPlainFieldIsNotReadBack() async {
        let plain = FakeEl(AXNode(role: "TextField", title: "Title", value: "x"), settable: ["AXValue"])
        ax.window.children.append(plain)
        ax.focusedEl = plain
        ax.typeLands = false
        let result = await service.typeFocused(app: "Notes", text: "abc")
        guard case .success = result else { return XCTFail("\(result)") }
    }

    // MARK: S166

    func testClickWithCountTwoSendsADoubleClickAndSaysSo() async throws {
        let tree = await screen.readTree()
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains("\"Save\"") })
        let number = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let result = await screen.perform(DesktopToolCall(name: "click", args: ["id": number, "count": 2]), approved: false) { _ in true }
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("double clicked"), result.text)
        XCTAssertEqual(ax.mouseEvents.map(\.0.clickState).filter { $0 > 0 }.max(), 2)
    }

    func testClickWithoutCountStaysASingleClick() async throws {
        let tree = await screen.readTree()
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains("\"Save\"") })
        let number = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let result = await screen.perform(DesktopToolCall(name: "click", args: ["id": number]), approved: false) { _ in true }
        XCTAssertTrue(result.text.hasPrefix("clicked"), result.text)
        XCTAssertEqual(ax.mouseEvents.map(\.0.clickState).max(), 1)
    }

    func testClickAtWithCountTwoSendsADoubleClick() async {
        var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13] + Array("IHDR".utf8)
        png += [0, 0, 1, 0x90, 0, 0, 1, 0x2C]
        ax.picture = Data(png)
        _ = await screen.readTree()
        _ = await screen.perform(DesktopToolCall(name: "screenshot"), approved: false) { _ in true }
        let result = await screen.perform(DesktopToolCall(name: "click_at", args: ["x": 200, "y": 150, "count": 2]), approved: false) { _ in true }
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "double clicked")
        XCTAssertEqual(ax.mouseEvents.map(\.0.clickState).max(), 2)
    }

    func testACountOtherThanTwoIsAPlainClick() async throws {
        let tree = await screen.readTree()
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains("\"Save\"") })
        let number = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let result = await screen.perform(DesktopToolCall(name: "click", args: ["id": number, "count": 1]), approved: false) { _ in true }
        XCTAssertTrue(result.text.hasPrefix("clicked"), result.text)
    }
}
