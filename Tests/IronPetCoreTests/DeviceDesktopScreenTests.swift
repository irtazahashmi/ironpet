import XCTest
@testable import IronPetCore

/// A desktop app's tools, as the voice agent calls them from a server on another computer.
@MainActor
final class FakeDeviceCalls: DeviceDesktopCalls {
    var replies: [String: DeviceDesktopReply] = [:]
    var failure: DeviceDesktopFailure?
    /// Decides a failure for one call from its name and how many calls of that name came before it.
    var failWhen: ((String, Int) -> DeviceDesktopFailure?)?
    private(set) var calls: [(name: String, arguments: [String: Any])] = []

    func call(_ name: String, _ arguments: [String: Any]) async throws -> DeviceDesktopReply {
        let before = calls.filter { $0.name == name }.count
        calls.append((name, arguments))
        if let failure { throw failure }
        if let failure = failWhen?(name, before) { throw failure }
        return replies[name] ?? DeviceDesktopReply(text: "ok")
    }

    var names: [String] { calls.map(\.name) }
}

/// S1, S2, S4, S7: the engine drives the computer of the desktop app, and nothing reaches the server's own screen.
@MainActor
final class DeviceDesktopScreenTests: XCTestCase {
    static let read = """
    {"app":"Notes","bundle":"com.apple.Notes","window":"Shopping","frame":{"x":100,"y":80,"width":600,"height":400},
     "displays":[{"x":0,"y":0,"width":1440,"height":900}],"truncated":false,"elements":[
      {"ref":"#win","depth":0,"role":"Window","name":"Shopping","frame":{"x":100,"y":80,"width":600,"height":400}},
      {"ref":"#archive","depth":1,"role":"Button","name":"Archive","frame":{"x":500,"y":420,"width":80,"height":30}},
      {"ref":"#name","depth":1,"role":"TextField","name":"Name","frame":{"x":120,"y":120,"width":200,"height":24},"focused":false},
      {"ref":"#pass","depth":1,"role":"TextField","subrole":"SecureTextField","name":"Password","secure":true,"focused":true,"frame":{"x":120,"y":160,"width":200,"height":24}}]}
    """

    private var device: FakeDeviceCalls!
    private var screen: DeviceDesktopScreen!

    override func setUp() async throws {
        try await super.setUp()
        device = FakeDeviceCalls()
        device.replies["desktop_read"] = DeviceDesktopReply(text: Self.read)
        screen = DeviceDesktopScreen(device: device)
    }

    private func id(of label: String, in tree: DesktopTree) throws -> Int {
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains(label) }, tree.text)
        let open = try XCTUnwrap(line.firstIndex(of: "["))
        let close = try XCTUnwrap(line.firstIndex(of: "]"))
        return try XCTUnwrap(Int(line[line.index(after: open)..<close]))
    }

    func testTheTreeIsReadFromTheDeviceAndTheTargetIsAtTheElementsPositionOnThatComputer() async throws {
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure)
        let send = try id(of: "Archive", in: tree)
        let target = await screen.target(of: DesktopToolCall(name: "press", args: ["id": send]))
        XCTAssertEqual(target.frame, DesktopRect(x: 500, y: 420, width: 80, height: 30))
        XCTAssertEqual(target.point, DesktopPoint(x: 540, y: 435))
        XCTAssertEqual(target.label, "Archive")
        XCTAssertEqual(screen.displays, [DesktopRect(x: 0, y: 0, width: 1440, height: 900)])
        XCTAssertEqual(device.names, ["desktop_read"])
    }

    func testAPressGoesToTheDeviceByItsRefAndNowhereElse() async throws {
        let tree = await screen.readTree()
        let send = try id(of: "Archive", in: tree)
        let result = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertFalse(result.isError)
        XCTAssertEqual(device.names, ["desktop_read", "desktop_press"])
        XCTAssertEqual(device.calls.last?.arguments["ref"] as? String, "#archive")
    }

    func testAPasswordFieldIsNeverTypedIntoOrSetWhateverTheModelAsks() async throws {
        let tree = await screen.readTree()
        let password = try id(of: "Password", in: tree)
        let target = await screen.target(of: DesktopToolCall(name: "set_value", args: ["id": password]))
        XCTAssertTrue(target.secure, "the remote screen reports the field as secure")
        let set = await screen.perform(DesktopToolCall(name: "set_value", args: ["id": password, "text": "hunter2"]), approved: true, ask: { _ in true })
        XCTAssertTrue(set.isError)
        XCTAssertEqual(set.text, DeviceDesktopScreen.passwordRefusal)
        // The password field has the focus in this read, so typed text would go into it.
        let typed = await screen.perform(DesktopToolCall(name: "type_text", args: ["text": "hunter2"]), approved: true, ask: { _ in true })
        XCTAssertTrue(typed.isError)
        XCTAssertEqual(device.names, ["desktop_read"], "nothing was sent to the device")
    }

    func testKeysThatTypeCharactersAreRefusedWhileAPasswordFieldHasTheFocus() async {
        _ = await screen.readTree()  // the sample's focused element is the password field
        let typed = await screen.perform(DesktopToolCall(name: "key", args: ["combo": "a"]), approved: true, ask: { _ in true })
        XCTAssertTrue(typed.isError)
        XCTAssertEqual(typed.text, DeviceDesktopScreen.passwordRefusal)
        let sequence = await screen.perform(DesktopToolCall(name: "key", args: ["sequence": ["h", "i"]]), approved: true, ask: { _ in true })
        XCTAssertTrue(sequence.isError)
        XCTAssertEqual(device.names, ["desktop_read"], "nothing was sent to the device")
        let shortcut = await screen.perform(DesktopToolCall(name: "key", args: ["combo": "cmd+a"]), approved: true, ask: { _ in true })
        XCTAssertFalse(shortcut.isError, "a shortcut types nothing")
        XCTAssertEqual(device.names.last, "desktop_key")
    }

    func testKeysAreRefusedAfterThePasswordFieldTookTheFocusInTheSameTurn() async throws {
        device.replies["desktop_read"] = DeviceDesktopReply(text: Self.read.replacingOccurrences(of: "\"secure\":true,\"focused\":true", with: "\"secure\":true,\"focused\":false"))
        let tree = await screen.readTree()
        let password = try id(of: "Password", in: tree)
        let focused = await screen.perform(DesktopToolCall(name: "focus", args: ["id": password]), approved: true, ask: { _ in true })
        XCTAssertFalse(focused.isError)
        let typed = await screen.perform(DesktopToolCall(name: "key", args: ["combo": "a"]), approved: true, ask: { _ in true })
        XCTAssertTrue(typed.isError)
        XCTAssertEqual(typed.text, DeviceDesktopScreen.passwordRefusal)
        XCTAssertEqual(device.names, ["desktop_read", "desktop_focus"])
    }

    func testAnUnsupportedActionIsRefusedWithoutACall() async {
        _ = await screen.readTree()
        let result = await screen.perform(DesktopToolCall(name: "drag", args: [:]), approved: true, ask: { _ in true })
        XCTAssertTrue(result.isError)
        XCTAssertEqual(device.names, ["desktop_read"])
        XCTAssertTrue(DeviceDesktopScreen.unsupportedTools.contains("drag"))
        XCTAssertFalse(DesktopAgentTools.tools(effort: true, hiding: DeviceDesktopScreen.unsupportedTools).contains { $0.name == "drag" })
        XCTAssertTrue(DesktopAgentTools.tools(effort: true, hiding: DeviceDesktopScreen.unsupportedTools).contains { $0.name == "press" })
    }

    func testTheDrawToolMarksTheElementWhereItIsOnTheDevicesDisplay() async throws {
        let tree = await screen.readTree()
        let send = try id(of: "Archive", in: tree)
        var drawn: [DesktopDrawShape]?
        screen.drawSink = { shapes, _, _, _ in drawn = shapes }
        let result = await screen.perform(DesktopToolCall(name: "draw", args: ["shapes": [["type": "box", "id": send]]]), approved: true, ask: { _ in true })
        XCTAssertFalse(result.isError, result.text)
        // The drawing pads the frame by 6 on every side, as it does for a local run.
        XCTAssertEqual(drawn?.first?.rect, DesktopRect(x: 494, y: 414, width: 92, height: 42))
    }

    func testALostConnectionIsToldOnceAndNothingIsSentAgain() async throws {
        let tree = await screen.readTree()
        let send = try id(of: "Archive", in: tree)
        var told: [String] = []
        screen.onLost = { told.append($0) }
        device.failure = .resultUnknown(device: "Studio laptop")
        let first = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertTrue(first.isError)
        device.failure = nil
        let second = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertTrue(second.isError)
        XCTAssertEqual(told, ["The connection to Studio laptop dropped, so the request stopped."])
        XCTAssertEqual(device.names, ["desktop_read", "desktop_press"], "the press was not retried")
    }

    func testTheDeviceCanListAndFocusWindowsAndOpenAnApp() async {
        device.replies["desktop_windows"] = DeviceDesktopReply(text: #"[{"app":"Notes","title":"Shopping","front":true},{"app":"Mail","title":"Inbox","front":false}]"#)
        _ = await screen.readTree()
        let list = await screen.perform(DesktopToolCall(name: "list_windows"), approved: true, ask: { _ in true })
        XCTAssertTrue(list.text.contains("w2 Mail - Inbox"), list.text)
        _ = await screen.perform(DesktopToolCall(name: "focus_window", args: ["window": "w2"]), approved: true, ask: { _ in true })
        _ = await screen.perform(DesktopToolCall(name: "open_app", args: ["name": "Calendar"]), approved: true, ask: { _ in true })
        XCTAssertEqual(device.names.suffix(3), ["desktop_windows", "desktop_focus_window", "desktop_open_app"])
        XCTAssertEqual(device.calls[2].arguments["app"] as? String, "Mail")
        XCTAssertEqual(device.calls[3].arguments["name"] as? String, "Calendar")
    }
}
