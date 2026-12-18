import XCTest
@testable import IronPet
@testable import IronPetCore

/// Hover with the real pointer, show menu and right click, other actions, and window items in menus (S130, S131, S144).
@MainActor
final class DesktopHoverTests: XCTestCase {
    var ax: FakeAX!
    var service: DesktopService!
    var screen: ServiceDesktopScreen!
    var privacy: CapturePrivacy!
    var records: [DesktopActionRecord] = []
    var moved: [(point: DesktopPoint, events: Int)] = []
    var questions: [String] = []
    var answer = true

    let windowFrame = DesktopRect(x: 100, y: 50, width: 800, height: 600)
    let row = FakeEl(AXNode(role: "Row", title: "Message from Dana"), actions: ["AXPress", "AXShowMenu"])
    let plainRow = FakeEl(AXNode(role: "Row", title: "Message from Lee"), actions: ["AXPress"])
    let stepper = FakeEl(AXNode(role: "Incrementor", title: "Amount"), actions: ["AXIncrement", "AXDecrement"])
    let delete = FakeEl(AXNode(role: "Button", title: "Delete"), actions: ["AXPress", "AXShowMenu"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let group = FakeEl(AXNode(role: "Group", description: "Container"), actions: ["AXPress", "AXShowMenu"])

    override func setUp() async throws {
        row.frame = DesktopRect(x: 120, y: 100, width: 300, height: 40)
        plainRow.frame = DesktopRect(x: 120, y: 150, width: 300, height: 40)
        stepper.frame = DesktopRect(x: 500, y: 100, width: 80, height: 30)
        delete.frame = DesktopRect(x: 500, y: 200, width: 80, height: 30)
        secret.frame = DesktopRect(x: 500, y: 300, width: 200, height: 30)
        let window = FakeEl(AXNode(role: "Window", title: "Chat"), [row, plainRow, stepper, delete, secret, group])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        ax.hitTest = { [row, plainRow, stepper, delete, secret] point in
            for el in [row, plainRow, stepper, delete, secret] where el.frame?.contains(point) == true { return el }
            return nil
        }
        records = []
        questions = []
        answer = true
        privacy = CapturePrivacy()
        make()
    }

    private func make() {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.record = { [unowned self] in records.append($0) }
        moved = []
        deps.pointerMoved = { [unowned self] point in moved.append((point, ax.pointer.events.count)) }
        service = DesktopService(deps)
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, "no \(label) in \(text)")
        return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
    }

    private func run(_ name: String, _ args: [String: Any] = [:]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            return answer
        }
    }

    private func png(width: Int, height: Int) -> Data {
        func be(_ value: Int) -> [UInt8] { [UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)] }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + be(13) + Array("IHDR".utf8) + be(width) + be(height))
    }

    // MARK: S130 hover

    func testHoverMovesTheRealPointerOverTheElementAndWaits() async throws {
        let tree = await screen.readTree()
        let result = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        let center = try XCTUnwrap(row.frame?.center)
        XCTAssertEqual(ax.pointer.current, center)
        let moves = ax.pointer.events.filter { $0.phase == .move }
        XCTAssertEqual(moves.last?.point, center)
        XCTAssertTrue(ax.pointer.events.allSatisfy { $0.phase == .move }, "a hover presses nothing")
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertTrue(service.isHovering)
        XCTAssertTrue(records.contains { $0.action == "hover" && $0.outcome == .done })
    }

    func testHoverTellsTheFlameTheTargetBeforeThePointerMoves() async throws {
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertEqual(moved.map(\.point), [try XCTUnwrap(row.frame?.center)])
        XCTAssertEqual(moved.first?.events, 0)
    }

    func testHoverBringsTheWindowToTheFrontFirst() async throws {
        let tree = await screen.readTree()
        ax.frontPid = 999 // another process holds the front
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertEqual(ax.activated, ["Notes"])
    }

    func testHoverHoldsThroughTheNextReadAndTheNextAction() async throws {
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        let held = ax.pointer.current
        _ = await screen.readTree()
        XCTAssertTrue(service.isHovering, "a tree read does not let go")
        let pressed = await run("press", ["id": try id("Message from Lee", in: tree.text)])
        XCTAssertFalse(pressed.isError, pressed.text)
        XCTAssertTrue(service.isHovering, "an action does not let go")
        XCTAssertEqual(ax.pointer.current, held)
        XCTAssertTrue(ax.pointer.warps.isEmpty, "nothing moved the pointer meanwhile")
    }

    func testTheNextPictureIsTakenWhileTheHoverHolds() async throws {
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        let look = await run("element_at", ["x": 1, "y": 1])
        XCTAssertTrue(look.isError, "there is no picture yet, and the call must not let the pointer go")
        XCTAssertTrue(service.isHovering)
    }

    func testTheEndOfTheRequestPutsThePointerBack() async throws {
        ax.pointer.home = DesktopPoint(x: 5, y: 6)
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        _ = await run("hover", ["id": try id("Message from Lee", in: tree.text)])
        await screen.finish()
        XCTAssertEqual(ax.pointer.warps, [DesktopPoint(x: 5, y: 6)], "back to where it was before the first hover, once")
        XCTAssertFalse(service.isHovering)
    }

    func testTheMouseTheUserMovesEndsTheHoldWithoutPuttingAnythingBack() async throws {
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        ax.pointer.current = DesktopPoint(x: 700, y: 500) // the user moved it
        _ = await screen.readTree()
        XCTAssertFalse(service.isHovering, "the next read sees the pointer is elsewhere")
        await screen.finish()
        XCTAssertTrue(ax.pointer.warps.isEmpty, "the pointer stays where the user put it")
    }

    func testTheInputGuardEndsTheHoldAtOnce() async throws {
        let tree = await screen.readTree()
        _ = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        screen.userTookMouse()
        XCTAssertFalse(service.isHovering)
        await screen.finish()
        XCTAssertTrue(ax.pointer.warps.isEmpty)
    }

    func testHoverByPixelUsesTheLatestPicture() async throws {
        _ = await screen.readTree()
        screen.pictureMap = DesktopPictureMap(display: DesktopRect(x: 100, y: 50, width: 800, height: 600), width: 800, height: 600)
        let result = await run("hover", ["x": 100, "y": 100])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try XCTUnwrap(ax.pointer.current).x, 200, accuracy: 0.01, "window x 100 plus pixel 100 at scale 1")
        XCTAssertEqual(try XCTUnwrap(ax.pointer.current).y, 150, accuracy: 0.01)
    }

    func testHoverByPixelNeedsAPicture() async {
        let result = await run("hover", ["x": 10, "y": 10])
        XCTAssertTrue(result.isError)
        XCTAssertNil(ax.pointer.current)
    }

    func testHoverRefusesAPasswordFieldAndExcludedApps() async throws {
        let tree = await screen.readTree()
        let refused = await run("hover", ["id": passwordID(in: tree.text)])
        XCTAssertTrue(refused.isError, refused.text)
        XCTAssertTrue(ax.pointer.events.isEmpty)
        privacy.setExcluded(["com.example.notes"])
        let excluded = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertTrue(excluded.isError, excluded.text)
        XCTAssertTrue(ax.pointer.events.isEmpty)
    }

    private func passwordID(in text: String) -> Int {
        let line = text.split(separator: "\n").first { $0.contains("passwordfield") }
        return line.flatMap { Int($0.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }) } ?? 0
    }

    func testHoverOverAButtonThatSaysDeleteDoesNotAsk() async throws {
        let tree = await screen.readTree()
        let result = await run("hover", ["id": try id("Delete", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty, "a hover presses nothing")
    }

    func testHoverFailsWhenThePointerCannotBeDriven() async throws {
        ax.hasPointer = false
        let tree = await screen.readTree()
        let result = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("cannot move the pointer"), result.text)
        XCTAssertFalse(service.isHovering)
    }

    func testAHoverThatFailsHalfWayPutsThePointerBack() async throws {
        ax.pointer.home = DesktopPoint(x: 5, y: 6)
        ax.pointer.failOnEvent = 1 // the approach move lands, the move onto the element does not
        let tree = await screen.readTree()
        let result = await run("hover", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertTrue(result.isError)
        XCTAssertFalse(service.isHovering)
        XCTAssertEqual(ax.pointer.current, DesktopPoint(x: 5, y: 6), "the pointer is not left on the approach point")
    }

    // MARK: S131 show menu

    func testShowMenuUsesTheElementsOwnAXShowMenu() async throws {
        let tree = await screen.readTree()
        let result = await run("show_menu", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.performed.map(\.0), ["AXShowMenu"])
        XCTAssertTrue(ax.mouseEvents.isEmpty, "no click when the element offers the action")
    }

    func testShowMenuRightClicksWhenTheElementDoesNotOfferIt() async throws {
        let tree = await screen.readTree()
        let result = await run("show_menu", ["id": try id("Message from Lee", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(ax.performed.isEmpty)
        let phases = ax.mouseEvents.map(\.0).filter { $0.phase != .move }
        XCTAssertEqual(phases.map(\.phase), [.down, .up])
        XCTAssertTrue(phases.allSatisfy { $0.button == .right })
        XCTAssertEqual(ax.mouseEvents.last?.0.point, plainRow.frame?.center)
    }

    func testShowMenuFallsBackToARightClickWhenTheAppRefusesTheAction() async throws {
        let tree = await screen.readTree()
        ax.refuses = ["AXShowMenu"]
        let result = await run("show_menu", ["id": try id("Message from Dana", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertTrue(ax.mouseEvents.contains { $0.0.button == .right && $0.0.phase == .down })
    }

    func testShowMenuOnARiskyElementAsksOnceAndStopsOnNo() async throws {
        answer = false
        let tree = await screen.readTree()
        let result = await run("show_menu", ["id": try id("Delete", in: tree.text)])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(questions.count, 1, "no second question for the right click")
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    // MARK: S131 other actions in the tree

    func testTheTreeListsOtherActionsAndLeavesPressOut() async throws {
        let tree = await screen.readTree()
        XCTAssertTrue(tree.text.contains("row \"Message from Dana\" (actions: ShowMenu)"), tree.text)
        XCTAssertTrue(tree.text.contains("incrementor \"Amount\" (actions: Increment, Decrement)"), tree.text)
        XCTAssertFalse(tree.text.contains("Lee\" (actions"), tree.text)
    }

    func testActionsAreReadOnlyForElementsTheTreeMayList() async {
        let before = ax.actionReads
        _ = await screen.readTree()
        // Five listed elements (two rows, the stepper, the button, the password field is skipped) and the container is not asked.
        XCTAssertEqual(ax.actionReads - before, 4)
    }

    func testPressRunsAnotherActionByName() async throws {
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Amount", in: tree.text), "action": "Increment"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.performed.map(\.0), ["AXIncrement"])
        let missing = await run("press", ["id": try id("Amount", in: tree.text), "action": "Explode"])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("AXIncrement"), "the error names what the element has: \(missing.text)")
    }

    func testACustomActionRunsByItsListedNameAndAsksWhenItSaysDelete() async throws {
        let custom = FakeEl(AXNode(role: "Row", title: "Message from Kim"), actions: ["AXPress", "Name:Delete\nTarget:0x0\nSelector:(null)"])
        custom.frame = DesktopRect(x: 120, y: 250, width: 300, height: 40)
        let window = FakeEl(AXNode(role: "Window", title: "Chat"), [custom])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        make()
        let tree = await screen.readTree()
        XCTAssertTrue(tree.text.contains("actions: Delete"), tree.text)
        answer = false
        let declined = await run("press", ["id": try id("Message from Kim", in: tree.text), "action": "Delete"])
        XCTAssertTrue(declined.isError)
        XCTAssertEqual(questions.count, 1, "an action named Delete asks, whatever the row is called")
        XCTAssertTrue(ax.performed.isEmpty)
        answer = true
        let ran = await run("press", ["id": try id("Message from Kim", in: tree.text), "action": "Delete"])
        XCTAssertFalse(ran.isError, ran.text)
        XCTAssertEqual(ax.performed.map(\.0), ["Name:Delete\nTarget:0x0\nSelector:(null)"])
    }

    func testASelectableStaticTextShowsAsActionable() async throws {
        let days = (1...12).map { FakeEl(AXNode(role: "StaticText", value: "\($0)"), settable: $0 == 5 ? ["AXSelected"] : []) }
        let window = FakeEl(AXNode(role: "Window", title: "Chat"), [FakeEl(AXNode(role: "Group", description: "Grid"), days)])
        window.frame = windowFrame
        ax.window = window
        let tree = await screen.readTree()
        XCTAssertTrue(tree.text.contains("statictext \"5\" (actionable)"), tree.text)
        XCTAssertFalse(tree.text.contains("statictext \"6\""), tree.text)
    }

    // MARK: S144 windows in menus

    private func menuBar(of app: CaptureApp, _ items: [FakeEl]) {
        ax.menuTree = FakeEl(AXNode(role: "Menu", title: "Window"), items)
        ax.menuBarList = [DesktopMenuBarItem(app: app, title: "Window", kind: .appMenu, element: FakeEl(AXNode(role: "MenuBarItem", title: "Window")))]
    }

    private func windowRef(_ app: CaptureApp, _ title: String, id: UInt32) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: windowFrame, displayID: 1, isFront: false)
    }

    func testABrowsersWindowMenuNamesNoWindow() async {
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Browser", pid: 4242)
        ax.app = browser
        ax.windowRefs = [windowRef(browser, "Inbox", id: 1), windowRef(browser, "Secret plans (Incognito)", id: 2)]
        menuBar(of: browser, [FakeEl(AXNode(role: "MenuItem", title: "Minimize"), actions: ["AXPress"]),
                              FakeEl(AXNode(role: "MenuItem", title: "")),
                              FakeEl(AXNode(role: "MenuItem", title: "Inbox"), actions: ["AXPress"]),
                              FakeEl(AXNode(role: "MenuItem", title: "Secret plans (Incognito)"), actions: ["AXPress"]),
                              FakeEl(AXNode(role: "MenuItem", title: "Window not on the list"), actions: ["AXPress"])])
        make()
        let result = await run("menu_bar", ["name": "window"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("Secret plans"), result.text)
        XCTAssertFalse(result.text.contains("Incognito"), result.text)
        XCTAssertFalse(result.text.contains("Inbox"), "a browser's private windows cannot be told apart, so no title is shown: \(result.text)")
        XCTAssertFalse(result.text.contains("not on the list"), "items under the last separator are windows too: \(result.text)")
        XCTAssertTrue(result.text.contains("Minimize"), result.text)
        XCTAssertTrue(result.text.contains("a private window") || result.text.contains("a browser window"), result.text)
    }

    func testAnotherAppsWindowMenuShowsNormalTitlesAndHidesARefusedWindow() async {
        let vault = CaptureApp(bundleId: "com.example.vault", name: "Vault", pid: 99)
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs = [windowRef(ax.app, "Shopping list", id: 1), windowRef(vault, "Passwords", id: 2)]
        menuBar(of: ax.app, [FakeEl(AXNode(role: "MenuItem", title: "Shopping list"), actions: ["AXPress"]),
                             FakeEl(AXNode(role: "MenuItem", title: "Passwords"), actions: ["AXPress"])])
        make()
        let result = await run("menu_bar", ["name": "window"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Shopping list"), "a normal window of a plain app is shown: \(result.text)")
        XCTAssertFalse(result.text.contains("Passwords"), result.text)
        XCTAssertTrue(result.text.contains("a private window"), result.text)
    }

    func testAScrubbedWindowItemCannotBePressed() async throws {
        let vault = CaptureApp(bundleId: "com.example.vault", name: "Vault", pid: 99)
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs = [windowRef(vault, "Passwords", id: 2)]
        menuBar(of: ax.app, [FakeEl(AXNode(role: "MenuItem", title: "Passwords"), actions: ["AXPress"])])
        make()
        let result = await run("menu_bar", ["name": "window"])
        let target = try id("a private window", in: result.text)
        let pressed = await run("press", ["id": target])
        XCTAssertTrue(pressed.isError, "the item no longer matches what was read, so it is not pressed")
        XCTAssertTrue(ax.performed.isEmpty)
    }
}
