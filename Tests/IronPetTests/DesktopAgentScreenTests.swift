import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class FakeLauncher: DesktopAppLauncher {
    var installed: Set<String> = ["safari"]
    var opened: [String] = []
    var broughtForward: [Int32] = []
    func bringToFront(pid: Int32, name: String) async -> DesktopAppOpen { broughtForward.append(pid); return .opened(name) }
    func exists(_ name: String) -> Bool { installed.contains(name.lowercased()) }
    func open(_ name: String) async -> String? {
        guard exists(name) else { return nil }
        opened.append(name)
        return name.capitalized
    }
}

/// The desktop agent's screen on the synthetic app: every call goes through `DesktopService`, so the rules of the `desktop_*` tools hold.
@MainActor
final class DesktopAgentScreenTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var launcher: FakeLauncher!
    var opener: FakeOpener!
    var records: [DesktopActionRecord] = []
    /// Each point the flame was told about, and how many pointer events had been posted by then (S128).
    var moved: [(point: DesktopPoint, events: Int)] = []
    var questions: [String] = []
    var answer = true
    var privacy: CapturePrivacy!

    let windowFrame = DesktopRect(x: -1000, y: 50, width: 800, height: 600)
    let save = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])
    let delete = FakeEl(AXNode(role: "Button", title: "Delete"), actions: ["AXPress"])
    let field = FakeEl(AXNode(role: "TextField", title: "Title", value: ""), settable: ["AXValue"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let page = FakeEl(AXNode(role: "ScrollArea", description: "Page"))

    override func setUp() async throws {
        save.frame = DesktopRect(x: -900, y: 100, width: 100, height: 40)
        delete.frame = DesktopRect(x: -700, y: 100, width: 100, height: 40)
        field.frame = DesktopRect(x: -900, y: 160, width: 200, height: 30)
        secret.frame = DesktopRect(x: -900, y: 200, width: 200, height: 30)
        page.frame = DesktopRect(x: -1000, y: 250, width: 800, height: 400)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [save, delete, field, secret, page])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        ax.focusedEl = field
        ax.hitTest = { [save, delete] point in point.x < -750 ? save : delete }
        launcher = FakeLauncher()
        opener = FakeOpener()
        records = []
        questions = []
        answer = true
        privacy = CapturePrivacy()
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.opener = opener
        deps.enabled = { true }
        deps.approve = { _ in XCTFail("the screen's approver replaces this one"); return false }
        deps.record = { [unowned self] in records.append($0) }
        moved = []
        deps.pointerMoved = { [unowned self] point in moved.append((point, ax.pointer.events.count)) }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: launcher)
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, "no \(label) in \(text)")
        let number = line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }
        return try XCTUnwrap(Int(number))
    }

    private func run(_ name: String, _ args: [String: Any] = [:], approved: Bool = false) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: approved) { [unowned self] question in
            questions.append(question)
            return answer
        }
    }

    private func png(width: Int, height: Int) -> Data {
        func be(_ value: Int) -> [UInt8] { [UInt8(value >> 24 & 255), UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)] }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + be(13) + Array("IHDR".utf8) + be(width) + be(height))
    }

    // MARK: Reading

    func testTheFrontWindowIsReadWithIdsAndNoPasswordText() async throws {
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure)
        XCTAssertTrue(tree.text.contains("Frontmost app: Notes\nWindow: \"Draft\""), tree.text)
        XCTAssertNoThrow(try id("Save", in: tree.text))
        XCTAssertFalse(tree.text.contains("hunter2"))
        XCTAssertTrue(tree.text.contains("passwordfield"))
    }

    func testTheRememberedPreviousAppIsReadWhenIronpetIsInFront() async {
        _ = ax.frontmostApp()
        ax.ironpetInFront = true
        let tree = await screen.readTree()
        XCTAssertNil(tree.failure)
        XCTAssertTrue(tree.text.contains("Save"))
    }

    func testAnExcludedAppStaysRefusedWhenItIsTheRememberedPreviousApp() async {
        _ = ax.frontmostApp()
        ax.ironpetInFront = true
        privacy.setExcluded(["com.example.notes"])
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        let result = await DesktopService(deps).readFront()
        guard case .failure = result else { return XCTFail("an excluded previous app must be refused") }
    }

    func testNoAppInFrontOrNoAccessibilityIsAFailureTheModelCanSee() async {
        ax.frontmost = false
        let none = await screen.readTree()
        XCTAssertEqual(none.failure, "No app to control. Click the window you want to control, then try again.")
        ax.frontmost = true
        ax.trusted = false
        XCTAssertNotNil(screen.unavailable)
        let untrusted = await screen.readTree()
        XCTAssertNotNil(untrusted.failure)
    }

    func testIdsSurviveASecondRead() async throws {
        let first = try id("Save", in: await screen.readTree().text)
        save.node.title = "Save"
        let second = try id("Save", in: await screen.readTree().text)
        XCTAssertEqual(first, second)
    }

    // MARK: Acting

    func testPressUsesTheAXPressAction() async throws {
        let target = try id("Save", in: await screen.readTree().text)
        let result = await run("press", ["id": target])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.how, "AXPress")
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
        XCTAssertTrue(questions.isEmpty)
    }

    func testAnUnknownIdIsAnErrorNotACrash() async {
        _ = await screen.readTree()
        let result = await run("press", ["id": 99])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("no element with id 99"), result.text)
    }

    func testTheMarkerTargetIsTheElementsCentreAndLabel() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let aimed = await screen.target(of: DesktopToolCall(name: "press", args: ["id": target]))
        XCTAssertEqual(aimed.point, DesktopPoint(x: -650, y: 120))
        XCTAssertEqual(aimed.label, "Delete")
        XCTAssertFalse(aimed.secure)
        let none = await screen.target(of: DesktopToolCall(name: "key", args: ["combo": "cmd+t"]))
        XCTAssertNil(none.point)
    }

    func testAPasswordFieldIsMarkedSecureAndNeverOperated() async throws {
        let tree = await screen.readTree().text
        let line = try XCTUnwrap(tree.split(separator: "\n").first { $0.contains("passwordfield") })
        let target = try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
        let aimed = await screen.target(of: DesktopToolCall(name: "set_value", args: ["id": target, "text": "x"]))
        XCTAssertTrue(aimed.secure)
        let result = await run("set_value", ["id": target, "text": "x"], approved: true)
        XCTAssertTrue(result.isError, "even a yes cannot type into a password field")
        XCTAssertTrue(ax.sets.isEmpty)
    }

    func testTheServicesOwnApprovalGoesToTheLoopsPillAndANoDeclines() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        answer = false
        let result = await run("press", ["id": target])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.declined)
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("Delete"), questions[0])
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testAnActionTheUserAlreadyApprovedIsNotAskedAgain() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let result = await run("press", ["id": target], approved: true)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(ax.performed.map(\.1), ["Delete"])
    }

    func testKeysAreSentToTheFrontAppOnly() async {
        _ = await screen.readTree()
        let result = await run("key", ["combo": "cmd+t"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.posted.map(\.0.label), ["cmd+t"])
        XCTAssertEqual(ax.posted.map(\.1), [4242])
    }

    func testScrollingTheMainAreaPostsWheelEventsOverTheWindow() async {
        // Nothing is under the probe points here, so the move check cannot tell and the scroll counts as done (S5).
        ax.hitTest = { _ in nil }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down", "amount": 1.0])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.scrolls.map(\.direction), [.down])
        XCTAssertEqual(ax.scrolls.map(\.lines), [12], "one page is 12 lines")
        XCTAssertEqual(ax.scrolls.first?.point, DesktopPoint(x: -600, y: 450), "the centre of the largest scroll area (the page), CHANGE54")
        _ = await run("scroll", ["direction": "up", "amount": 0.4])
        XCTAssertEqual(ax.scrolls.last?.lines, 5)
        _ = await run("scroll", ["direction": "down", "amount": 3])
        XCTAssertEqual(ax.scrolls.last?.lines, 20, "capped")
    }

    /// Bench test 4: the wheel goes to the largest scroll area, but the target the helper card keeps clear of was the window centre, so the
    /// card could stand over the point the wheel was posted to.
    func testAScrollWithoutAnIdTargetsTheScrollAreaTheWheelGoesTo() async {
        _ = await screen.readTree()
        let aimed = await screen.target(of: DesktopToolCall(name: "scroll", args: ["direction": "down"]))
        XCTAssertEqual(aimed.frame, page.frame, "the whole area, so the card stays off it")
        XCTAssertEqual(aimed.point, DesktopPoint(x: -600, y: 450), "the area's centre, where the wheel is posted, not the window's (-600, 350)")
        ax.hitTest = { _ in nil }
        _ = await run("scroll", ["direction": "down", "amount": 1.0])
        XCTAssertEqual(ax.scrolls.first?.point, aimed.point)
    }

    func testAScrollWithoutAnIdAndWithoutAScrollAreaTargetsTheWindowCentre() async {
        let aimed = await screen.target(of: DesktopToolCall(name: "scroll", args: ["direction": "down"]))
        XCTAssertNil(aimed.frame)
    }

    // MARK: Scroll that must move the view

    /// CHANGE54, bench test 4: a scroll with no id aimed the wheel at the middle of the window, not at the list.
    func testAScrollWithNoIdAimsAtTheCentreOfTheLargestScrollArea() async {
        let sidebar = FakeEl(AXNode(role: "ScrollArea", description: "Sidebar"))
        sidebar.frame = DesktopRect(x: -1000, y: 60, width: 100, height: 120)
        let list = FakeEl(AXNode(role: "ScrollArea", description: "Items"))
        list.frame = DesktopRect(x: -880, y: 250, width: 600, height: 380)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [sidebar, field, list])
        window.frame = windowFrame
        ax.window = window
        ax.hitTest = { _ in nil }
        _ = await screen.readTree()
        _ = await run("scroll", ["direction": "down", "amount": 1.0])
        XCTAssertEqual(ax.scrolls.first?.point, DesktopPoint(x: -580, y: 440), "the centre of the biggest area, not of the window")
    }

    /// CHANGE54: the end guard reads the scroll bar of each area through the Accessibility attribute, not the tree text.
    func testTheScrollAreaStatesCarryEachBarPositionAndTheSearchFlagFollowsTyping() async {
        page.scrollPosition = 0.23
        _ = await screen.readTree()
        let states = await screen.scrollAreaStates()
        XCTAssertEqual(states.map(\.name), ["Page"])
        XCTAssertEqual(states.first?.percent, 23)
        page.scrollPosition = 1.0
        let again = await screen.scrollAreaStates()
        XCTAssertEqual(again.first?.percent, 100, "read again each time")
        page.scrollPosition = nil
        let none = await screen.scrollAreaStates()
        XCTAssertTrue(none.isEmpty, "an area with no scroll bar is not reported")
        XCTAssertFalse(screen.typedIntoSearch)
    }

    /// CHANGE55: the screen answers whether the field of the last edit is still on screen and one that waits for its edit to be committed.
    func testOpenEditStillOpenFollowsTheFieldOnScreen() async {
        let tree = await screen.readTree()
        let fieldID = tree.text.split(separator: "\n").first { $0.contains("\"Title\"") }.flatMap { line -> Int? in
            guard let open = line.firstIndex(of: "["), let close = line.firstIndex(of: "]") else { return nil }
            return Int(line[line.index(after: open)..<close])
        }
        let id = try? XCTUnwrap(fieldID)
        let open = await screen.openEditStillOpen(id: id)
        XCTAssertTrue(open, "a plain text field in an ordinary app waits for its edit")
        // A typed value changes the content hash that is the element's ref (bench round 8, test 9): the field must still be found.
        field.node.value = "15:00"
        let afterTyping = await screen.openEditStillOpen(id: id)
        XCTAssertTrue(afterTyping, "the same field after its value changed")
        let none = await screen.openEditStillOpen(id: 999)
        XCTAssertFalse(none, "an id the screen does not know")
    }

    func testTheScrollErrorListsTheScrollAreasAndWhatToTry() async {
        _ = pageThat { _, _ in }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Scroll areas in this window: ["), result.text)
        XCTAssertTrue(result.text.contains("Page"), "the area is named: " + result.text)
        XCTAssertTrue(result.text.contains("press End after clicking that list, or type in its search field"), result.text)
    }

    /// A page whose content shifts by `offset` points: the hit test answers with an element placed at that offset.
    private func pageThat(shiftedBy trigger: @escaping (inout Double, String) -> Void) -> FakeEl {
        let content = FakeEl(AXNode(role: "Group", description: "Content"))
        var offset = 0.0
        content.frame = DesktopRect(x: -1000, y: 50, width: 800, height: 600)
        ax.hitTest = { _ in content }
        let move: (String) -> Void = { name in trigger(&offset, name); content.frame = DesktopRect(x: -1000, y: 50 - offset, width: 800, height: 600) }
        ax.onScroll = { move("wheel \($0.rawValue)") }
        ax.onKey = { move($0.label) }
        screen.pause = { _ in }
        return content
    }

    func testAScrollThatMovesTheViewPostsOneWheelAndNoKey() async {
        _ = pageThat { offset, name in if name == "wheel down" { offset += 200 } }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "scrolled down, content moved", "S367: the result says whether the content moved")
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    /// Bench round 8, test 4: a list scrolled by whole rows puts a different row, with the same size and place, under each probe point.
    func testAScrollThatPutsAnotherRowUnderTheProbePointCountsAsMoved() async {
        let row = FakeEl(AXNode(role: "Button", title: "Item 1"), actions: ["AXPress"])
        row.frame = DesktopRect(x: -1000, y: 250, width: 800, height: 40)
        ax.hitTest = { _ in row }
        ax.onScroll = { _ in row.node.title = "Item 20" }
        screen.pause = { _ in }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "scrolled down, content moved")
    }

    /// Bench round 11, test 4: the element under each probe point is the list itself, so nothing about it changes when the list scrolls.
    /// The scroll bar position does.
    func testAScrollThatOnlyMovesTheScrollBarCountsAsMoved() async {
        let list = FakeEl(AXNode(role: "ScrollArea", description: "Items"))
        list.frame = DesktopRect(x: -1000, y: 250, width: 800, height: 300)
        list.scrollPosition = 0.0
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [list])
        window.frame = windowFrame
        ax.window = window
        ax.hitTest = { _ in list }
        ax.onScroll = { _ in list.scrollPosition = 0.2 }
        screen.pause = { _ in }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "scrolled down, content moved")
    }

    func testAWheelThatDoesNothingFallsBackToPageDown() async {
        _ = pageThat { offset, name in if name == "pagedown" { offset += 500 } }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Page Down"), result.text)
        XCTAssertEqual(result.how, "scroll + Page Down")
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertEqual(ax.posted.map(\.0.label), ["pagedown"])
        XCTAssertEqual(ax.posted.map(\.1), [4242], "to the same app")
    }

    func testPageDownRepeatsPerPage() async {
        _ = pageThat { offset, name in if name == "pagedown" { offset += 500 } }
        _ = await screen.readTree()
        _ = await run("scroll", ["direction": "down", "amount": 2.0])
        XCTAssertEqual(ax.posted.map(\.0.label), ["pagedown", "pagedown"])
    }

    func testNeitherTheWheelNorPageDownMovingTheViewIsAnError() async {
        _ = pageThat { _, _ in }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("the page did not scroll"), result.text)
        XCTAssertEqual(ax.posted.map(\.0.label), ["pagedown"])
    }

    /// Three tiles under the probe points (25%, 50%, 75% of the page). `hit` picks the tile by height, as the real hit test would.
    private func tiles() -> [FakeEl] {
        let tiles = (0..<3).map { index -> FakeEl in
            let tile = FakeEl(AXNode(role: "Group", title: "Tile \(index)"))
            tile.frame = DesktopRect(x: -1000, y: 250 + Double(index) * 130, width: 800, height: 120)
            return tile
        }
        ax.hitTest = { point in point.y < 400 ? tiles[0] : (point.y < 500 ? tiles[1] : tiles[2]) }
        screen.pause = { _ in }
        return tiles
    }

    /// The hover preview of a video tile: a new title and a larger frame, on the tile under the pointer only.
    private func startPreview(_ tile: FakeEl) {
        tile.node.title = "Preview 0:03"
        tile.frame = DesktopRect(x: tile.frame!.x - 10, y: tile.frame!.y - 10, width: 820, height: 140)
    }

    /// S3: the wheel does nothing, but the tile under the pointer starts a preview. One changed point of three is not movement.
    func testAPreviewUnderThePointerIsNotMovementAndPageDownIsTried() async {
        let tiles = tiles()
        ax.onScroll = { [self] _ in startPreview(tiles[1]) }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("the page did not scroll"), result.text)
        XCTAssertEqual(ax.posted.map(\.0.label), ["pagedown"], "the fallback ran")
        XCTAssertFalse(result.contentMoved)
    }

    func testAPreviewUnderThePointerThenPageDownMovingEverythingIsPageDownWorking() async {
        let tiles = tiles()
        ax.onScroll = { [self] _ in startPreview(tiles[1]) }
        ax.onKey = { _ in for tile in tiles { tile.frame = DesktopRect(x: tile.frame!.x, y: tile.frame!.y - 300, width: tile.frame!.width, height: tile.frame!.height) } }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "scrolled down, content moved (the wheel did nothing, Page Down worked)")
        XCTAssertTrue(result.contentMoved)
    }

    func testAWheelThatMovesTwoOfThreeTilesCountsAsMoved() async {
        let tiles = tiles()
        ax.onScroll = { _ in for tile in tiles.prefix(2) { tile.node.title = "Moved " + (tile.node.title ?? "") } }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertEqual(result.text, "scrolled down, content moved")
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testScrollingUpFallsBackToPageUp() async {
        _ = pageThat { offset, name in if name == "pageup" { offset -= 500 } }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "up"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.posted.map(\.0.label), ["pageup"])
    }

    func testSidewaysScrollWithNoMovementSendsNoKey() async {
        _ = pageThat { _, _ in }
        _ = await screen.readTree()
        for direction in ["left", "right"] {
            let result = await run("scroll", ["direction": direction])
            XCTAssertTrue(result.isError, result.text)
            XCTAssertTrue(result.text.contains("did not move"), result.text)
        }
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testWithNoElementToCompareTheScrollIsTakenAsPosted() async {
        ax.hitTest = { _ in nil }
        screen.pause = { _ in }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testTypingGoesToTheFocusedFieldAndReturnFollowsWhenAsked() async {
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "hello", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.typed, ["hello"])
        XCTAssertEqual(ax.posted.map(\.0.label), ["return"])
    }

    func testTypingIntoAPasswordFocusIsRefused() async {
        ax.focusedEl = secret
        _ = await screen.readTree()
        let result = await run("type_text", ["text": "hunter2"], approved: true)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(ax.typed.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testSetValueWritesTheFieldAndCanSubmit() async throws {
        let target = try id("Title", in: await screen.readTree().text)
        let result = await run("set_value", ["id": target, "text": "Hello", "submit": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.sets.map(\.1), ["Hello"])
        XCTAssertEqual(ax.posted.map(\.0.label), ["return"])
    }

    func testOpeningAnAppAndAnAddress() async {
        let app = await run("open_app", ["name": "safari"])
        XCTAssertEqual(app.text, "opened Safari")
        XCTAssertEqual(launcher.opened, ["safari"])
        let missing = await run("open_app", ["name": "nothing"])
        XCTAssertTrue(missing.isError)
        let url = await run("open_url", ["url": "https://apple.com", "app": "Safari"])
        XCTAssertFalse(url.isError, url.text)
        XCTAssertEqual(opener.opened.first?.0.host, "apple.com")
    }

    func testASpokenDomainOpensWithHttpsThroughTheRealValidation() async throws {
        for (phrase, expected) in [("open apple.com", "https://apple.com"), ("go to github dot com", "https://github.com")] {
            opener.opened = []
            let calls = try XCTUnwrap(DesktopFastPath().parse(phrase), phrase)
            let result = await run(calls[0].name, calls[0].args)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertEqual(opener.opened.first?.0.absoluteString, expected, phrase)
        }
    }

    func testABareDomainFromTheModelOpensWithHttpsAndKeepsTheLimits() async {
        let bare = await run("open_url", ["url": "apple.com:8443/x?q=1"])
        XCTAssertFalse(bare.isError, bare.text)
        XCTAssertEqual(opener.opened.last?.0.absoluteString, "https://apple.com:8443/x?q=1")
        opener.opened = []
        for refused in ["my.1password.com", "pass.proton.me/x", "user:pass@example.com", "user@example.com", "ftp://example.com",
                        "file:///etc/passwd", "javascript:alert(1)", "mailto:a@example.com", "localhost", "apple"] {
            let result = await run("open_url", ["url": refused])
            XCTAssertTrue(result.isError, refused)
        }
        XCTAssertTrue(opener.opened.isEmpty)
    }

    func testAnUnknownToolIsAnError() async {
        let result = await run("explode")
        XCTAssertTrue(result.isError)
    }

    // MARK: Pixels

    /// The current screen picture of the display the window is on: 400 x 300 pixels for a display at the window's frame, so a pixel
    /// is two points.
    private func primePicture() {
        screen.pictureMap = DesktopPictureMap(display: windowFrame, width: 400, height: 300)
    }

    func testAScreenshotWithNothingGivenSaysTheScreenIsAlreadyThere() async {
        let result = await run("screenshot")
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "error: The current screen is already at the end of every message. Use screenshot only with display, window or region.")
    }

    func testClickAtConvertsPicturePixelsToScreenPoints() async {
        _ = await screen.readTree()
        let before = await run("click_at", ["x": 200, "y": 150])
        XCTAssertTrue(before.isError)
        XCTAssertEqual(before.text, "error: " + ServiceDesktopScreen.noPicture, "a screen comes first")
        primePicture()
        let aimed = await screen.target(of: DesktopToolCall(name: "click_at", args: ["x": 200, "y": 150]))
        XCTAssertEqual(aimed.point, DesktopPoint(x: -600, y: 350), "the picture is half the display, and the display starts at its frame")
        let result = await run("click_at", ["x": 200, "y": 150])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .down }.first?.0.point, DesktopPoint(x: -600, y: 350))
    }

    // MARK: AT3, the owner at a point is never ironpet's own overlay

    /// Activity 6536 and 6540: while the label shows, the system hit test answers ironpet at every point of the display. The click at a
    /// pixel of Notes' window must still reach Notes.
    func testAPixelClickReachesTheAppUnderAnIronpetOverlayThatTheHitTestReports() async {
        let own = CaptureApp(bundleId: "dev.ironpet.app", name: "ironpet", pid: 5)
        ax.otherApps = [(own, [])]
        ax.topOwner = { _ in 5 }
        ax.windowRefs = [
            DesktopWindowRef(app: own, title: "", windowID: 700, frame: DesktopRect(x: -1440, y: 0, width: 1440, height: 900), displayID: 1, isFront: false, layer: 1000),
            DesktopWindowRef(app: ax.app, title: "Draft", windowID: 77, frame: windowFrame, displayID: 1, isFront: true, layer: 0)]
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.settle = { _ in }
        deps.ownBundleId = "dev.ironpet.app"
        deps.record = { [unowned self] in records.append($0) }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: launcher)
        _ = await screen.readTree()
        primePicture()
        let result = await run("click_at", ["x": 200, "y": 150])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("does not operate its own windows"), result.text)
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .down }.first?.0.point, DesktopPoint(x: -600, y: 350))
        XCTAssertEqual(ax.mouseEvents.filter { $0.0.phase == .down }.first?.1, 4242, "the click went to Notes")
    }

    func testDraggingByIdsMovesWithTheButtonHeldAndAsksWhenAnEndIsRisky() async throws {
        let tree = await screen.readTree().text
        let from = try id("Save", in: tree), to = try id("Delete", in: tree)
        answer = false
        let declined = await run("drag", ["from_id": from, "to_id": to])
        XCTAssertTrue(declined.declined, "the end says Delete")
        XCTAssertTrue(ax.pointer.events.isEmpty)
        answer = true
        let result = await run("drag", ["from_id": from, "to_id": to])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.pointer.events.map(\.phase).first, .move)
        XCTAssertEqual(ax.pointer.events.filter { $0.phase == .drag }.count, 37)
        XCTAssertEqual(ax.pointer.events.last?.phase, .up)
        XCTAssertEqual(ax.pointer.events.last?.point, DesktopPoint(x: -650, y: 120))
        XCTAssertEqual(ax.pointer.events.filter { $0.phase == .down }.first?.point, DesktopPoint(x: -850, y: 120))
        XCTAssertEqual(ax.pointer.warps, [ax.pointer.home], "the pointer went back")
        XCTAssertTrue(result.text.hasPrefix("drag sent"), result.text)
        XCTAssertFalse(result.text.contains("dragged"))
    }

    // MARK: Drags by pixels

    private func dragByPixels(beforeDrag: () -> Void = {}) async -> DesktopToolResult {
        _ = await screen.readTree()
        primePicture()
        beforeDrag()
        return await run("drag", ["from_x": 50, "from_y": 50, "to_x": 100, "to_y": 150])
    }

    func testADragByPixelsMapsThemAndReportsOnlyThatItWasSent() async {
        let result = await dragByPixels()
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(ax.pointer.events.first?.point, DesktopPoint(x: -900, y: 150), "pixel (50, 50) of a half-size picture of a window at (-1000, 50)")
        XCTAssertEqual(ax.pointer.events.last?.point, DesktopPoint(x: -800, y: 350))
        XCTAssertTrue(result.text.contains("not confirmed"), result.text)
        XCTAssertEqual(ax.pointer.events.last?.phase, .up)
    }

    /// S524: a freehand path goes through every point, in order.
    func testAFreehandPathGoesThroughEveryPointInOrder() async {
        _ = await screen.readTree()
        primePicture()
        let result = await run("drag", ["from_x": 50, "from_y": 50, "to_x": 100, "to_y": 150, "path": [[60, 60], [80, 70], [90, 120]]])
        XCTAssertFalse(result.isError, result.text)
        // A pixel of this picture is two points: (60, 60) is (-880, 170).
        let points = ax.pointer.events.filter { $0.phase == .drag }.map(\.point)
        var from = 0
        for target in [DesktopPoint(x: -880, y: 170), DesktopPoint(x: -840, y: 190), DesktopPoint(x: -820, y: 290), DesktopPoint(x: -800, y: 350)] {
            guard let at = points[from...].firstIndex(of: target) else { return XCTFail("\(target) was not passed in order: \(points)") }
            from = at
        }
        for index in 1..<points.count {
            XCTAssertLessThanOrEqual(hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y), 8, "no jump over 8 points")
        }
    }

    func testAPathOfMoreThan200PointsOrWithAPointOutsideThePictureIsRefused() async {
        _ = await screen.readTree()
        primePicture()
        var many: [[Double]] = []
        for index in 0..<201 { many.append([Double(50 + index % 40), Double(50 + index % 30)]) }
        let tooMany = await run("drag", ["from_x": 50, "from_y": 50, "to_x": 100, "to_y": 150, "path": many])
        XCTAssertTrue(tooMany.isError)
        XCTAssertEqual(tooMany.text, "error: path takes at most 200 points.")
        let outside = await run("drag", ["from_x": 50, "from_y": 50, "to_x": 100, "to_y": 150, "path": [[60, 60], [99_999, 60]]])
        XCTAssertTrue(outside.isError, outside.text)
        XCTAssertTrue(ax.pointer.events.isEmpty, "nothing was posted")
    }

    func testEveryDragLeavesOneLogEntryWithItsFacts() async throws {
        let result = await dragByPixels()
        XCTAssertFalse(result.isError, result.text)
        let entry = try XCTUnwrap(records.last { $0.action == "drag" })
        XCTAssertEqual(entry.outcome, .done)
        let note = entry.note
        XCTAssertTrue(note.contains("start (-900, 150) end (-800, 350)"), note)
        XCTAssertTrue(note.contains("pixels (50, 50) to (100, 150)"), note)
        XCTAssertTrue(note.contains("display 2 frame (-1440, 0) 1440x900 scale 2"), note)
        XCTAssertTrue(note.contains("role under start Button"), note)
        XCTAssertFalse(note.contains("Save"), "the role only, never the element text")
        XCTAssertTrue(note.contains("down 20") && note.contains("up 20"), note)
        XCTAssertTrue(note.contains("outcome done"), note)
    }

    func testAHarmlessChangeUnderThePointerDoesNotRefuseTheDrag() async {
        // A web page renames its element when a tool is chosen, and the window is raised before the button goes down.
        ax.pointer.onPost = { [save] event in if event.phase == .move { save.node.title = "Canvas, ellipse tool" } }
        ax.frontmost = true
        let result = await dragByPixels()
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(ax.pointer.events.contains { $0.phase == .down })
        XCTAssertEqual(ax.activated, ["Notes"], "the window was raised first")
    }

    func testADifferentWindowAtButtonDownRefusesBeforeTheButtonGoesDown() async {
        ax.pointer.onPost = { [unowned self] event in if event.phase == .move { ax.keyWindowTitle = "Other" } }
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down || $0.phase == .up })
        XCTAssertEqual(ax.pointer.warps, [ax.pointer.home])
        XCTAssertEqual(records.last?.outcome, .refused)
        let note = records.last?.note ?? ""
        XCTAssertTrue(note.contains("refused before the button went down") && note.contains("start (-900, 150)") && note.contains("down never"), note)
    }

    func testAnExcludedAppAtTheStartRefusesTheDrag() async {
        privacy.setExcluded(["com.example.notes"])
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertTrue(ax.pointer.events.isEmpty)
    }

    func testAnAppExcludedBetweenPlanningAndButtonDownRefuses() async {
        ax.pointer.onPost = { [unowned self] event in if event.phase == .move { privacy.setExcluded(["com.example.notes"]) } }
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down })
    }

    func testAPasswordFieldAtTheEndAtButtonDownRefusesTheDrag() async {
        ax.pointer.onPost = { [unowned self, secret] event in
            if event.phase == .move { ax.hitTest = { point in point.y > 300 ? secret : self.save } }
        }
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("password"), result.text)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down })
    }

    func testARiskyEndAtButtonDownThatWasNotApprovedRefusesTheDrag() async {
        ax.pointer.onPost = { [unowned self, delete] event in
            if event.phase == .move { ax.hitTest = { point in point.y > 300 ? delete : self.save } }
        }
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down })
        XCTAssertTrue(questions.isEmpty)
    }

    func testAPasswordFieldAtTheStartAtButtonDownRefusesTheDrag() async {
        ax.pointer.onPost = { [unowned self, secret] event in
            if event.phase == .move { ax.hitTest = { point in point.y < 300 ? secret : self.save } }
        }
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down })
    }

    func testAnApprovedDragWhoseEndChangesNameAtButtonDownIsRefused() async {
        // The user approved the end that says Delete. If its text changes before the button goes down, the approval no longer covers it.
        ax.hitTest = { [unowned self, delete] point in point.y > 300 ? delete : self.save }
        ax.pointer.onPost = { [delete] event in if event.phase == .move { delete.node.title = "Delete everything" } }
        let result = await dragByPixels()
        XCTAssertTrue(questions.count == 1, "the user was asked once")
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ax.pointer.events.contains { $0.phase == .down })
    }

    func testAFailureWhileDraggingLetsTheButtonGo() async {
        ax.pointer.failOnEvent = 5
        let result = await dragByPixels()
        XCTAssertTrue(result.isError)
        XCTAssertEqual(ax.pointer.events.last?.phase, .up)
        XCTAssertEqual(ax.pointer.warps, [ax.pointer.home])
    }

    func testPNGSizeReadsTheHeader() {
        XCTAssertEqual(ServiceDesktopScreen.pngSize(png(width: 1600, height: 900))?.width, 1600)
        XCTAssertEqual(ServiceDesktopScreen.pngSize(png(width: 1600, height: 900))?.height, 900)
        XCTAssertNil(ServiceDesktopScreen.pngSize(Data([1, 2, 3])))
    }

    // MARK: The loop on this screen (S2, S3)

    private final class ScriptedModel: DesktopModelProvider, @unchecked Sendable {
        var name = "Scripted"
        var script: [[DesktopToolCall]]
        private var turns = 0
        init(_ script: [[DesktopToolCall]]) { self.script = script }
        func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
                  run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
            var calls = turns < script.count ? script[turns] : []
            turns += 1
            for index in calls.indices { calls[index].id = "c\(turns)-\(index)"; _ = await run(calls[index]) }
            return DesktopTurn(text: "", calls: calls, stopReason: "end_turn", headers: 0, firstCall: 0, total: 0)
        }
    }

    private func agent(model: DesktopModelProvider, answers: [Bool]) -> (DesktopAgent, () -> [String]) {
        var remaining = answers
        var asked: [String] = []
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { model }
        agent.confirm = { question in asked.append(question); return remaining.isEmpty ? false : remaining.removeFirst() }
        return (agent, { asked })
    }

    func testTheLoopAsksOnceBeforePressingDeleteAndThenPressesIt() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let model = ScriptedModel([[DesktopToolCall(name: "press", args: ["id": target])], [DesktopToolCall(name: "done", args: ["summary": "Deleted."])]])
        let (agent, asked) = agent(model: model, answers: [true])
        let result = await agent.run(transcript: "delete the draft", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(asked(), ["Press \"Delete\"?"], "one question, not one from the loop and one from the service")
        XCTAssertEqual(ax.performed.map(\.1), ["Delete"])
    }

    func testTheLoopNeverPressesDeleteAfterANo() async throws {
        let target = try id("Delete", in: await screen.readTree().text)
        let model = ScriptedModel([[DesktopToolCall(name: "press", args: ["id": target])], [DesktopToolCall(name: "done", args: ["summary": "x"])]])
        let (agent, asked) = agent(model: model, answers: [false])
        let result = await agent.run(transcript: "delete the draft", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .declined)
        XCTAssertEqual(asked().count, 1)
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertEqual(records.last?.outcome, nil, "nothing reached the service")
    }

    func testAFastPathScrollThroughTheRealScreenNeedsNoModel() async {
        ax.hitTest = { _ in nil }
        screen.pause = { _ in }
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { XCTFail("no model"); return nil }
        var table = ""
        agent.writeLog = { table = $0 }
        let result = await agent.run(transcript: "scroll down", timing: DesktopTiming())
        // S5: no element under any probe point and no picture, so nothing confirms the scroll and it is not reported as done.
        XCTAssertEqual(result.kind, .failed, result.summary)
        XCTAssertEqual(result.summary, "the page did not move.")
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertTrue(table.contains("action scroll"), table)
    }

    func testAFastPathScrollThatMovesNothingDoesNotSayDone() async {
        _ = pageThat { _, _ in }
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { XCTFail("no model"); return nil }
        let result = await agent.run(transcript: "scroll down", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, "The page did not scroll.")
    }

    // MARK: S128 the flame follows the pointer

    func testADragTellsTheFlameEveryStepBeforeItIsPostedAndNotTheMoveBack() async throws {
        let tree = await screen.readTree().text
        let result = await run("drag", ["from_id": try id("Save", in: tree), "to_id": try id("Delete", in: tree)])
        XCTAssertFalse(result.isError, result.text)
        let plan = DesktopMouse.dragPlan(from: DesktopPoint(x: -850, y: 120), to: DesktopPoint(x: -650, y: 120))
        XCTAssertEqual(moved.map(\.point), plan.map(\.event.point), "one call per step, in order")
        XCTAssertEqual(moved.map(\.events), Array(0..<plan.count), "each call came before its event was posted, so before the button went down")
        XCTAssertEqual(ax.pointer.warps, [ax.pointer.home], "the pointer went back")
        XCTAssertFalse(moved.contains { $0.point == ax.pointer.home }, "the move back is not a flame point")
    }

    func testAScrollTellsTheFlameTheTargetBeforeTheWheelTurns() async {
        ax.hitTest = { _ in nil }
        _ = await screen.readTree()
        let result = await run("scroll", ["direction": "down", "amount": 1.0])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(moved.map(\.point), [DesktopPoint(x: -600, y: 450)], "the centre of the largest scroll area")
        XCTAssertEqual(moved.first?.events, 0, "told before the first pointer event")
    }
}
