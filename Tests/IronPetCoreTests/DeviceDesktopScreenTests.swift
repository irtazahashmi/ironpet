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

    func testTheFrontWindowProbeIsAWatchReadSoThePersonsToolLogDoesNotFillWithIt() async throws {
        device.replies["desktop_front"] = DeviceDesktopReply(text: #"{"app":"Notes","frame":{"x":100,"y":80,"width":600,"height":400}}"#)
        let probe = await screen.frontWindowProbe()
        XCTAssertEqual(probe?.name, "Notes")
        XCTAssertEqual(probe?.frame?.width, 600)
        let call = try XCTUnwrap(device.calls.first { $0.name == "desktop_front" })
        XCTAssertEqual(call.arguments["watch"] as? Bool, true)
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
        let result = await screen.perform(DesktopToolCall(name: "capture", args: [:]), approved: true, ask: { _ in true })
        XCTAssertTrue(result.isError)
        XCTAssertEqual(device.names, ["desktop_read"])
        XCTAssertEqual(DeviceDesktopScreen.unsupportedTools, ["capture", "read_text", "edit_text", "trigger_rule"])
        XCTAssertFalse(DesktopAgentTools.tools(effort: true, hiding: DeviceDesktopScreen.unsupportedTools).contains { $0.name == "capture" })
        XCTAssertTrue(DesktopAgentTools.tools(effort: true, hiding: DeviceDesktopScreen.unsupportedTools).contains { $0.name == "drag" })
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

    // S7: a window that runs as administrator ends the request with the app's sentence, and nothing is sent after it.
    func testAWindowThatRunsAsAdministratorStopsTheRequestWithTheAppsSentence() async throws {
        let tree = await screen.readTree()
        let send = try id(of: "Archive", in: tree)
        var told: [String] = []
        screen.onLost = { told.append($0) }
        let sentence = "Registry Editor runs as administrator, so ironpet cannot operate it."
        device.replies["desktop_press"] = DeviceDesktopReply(text: sentence, isError: true)
        let first = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertTrue(first.isError)
        XCTAssertEqual(told, [sentence])
        let second = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertTrue(second.isError)
        XCTAssertEqual(told, [sentence], "told once")
        XCTAssertEqual(device.names, ["desktop_read", "desktop_press"], "nothing was sent after it")
    }

    func testAnotherErrorDoesNotStopTheRequest() async throws {
        let tree = await screen.readTree()
        let send = try id(of: "Archive", in: tree)
        var told: [String] = []
        screen.onLost = { told.append($0) }
        device.replies["desktop_press"] = DeviceDesktopReply(text: "This element cannot be pressed.", isError: true)
        _ = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        _ = await screen.perform(DesktopToolCall(name: "press", args: ["id": send]), approved: true, ask: { _ in true })
        XCTAssertTrue(told.isEmpty)
        XCTAssertEqual(device.names.filter { $0 == "desktop_press" }.count, 2)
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

    // MARK: The picture (S1, S2, S6, S8)

    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
    /// A second display at x 1440, 1280 by 800 points, sent as 640 by 400 pixels: two points per pixel.
    private static let facts = """
    {"kind":"display","display_number":2,"display_count":2,"display":{"x":1440,"y":0,"width":1280,"height":800},
     "frame":{"x":1440,"y":0,"width":1280,"height":800},"width":640,"height":400,"source_width":2560,"source_height":1600,"scaled":true,
     "jpeg_bytes":7,"pointer":{"x":1840,"y":200},"front":{"app":"Notes","window":"Shopping","frame":{"x":1500,"y":80,"width":600,"height":400}}}
    """

    private func readWithPicture(_ allowed: Bool = true) -> String {
        Self.read.replacingOccurrences(of: "\"truncated\":false", with: "\"truncated\":false,\"screen_recording\":\(allowed)")
    }

    private func screenWithPicture() async -> DesktopScreenBlock {
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture())
        device.replies["desktop_screen"] = DeviceDesktopReply(text: Self.facts, images: [Self.jpeg])
        let tree = await screen.readTree()
        return await screen.screenBlock(after: nil, tree: tree)
    }

    func testTheScreenBlockCarriesTheDevicesPictureWithTheMapOfItsDisplayAndTheElementList() async throws {
        let block = await screenWithPicture()
        XCTAssertEqual(block.picture?.data, Self.jpeg)
        XCTAssertEqual(block.picture?.mediaType, "image/jpeg")
        XCTAssertEqual(block.picture?.width, 640)
        XCTAssertEqual(screen.pictureMap?.display, DesktopRect(x: 1440, y: 0, width: 1280, height: 800))
        XCTAssertEqual(screen.pictureMap?.displayNumber, 2)
        XCTAssertTrue(block.text.contains("640"), block.text)
        let ask = try XCTUnwrap(device.calls.first { $0.name == "desktop_screen" })
        XCTAssertLessThanOrEqual(ask.arguments["long_edge"] as? Int ?? 9_999, 1_920)
    }

    func testTheElementsOnTheDisplayOfThePictureAreListedWithTheirCentreInPixels() async throws {
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture())
        // The first display, 1440 by 900 points, sent at half size.
        device.replies["desktop_screen"] = DeviceDesktopReply(text: """
        {"kind":"display","display_number":1,"display_count":1,"display":{"x":0,"y":0,"width":1440,"height":900},
         "frame":{"x":0,"y":0,"width":1440,"height":900},"width":720,"height":450,"scaled":true,"pointer":null,
         "front":{"app":"Notes","window":"Shopping"}}
        """, images: [Self.jpeg])
        let tree = await screen.readTree()
        let block = await screen.screenBlock(after: nil, tree: tree)
        XCTAssertTrue(block.text.contains("Archive"), block.text)
        XCTAssertTrue(block.text.contains("270,218"), "the centre (540, 435) of the button at half size is pixel 270,218: \(block.text)")
    }

    func testAPixelOfAScaledPictureOnASecondDisplayLandsAtTheSamePointAsALocalRun() async throws {
        _ = await screenWithPicture()
        // Pixel (320, 100) of 640 by 400 on a display at x 1440 with 1280 by 800 points is the point (1440 + 640, 200).
        let click = await screen.perform(DesktopToolCall(name: "click_at", args: ["x": 320, "y": 100]), approved: true, ask: { _ in true })
        XCTAssertFalse(click.isError)
        var sent = try XCTUnwrap(device.calls.last)
        XCTAssertEqual(sent.name, "desktop_click")
        XCTAssertEqual(sent.arguments["screen_x"] as? Double, 2_080)
        XCTAssertEqual(sent.arguments["screen_y"] as? Double, 200)
        _ = await screen.perform(DesktopToolCall(name: "hover", args: ["x": 0, "y": 400]), approved: true, ask: { _ in true })
        sent = try XCTUnwrap(device.calls.last)
        XCTAssertEqual(sent.name, "desktop_hover")
        XCTAssertEqual(sent.arguments["screen_x"] as? Double, 1_440)
        XCTAssertEqual(sent.arguments["screen_y"] as? Double, 800)
        _ = await screen.perform(DesktopToolCall(name: "drag", args: ["from_x": 10, "from_y": 10, "to_x": 20, "to_y": 30]), approved: true, ask: { _ in true })
        sent = try XCTUnwrap(device.calls.last)
        XCTAssertEqual(sent.name, "desktop_drag")
        XCTAssertEqual(sent.arguments["path"] as? [[Double]], [[1_460, 20], [1_480, 60]])
        _ = await screen.perform(DesktopToolCall(name: "element_at", args: ["x": 100, "y": 50]), approved: true, ask: { _ in true })
        sent = try XCTUnwrap(device.calls.last)
        XCTAssertEqual(sent.name, "desktop_element_at")
        XCTAssertEqual(sent.arguments["screen_x"] as? Double, 1_640)
        XCTAssertEqual(sent.arguments["screen_y"] as? Double, 100)
        // A pixel outside the picture goes nowhere.
        let before = device.calls.count
        let outside = await screen.perform(DesktopToolCall(name: "click_at", args: ["x": 900, "y": 10]), approved: true, ask: { _ in true })
        XCTAssertTrue(outside.isError)
        XCTAssertEqual(device.calls.count, before)
    }

    func testDrawByPixelsUsesTheSameMap() async throws {
        _ = await screenWithPicture()
        var drawn: DesktopRect?
        screen.drawSink = { shapes, _, _, _ in
            drawn = shapes?.first?.rect
        }
        _ = await screen.perform(DesktopToolCall(name: "draw", args: ["shapes": [["type": "box", "x": 10, "y": 10, "width": 20, "height": 10]]]), approved: true, ask: { _ in true })
        let box = try XCTUnwrap(drawn)
        XCTAssertEqual(box.x, 1_460, accuracy: 1)
        XCTAssertEqual(box.width, 40, accuracy: 1)
    }

    func testWithoutScreenRecordingThePixelToolsAreHiddenAndTheBlockSaysWhyAndNoPictureIsAsked() async throws {
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture(false))
        let tree = await screen.readTree()
        XCTAssertEqual(screen.hiddenTools, DeviceDesktopScreen.pictureTools)
        let block = await screen.screenBlock(after: nil, tree: tree)
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains("Screen Recording"), block.text)
        XCTAssertFalse(device.names.contains("desktop_screen"))
        let hidden = DeviceDesktopScreen.unsupportedTools.union(screen.hiddenTools)
        let names = DesktopAgentTools.tools(effort: true, hiding: hidden).map(\.name)
        for name in ["click_at", "element_at", "screenshot", "capture"] { XCTAssertFalse(names.contains(name), name) }
        for name in ["hover", "drag", "system_key", "show_menu", "menu_bar", "press"] { XCTAssertTrue(names.contains(name), name) }
        // With it allowed, the pixel tools come back.
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture(true))
        _ = await screen.readTree()
        XCTAssertTrue(screen.hiddenTools.isEmpty)
    }

    func testAnOlderAppThatDoesNotSayHidesThePixelTools() async {
        _ = await screen.readTree()
        XCTAssertEqual(screen.hiddenTools, DeviceDesktopScreen.pictureTools)
    }

    func testThePrivateWindowRefusalBecomesTheTextALocalRunGives() async throws {
        device.replies["desktop_read"] = DeviceDesktopReply(text: DeviceDesktopScreen.refusalText, isError: true)
        let tree = await screen.readTree()
        XCTAssertEqual(tree.shown, ServiceDesktopScreen.privateWindowText)
        XCTAssertTrue(tree.noApp)
        device.replies["desktop_press"] = DeviceDesktopReply(text: DeviceDesktopScreen.refusalText, isError: true)
        device.replies["desktop_read"] = DeviceDesktopReply(text: Self.read)
        let again = await screen.readTree()
        let press = await screen.perform(DesktopToolCall(name: "press", args: ["id": try id(of: "Archive", in: again)]), approved: true, ask: { _ in true })
        XCTAssertTrue(press.isError)
        XCTAssertTrue(press.text.contains(ServiceDesktopScreen.privateWindowText), press.text)
        XCTAssertFalse(press.text.contains("1Password"))
        // A refused picture says the same.
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture())
        device.replies["desktop_screen"] = DeviceDesktopReply(text: DeviceDesktopScreen.refusalText, isError: true)
        let ok = await screen.readTree()
        let block = await screen.screenBlock(after: nil, tree: ok)
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains(ServiceDesktopScreen.privateWindowText), block.text)
    }

    func testSystemKeysShowMenuAndMenuBarGoToTheDeviceAndAHoverIsGivenBackAtTheEnd() async throws {
        let tree = await screen.readTree()
        let archive = try id(of: "Archive", in: tree)
        _ = await screen.perform(DesktopToolCall(name: "system_key", args: ["name": "volume_up", "count": 2]), approved: true, ask: { _ in true })
        XCTAssertEqual(device.calls.last?.name, "desktop_system_key")
        XCTAssertEqual(device.calls.last?.arguments["name"] as? String, "volume_up")
        XCTAssertEqual(device.calls.last?.arguments["count"] as? Int, 2)
        _ = await screen.perform(DesktopToolCall(name: "show_menu", args: ["id": archive]), approved: true, ask: { _ in true })
        XCTAssertEqual(device.calls.last?.name, "desktop_show_menu")
        XCTAssertEqual(device.calls.last?.arguments["ref"] as? String, "#archive")
        device.replies["desktop_menu_bar"] = DeviceDesktopReply(text: #"{"items":[{"app":"Notes","name":"File","status_item":false},{"app":"Clock","name":"Time","status_item":true}]}"#)
        let list = await screen.perform(DesktopToolCall(name: "menu_bar", args: [:]), approved: true, ask: { _ in true })
        XCTAssertTrue(list.text.contains("Notes menu: File") && list.text.contains("Clock status item: Time"), list.text)
        _ = await screen.perform(DesktopToolCall(name: "hover", args: ["id": archive]), approved: true, ask: { _ in true })
        await screen.finish()
        XCTAssertEqual(device.names.suffix(1), ["desktop_pointer_back"])
        await screen.finish()
        XCTAssertEqual(device.names.filter { $0 == "desktop_pointer_back" }.count, 1, "given back once")
    }

    func testTheSettleSamplesTheGreyPrintMadeOnTheDevice() async throws {
        device.replies["desktop_read"] = DeviceDesktopReply(text: readWithPicture())
        _ = await screen.readTree()
        let cells = Data(repeating: 100, count: 32 * 32).base64EncodedString()
        device.replies["desktop_print"] = DeviceDesktopReply(text: #"{"width":32,"height":32,"cells":"\#(cells)","display_number":1}"#)
        let change = await screen.readChange()
        XCTAssertEqual(change?.pixels?.cells.count, 1_024)
        XCTAssertEqual(change?.pixels?.width, 32)
    }
}
