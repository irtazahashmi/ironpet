import XCTest
@testable import IronPet
@testable import IronPetCore

/// Other windows, displays, menu bar apps and the app lookup, on the synthetic Mac.
@MainActor
final class DesktopWindowsTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var service: DesktopService!
    var launcher: FakeLauncher!
    var privacy: CapturePrivacy!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []

    let save = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])
    let mate = CaptureApp(bundleId: "fi.zendit.WalkingPad", name: "WalkingMate", pid: 77)
    let calendar = CaptureApp(bundleId: "com.example.calendar", name: "Calendar", pid: 88)
    let vault = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 99)
    var deleteEvent = FakeEl(AXNode(role: "Button", title: "Delete event"), actions: ["AXPress"])
    var calendarRoot: FakeEl!
    var menuItem: FakeEl!

    private func window(_ app: CaptureApp, _ title: String, id: UInt32, display: UInt32, x: Double, front: Bool = false) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: DesktopRect(x: x, y: 0, width: 800, height: 600), displayID: display, isFront: front)
    }

    override func setUp() async throws {
        let main = FakeEl(AXNode(role: "Window", title: "Draft"), [save])
        main.frame = DesktopRect(x: 0, y: 0, width: 800, height: 600)
        ax = FakeAX(window: main)
        deleteEvent = FakeEl(AXNode(role: "Button", title: "Delete event"), actions: ["AXPress"])
        calendarRoot = FakeEl(AXNode(role: "Window", title: "Week"), [deleteEvent])
        calendarRoot.frame = DesktopRect(x: -1600, y: 100, width: 1600, height: 900)
        ax.otherApps = [(calendar, [DesktopWindowInfo(title: "Week", windowID: 20, focused: true, element: calendarRoot)]),
                        (vault, [DesktopWindowInfo(title: "Vault", windowID: 30, focused: true, element: FakeEl(AXNode(role: "Window", title: "Vault")))]),
                        (mate, [])]
        ax.displayList = [DesktopDisplay(id: 1, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), scale: 2),
                          DesktopDisplay(id: 2, frame: DesktopRect(x: -1600, y: 0, width: 1600, height: 1000), scale: 1)]
        ax.windowRefs = [window(calendar, "Week", id: 20, display: 2, x: -1600), window(ax.app, "Draft", id: 77, display: 1, x: 0, front: true),
                         window(vault, "Vault", id: 30, display: 1, x: 800)]
        menuItem = FakeEl(AXNode(role: "MenuItem", title: "Steps today"), actions: ["AXPress"])
        ax.menuTree = FakeEl(AXNode(role: "Menu", title: "WalkingMate"), [menuItem, FakeEl(AXNode(role: "MenuItem", title: "Disconnect pad"), actions: ["AXPress"])])
        ax.menuBarList = [DesktopMenuBarItem(app: mate, title: "WalkingMate", kind: .status, element: FakeEl(AXNode(role: "MenuBarItem", title: "WalkingMate"))),
                          DesktopMenuBarItem(app: vault, title: "Vault", kind: .status, element: FakeEl(AXNode(role: "MenuBarItem", title: "Vault"))),
                          DesktopMenuBarItem(app: ax.app, title: "File", kind: .appMenu, element: FakeEl(AXNode(role: "MenuBarItem", title: "File")))]
        launcher = FakeLauncher()
        records = []
        questions = []
        privacy = CapturePrivacy()
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in XCTFail("the screen's approver replaces this one"); return false }
        deps.record = { [unowned self] in records.append($0) }
        service = DesktopService(deps)
        screen = ServiceDesktopScreen(service: service, launcher: launcher)
    }

    private func run(_ name: String, _ args: [String: Any] = [:]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in
            questions.append(question)
            return false
        }
    }

    // MARK: Menu bar apps (S69 to S75)

    func testAMenuBarAppIsListedAndOpenedByATolerantName() async {
        let list = await run("menu_bar")
        XCTAssertTrue(list.text.contains("WalkingMate"), list.text)
        XCTAssertTrue(list.text.contains("File"), "the front app's own menus are reachable (S72)")
        let opened = await run("menu_bar", ["name": "walking mate"])
        XCTAssertFalse(opened.isError, opened.text)
        XCTAssertEqual(ax.openedItems, ["WalkingMate"])
        XCTAssertTrue(opened.text.contains("Steps today"), "the menu that appeared is read: \(opened.text)")
        XCTAssertTrue(records.contains { $0.action == "menu_bar" && $0.note.contains("asked for \"walking mate\", opened WalkingMate") }, "S75")
    }

    func testSeveralMatchingItemsAskInsteadOfOpening() async {
        ax.menuBarList.append(DesktopMenuBarItem(app: mate, title: "WalkingMate Pro", kind: .status, element: FakeEl(AXNode(role: "MenuBarItem", title: "WalkingMate Pro"))))
        let result = await run("menu_bar", ["name": "walking"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Ask the user which one"), result.text)
        XCTAssertTrue(ax.openedItems.isEmpty)
    }

    func testAMenuItemIsPressedByIdAndAnApprovalWordStillAsks() async throws {
        let opened = await run("menu_bar", ["name": "walkingmate"])
        func id(_ label: String) throws -> Int {
            let line = try XCTUnwrap(opened.text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, opened.text)
            return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        }
        let press = await run("press", ["id": try id("Steps today")])
        XCTAssertFalse(press.isError, press.text)
        XCTAssertEqual(ax.performed.map(\.1), ["Steps today"])
        let risky = await run("press", ["id": try id("Disconnect pad")])
        XCTAssertTrue(risky.isError)
        XCTAssertEqual(questions.count, 1, "disconnecting asks first")
    }

    func testTheMenuIsClosedWithEscWhenTheRequestEnds() async {
        _ = await run("menu_bar", ["name": "walkingmate"])
        screen.reset()
        for _ in 0..<100 where ax.posted.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(ax.posted.map(\.0.label), ["escape"])
    }

    func testAMenuThatAlreadyClosedGetsNoEscAtTheEnd() async {
        _ = await run("menu_bar", ["name": "walkingmate"])
        ax.menuTree?.gone = true // a menu item ran and closed the menu
        screen.reset()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(ax.posted.isEmpty, "an Esc now would reach what the item opened")
    }

    func testEscClosesOneLevelAtATimeUntilTheMenuIsGone() async {
        _ = await run("menu_bar", ["name": "walkingmate"])
        var levels = 0
        ax.onPost = { [unowned self] in
            levels += 1
            if levels >= 2 { ax.menuTree?.gone = true } // a submenu was open: the second Esc closes the menu
        }
        screen.reset()
        for _ in 0..<100 where levels < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(ax.posted.count, 2)
    }

    func testExcludedAppsAndPasswordManagersNeverAppearInTheMenuBarList() async {
        privacy.setExcluded(["fi.zendit.WalkingPad"])
        let list = await run("menu_bar")
        XCTAssertFalse(list.text.contains("WalkingMate"))
        XCTAssertFalse(list.text.contains("Vault"), "a password manager is never listed")
        let open = await run("menu_bar", ["name": "vault"])
        XCTAssertTrue(open.isError)
        XCTAssertTrue(ax.openedItems.isEmpty)
    }

    func testAFailedOpenAppNamesTheClosestRunningApps() async {
        let result = await run("open_app", ["name": "walkmatt"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("WalkingMate"), result.text)
        XCTAssertTrue(records.contains { $0.action == "open_app" && $0.app == "walkmatt" && $0.note.contains("closest: WalkingMate") }, "S75")
    }

    // MARK: The accessory app in front (S76, S77)

    func testAFrontAppWithNoWindowReadsItsMenuBarItem() async {
        ax.app = mate
        ax.noWindows = true
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure)
        XCTAssertTrue(tree.text.contains("menu bar item"), tree.text)
    }

    func testAFrontAppWithNeitherWindowNorItemDoesNotEndTheRequestAndTheNextOneWorks() async {
        ax.noWindows = true
        ax.menuBarList = []
        let none = await screen.readTree()
        XCTAssertNil(none.failure, "no failure, so the request goes on")
        XCTAssertTrue(none.text.contains("has no window"), none.text)
        ax.noWindows = false
        let next = await screen.readTree()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.text.contains("Save"), next.text)
    }

    func testTheDefaultTreeIsTheFrontWindowAloneWithNoWindowList() async {
        let tree = await screen.readTree()
        XCTAssertTrue(tree.text.hasPrefix("Frontmost app: Notes\nWindow: \"Draft\"\n"), tree.text)
        XCTAssertFalse(tree.text.contains("[w1]"))
        XCTAssertFalse(tree.text.contains("menu"))
    }

    // MARK: Windows and displays (S79 to S84)

    func testTheWindowListHasEveryAllowedWindowOnBothDisplays() async {
        let list = await run("list_windows")
        let lines = list.text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2, list.text)
        XCTAssertTrue(lines[0].contains("Notes") && lines[0].contains("display 1") && lines[0].contains("front"), lines[0])
        XCTAssertTrue(lines[1].contains("Calendar") && lines[1].contains("display 2"), lines[1])
        XCTAssertFalse(list.text.contains("Vault"), "a password manager is not listed")
    }

    func testAnotherWindowIsReadAndPicturedWithoutRaisingIt() async {
        _ = await run("list_windows")
        let read = await run("read_window", ["window": "w2"])
        XCTAssertFalse(read.isError, read.text)
        XCTAssertTrue(read.text.contains("Delete event"), read.text)
        ax.picture = Data([0x89, 0x50, 0x4E, 0x47])
        let picture = await run("screenshot", ["window": "w2"])
        XCTAssertFalse(picture.isError, picture.text)
        XCTAssertTrue(ax.activated.isEmpty, "nothing was brought to the front")
    }

    func testAnIdFromOneWindowIsRefusedForAnother() async throws {
        _ = await run("list_windows")
        let read = await run("read_window", ["window": "w2"])
        let line = try XCTUnwrap(read.text.split(separator: "\n").first { $0.contains("Delete event") })
        let id = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let wrong = await run("press", ["id": id, "window": "w1"])
        XCTAssertTrue(wrong.isError)
        XCTAssertTrue(wrong.text.contains("another window"), wrong.text)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testAPixelOfAnotherWindowsPictureMapsThroughItsOwnFrameOnTheSecondDisplay() async {
        _ = await run("list_windows")
        // A 1600 x 900 point window at x -1600 shown in an 800 x 450 picture.
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        png += Data([0, 0, 3, 0x20, 0, 0, 1, 0xC2])
        ax.picture = png
        _ = await run("screenshot", ["window": "w2"])
        let target = await screen.target(of: DesktopToolCall(name: "click_at", args: ["x": 400, "y": 225]))
        XCTAssertEqual(target.point, DesktopPoint(x: -800, y: 550), "the window's origin and size, not the front window's")
    }

    func testAClickInAPictureOfASecondWindowOfAnAppLandsInThatWindow() async {
        let month = FakeEl(AXNode(role: "Window", title: "Month"))
        month.frame = DesktopRect(x: -1500, y: 200, width: 1000, height: 600)
        ax.otherApps[0].windows.append(DesktopWindowInfo(title: "Month", windowID: 21, focused: false, element: month))
        ax.windowRefs.append(window(calendar, "Month", id: 21, display: 2, x: -1500))
        let list = await run("list_windows")
        let line = list.text.split(separator: "\n").first { $0.contains("Month") }.map(String.init) ?? ""
        let handle = line.drop { $0 != "w" }.dropFirst().prefix { $0.isNumber }
        // A 1000 x 600 point window shown in a 500 x 300 picture.
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        png += Data([0, 0, 1, 0xF4, 0, 0, 1, 0x2C])
        ax.picture = png
        let picture = await run("screenshot", ["window": "w\(handle)"])
        XCTAssertFalse(picture.isError, picture.text)
        let click = await run("click_at", ["x": 250, "y": 150])
        XCTAssertFalse(click.isError, click.text)
        let point = ax.mouseEvents.first?.0.point
        XCTAssertEqual(point, DesktopPoint(x: -1000, y: 500), "the Month window, not the Calendar window that has the focus")
    }

    func testAPictureOfADisplayBlanksWhatThePrivacyRulesRefuse() async {
        privacy.setExcluded(["com.example.calendar"])
        let picture = await run("screenshot", ["display": 1])
        XCTAssertFalse(picture.isError, picture.text)
        XCTAssertEqual(ax.displayShots.first?.id, 1)
        XCTAssertEqual(ax.displayShots.first?.blanking, [DesktopRect(x: 800, y: 0, width: 800, height: 600)], "the password manager's window on display 1")
        let second = await run("screenshot", ["display": 2])
        XCTAssertFalse(second.isError)
        XCTAssertEqual(ax.displayShots.last?.blanking, [DesktopRect(x: -1600, y: 0, width: 800, height: 600)], "the excluded Calendar window on display 2")
        let after = await run("click_at", ["x": 10, "y": 10])
        XCTAssertTrue(after.isError, "a picture of a display cannot be clicked")
    }

    func testAnExcludedAppAndAPrivateWindowAreMissingFromTheListAndTheReads() async {
        privacy.setExcluded(["com.example.calendar"])
        ax.windowRefs.append(window(CaptureApp(bundleId: "com.google.Chrome", name: "Chrome", pid: 55), "Incognito", id: 40, display: 1, x: 0))
        let list = await run("list_windows")
        XCTAssertFalse(list.text.contains("Calendar"))
        XCTAssertFalse(list.text.contains("Incognito"))
        let read = await run("read_window", ["window": "w2"])
        XCTAssertTrue(read.isError, "w2 is not a window any more")
    }

    func testTheApprovalRulesApplyToTheWindowThatIsActedOn() async throws {
        _ = await run("list_windows")
        let read = await run("read_window", ["window": "w2"])
        let line = try XCTUnwrap(read.text.split(separator: "\n").first { $0.contains("Delete event") })
        let id = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let result = await run("press", ["id": id, "window": "w2"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(questions.count, 1, "deleting in the other window asks first")
        XCTAssertTrue(ax.performed.isEmpty)
    }
}
