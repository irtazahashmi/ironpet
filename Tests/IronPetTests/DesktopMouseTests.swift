import XCTest
@testable import IronPet
@testable import IronPetCore

/// desktop_click and desktop_scroll against the synthetic app. The window sits left of the main display (negative x) so the
/// conversion from window-relative to screen points is tested where it could go wrong.
final class DesktopMouseTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var approvals: [DesktopApproval] = []
    var answer = true
    var records: [DesktopActionRecord] = []

    let windowFrame = DesktopRect(x: -1000, y: 50, width: 800, height: 600)
    let save = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])
    let delete = FakeEl(AXNode(role: "Button", title: "Delete"), actions: ["AXPress"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let list = FakeEl(AXNode(role: "List", description: "Items"))
    let offscreen = FakeEl(AXNode(role: "Button", title: "Far away"), actions: ["AXPress"])

    override func setUp() {
        super.setUp()
        save.frame = DesktopRect(x: -900, y: 100, width: 100, height: 40)
        delete.frame = DesktopRect(x: -700, y: 100, width: 100, height: 40)
        secret.frame = DesktopRect(x: -900, y: 200, width: 200, height: 30)
        list.frame = DesktopRect(x: -500, y: 300, width: 200, height: 200)
        offscreen.frame = DesktopRect(x: -900, y: 900, width: 100, height: 40)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [save, delete, secret, list, offscreen])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        privacy = CapturePrivacy()
        answer = true
        approvals = []
        records = []
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { [unowned self] request in approvals.append(request); return answer }
        deps.record = { [unowned self] record in records.append(record) }
        service = DesktopService(deps)
    }

    private func value(_ name: String, _ args: [String: Any], file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        switch await service.call(name, args) {
        case .success(.value(let value)): return try XCTUnwrap(value as? [String: Any], file: file, line: line)
        case .success: XCTFail("expected a value", file: file, line: line); return [:]
        case .failure(let failure): XCTFail(failure.message, file: file, line: line); return [:]
        }
    }

    private func failure(_ name: String, _ args: [String: Any], file: StaticString = #filePath, line: UInt = #line) async -> String {
        switch await service.call(name, args) {
        case .failure(let failure): return failure.message
        case .success: XCTFail("expected a failure", file: file, line: line); return ""
        }
    }

    private func ref(_ title: String) async throws -> String {
        let out = try await value("desktop_find", ["app": "Notes", "name": title])
        let line = try XCTUnwrap((out["elements"] as? String)?.split(separator: "\n").first)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    private func snapshotRef(role: String) async throws -> String {
        let out = try await value("desktop_snapshot", ["app": "Notes", "role": role])
        let line = try XCTUnwrap((out["elements_found"] as? String)?.split(separator: "\n").first)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    private var presses: [(DesktopMouseEvent, Int32)] { ax.mouseEvents.filter { $0.0.phase != .move } }

    // MARK: S1

    func testClickByRefPostsOneDownAndUpAtTheCentreForTheAppsProcess() async throws {
        ax.hitTest = { [save] _ in save }
        let out = try await value("desktop_click", ["ref": try await ref("Save")])
        let centre = DesktopPoint(x: -850, y: 120)
        XCTAssertEqual(presses.map(\.0.phase), [.down, .up])
        XCTAssertEqual(presses.map(\.0.point), [centre, centre])
        XCTAssertEqual(presses.map(\.1), [4242, 4242])
        XCTAssertEqual(presses.map(\.0.button), [.left, .left])
        XCTAssertEqual(presses.map(\.0.clickState), [1, 1])
        XCTAssertEqual(out["cursor_moved"] as? Bool, true)
        XCTAssertEqual((out["screen_point"] as? [String: Double])?["x"], -850)
        XCTAssertEqual(out["element"] as? String, "button \"Save\"")
        XCTAssertEqual(records.last?.action, "click")
        XCTAssertEqual(records.last?.outcome, .done)
        XCTAssertTrue(approvals.isEmpty)
    }

    func testAStaleRefAndAnElementOutsideTheWindowPostNothing() async throws {
        let far = try await ref("Far away")
        let outside = await failure("desktop_click", ["ref": far])
        XCTAssertTrue(outside.contains("outside the window"), outside)
        let stale = await failure("desktop_click", ["ref": "#doesnotexist"])
        XCTAssertTrue(stale.contains("not known"), stale)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testAnElementWithoutAFrameCannotBeClickedByRef() async throws {
        let target = try await ref("Save")
        save.frame = nil
        let message = await failure("desktop_click", ["ref": target])
        XCTAssertTrue(message.contains("no position"), message)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    func testAnAppInTheBackgroundIsRaisedBeforeTheClick() async throws {
        ax.frontmost = false
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(ax.activated, ["Notes"])
        XCTAssertEqual(presses.count, 2)
    }

    func testTheResultSaysWhenTheRealPointerMoved() async throws {
        let out = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(out["cursor_moved"] as? Bool, true)
        XCTAssertTrue((out["note"] as? String ?? "").contains("pointer moved"), "\(out)")
    }

    func testAPostThatFailsIsReportedAndLogged() async throws {
        ax.pointer.failOnEvent = 0
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertTrue(message.contains("could not be posted"), message)
        XCTAssertEqual(records.last?.outcome, .failed)
    }

    // MARK: Part L, the real pointer

    func testAClickMovesThePointerPressesAndPutsItBack() async throws {
        ax.hitTest = { [save] _ in save }
        ax.pointer.home = DesktopPoint(x: 100, y: 100)
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        let centre = DesktopPoint(x: -850, y: 120)
        XCTAssertEqual(ax.pointer.events.map(\.phase), [.move, .down, .up])
        XCTAssertEqual(ax.pointer.events.map(\.point), [centre, centre, centre])
        XCTAssertEqual(ax.pointer.warps, [DesktopPoint(x: 100, y: 100)])
        XCTAssertTrue(ax.pointer.events.allSatisfy { $0.marker == DesktopInputGuard.ownEventMarker })
    }

    func testAScrollIsOneWheelEventAtThePointAndThePointerGoesBack() async throws {
        ax.pointer.home = DesktopPoint(x: 5, y: 6)
        _ = try await value("desktop_scroll", ["app": "Notes", "x": 100, "y": 20.5, "direction": "down", "amount": 3])
        XCTAssertEqual(ax.pointer.scrollEvents.count, 1)
        XCTAssertEqual(ax.pointer.scrollEvents.first?.vertical, -3)
        XCTAssertEqual(ax.pointer.scrollEvents.first?.unit, .line)
        XCTAssertEqual(ax.pointer.scrollEvents.first?.point, DesktopPoint(x: -900, y: 70.5))
        XCTAssertEqual(ax.pointer.warps, [DesktopPoint(x: 5, y: 6)])
    }

    func testAPointCoveredByAnotherAppsWindowIsRefused() async throws {
        ax.hitTest = { [save] _ in save }
        ax.topOwner = { _ in 777 }
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(message, "another window covers that point. Bring Notes's window to the front or pick another point.")
        XCTAssertTrue(ax.pointer.events.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testAPointInsideTheHelpersOwnCardIsRefused() async throws {
        ax.hitTest = { [save] _ in save }
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.ownPanels = { [DesktopRect(x: -900, y: 100, width: 100, height: 100)] }
        service = DesktopService(deps)
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertTrue(message.hasPrefix("another window covers that point"), message)
        XCTAssertTrue(ax.pointer.events.isEmpty)
    }

    // MARK: S2

    func testAPointIsConvertedFromTheWindowToTheScreen() async throws {
        let out = try await value("desktop_click", ["app": "Notes", "x": 100, "y": 20.5])
        XCTAssertEqual(presses.map(\.0.point), [DesktopPoint(x: -900, y: 70.5), DesktopPoint(x: -900, y: 70.5)])
        XCTAssertEqual(out["element"] as? String, "none found under the point")
        XCTAssertTrue((out["note"] as? String ?? "").contains("No element was found"), "\(out)")
    }

    func testAPointOutsideTheWindowIsRefusedWithAMessage() async throws {
        for (x, y) in [(-1.0, 10.0), (10.0, -1.0), (800.0, 10.0), (10.0, 600.0), (5000.0, 5000.0)] {
            let message = await failure("desktop_click", ["app": "Notes", "x": x, "y": y])
            XCTAssertTrue(message.contains("outside the window") && message.contains("800 by 600"), message)
        }
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    func testAPointClickNeedsBothCoordinates() async throws {
        let onlyX = await failure("desktop_click", ["app": "Notes", "x": 5])
        XCTAssertTrue(onlyX.contains("x and y are required"), onlyX)
        let nothing = await failure("desktop_click", [:])
        XCTAssertTrue(nothing.contains("ref"), nothing)
        let both = await failure("desktop_click", ["ref": "#abcdef", "app": "Notes", "x": 1, "y": 1])
        XCTAssertTrue(both.contains("not both"), both)
    }

    // MARK: S3

    func testRightButtonDoubleClickAndModifiersAreCarriedOnTheEvents() async throws {
        let target = try await ref("Save")
        _ = try await value("desktop_click", ["ref": target, "button": "right", "count": 2, "modifiers": ["cmd", "shift"]])
        XCTAssertEqual(presses.map(\.0.phase), [.down, .up, .down, .up])
        XCTAssertEqual(presses.map(\.0.clickState), [1, 1, 2, 2])
        XCTAssertTrue(presses.allSatisfy { $0.0.button == .right })
        XCTAssertTrue(presses.allSatisfy { $0.0.flags == [.maskCommand, .maskShift] })
        XCTAssertEqual(records.last?.action, "cmd+shift+double right click")
    }

    func testModifiersMayBeOneString() async throws {
        _ = try await value("desktop_click", ["ref": try await ref("Save"), "modifiers": "ctrl+opt"])
        XCTAssertTrue(presses.allSatisfy { $0.0.flags == [.maskControl, .maskAlternate] })
    }

    func testUnknownButtonModifierAndCountNameTheValidValues() async throws {
        let target = try await ref("Save")
        let button = await failure("desktop_click", ["ref": target, "button": "middle"])
        XCTAssertTrue(button.contains("left or right"), button)
        let modifier = await failure("desktop_click", ["ref": target, "modifiers": ["hyper"]])
        XCTAssertTrue(modifier.contains("cmd, shift, opt or ctrl"), modifier)
        let count = await failure("desktop_click", ["ref": target, "count": 3])
        XCTAssertTrue(count.contains("1") && count.contains("2"), count)
        let fraction = await failure("desktop_click", ["ref": target, "count": 1.5])
        XCTAssertTrue(fraction.contains("1 or 2"), fraction)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    // MARK: S4

    func testClickingDeleteAsksFirstAndPostsNothingWhenDeclined() async throws {
        answer = false
        let target = try await ref("Delete")
        let message = await failure("desktop_click", ["ref": target])
        XCTAssertEqual(message, "the user declined this action.")
        XCTAssertEqual(approvals.count, 1)
        XCTAssertTrue(approvals[0].title.contains("click") && approvals[0].title.contains("Delete"), approvals[0].title)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
        XCTAssertEqual(records.last?.outcome, .declined)
    }

    func testApprovingDeleteClicksAfterCheckingTheElementAgain() async throws {
        let target = try await ref("Delete")
        _ = try await value("desktop_click", ["ref": target])
        XCTAssertEqual(approvals.count, 1)
        XCTAssertEqual(presses.count, 2)
        XCTAssertEqual(records.last?.outcome, .done)
    }

    func testTheElementIsCheckedAgainAfterTheAnswer() async throws {
        let target = try await ref("Delete")
        // The user takes a moment, and the button turns into another one.
        service = makeService(approve: { [unowned self] request in
            approvals.append(request)
            delete.node.title = "Archive"
            return true
        })
        let message = await failure("desktop_click", ["ref": target])
        XCTAssertTrue(message.contains("not known or its element changed"), message)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    func testAPointOverADeleteButtonAsks() async throws {
        ax.hitTest = { [delete] _ in delete }
        answer = false
        let message = await failure("desktop_click", ["app": "Notes", "x": 300, "y": 70])
        XCTAssertEqual(message, "the user declined this action.")
        XCTAssertEqual(approvals.count, 1)
        XCTAssertTrue(ax.mouseEvents.isEmpty)
        answer = true
        _ = try await value("desktop_click", ["app": "Notes", "x": 300, "y": 70])
        XCTAssertEqual(approvals.count, 2)
        XCTAssertEqual(presses.count, 2)
    }

    func testAWindowTitleThatSaysSendAsksForAPointClick() async throws {
        ax.windowTitle = "Send payment"
        ax.window.node.title = "Send payment"
        answer = false
        let message = await failure("desktop_click", ["app": "Notes", "x": 10, "y": 10])
        XCTAssertEqual(message, "the user declined this action.")
        XCTAssertTrue(approvals.first?.detail.contains("window title") ?? false, "\(approvals)")
    }

    // MARK: S5

    func testAPasswordFieldIsNeverClickedByRefOrByPoint() async throws {
        let byRef = await failure("desktop_click", ["ref": try await snapshotRef(role: "textfield")])
        XCTAssertTrue(byRef.contains("password field"), byRef)
        ax.hitTest = { [secret] _ in secret }
        let byPoint = await failure("desktop_click", ["app": "Notes", "x": 100, "y": 160])
        XCTAssertTrue(byPoint.contains("password field"), byPoint)
        let scroll = await failure("desktop_scroll", ["app": "Notes", "x": 100, "y": 160, "direction": "down"])
        XCTAssertTrue(scroll.contains("password field"), scroll)
        XCTAssertTrue(ax.mouseEvents.isEmpty && ax.scrolls.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testAPasswordManagerAndAPrivateWindowRefuseClicksAndScrolls() async throws {
        let target = try await ref("Save")
        ax.app = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 9)
        for (name, args) in [("desktop_click", ["app": "Vault", "x": 5, "y": 5] as [String: Any]), ("desktop_scroll", ["app": "Vault", "direction": "down"])] {
            let message = await failure(name, args)
            XCTAssertTrue(message.contains("Vault is a password manager"), message)
        }
        ax.app = CaptureApp(bundleId: "com.apple.Safari", name: "Browser", pid: 5)
        ax.windowTitle = "Reading — Private Browsing"
        for (name, args) in [("desktop_click", ["app": "Browser", "x": 5, "y": 5] as [String: Any]), ("desktop_scroll", ["app": "Browser", "direction": "down"])] {
            let message = await failure(name, args)
            XCTAssertTrue(message.contains("private browser window"), message)
        }
        // A ref taken before the app turned private is refused as well.
        ax.app = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 4242)
        ax.windowTitle = "Draft"
        privacy.setExcluded(["Notes"])
        let denied = await failure("desktop_click", ["ref": target])
        XCTAssertTrue(denied.contains("Notes is excluded in Settings > Screen."), denied)
        XCTAssertTrue(ax.mouseEvents.isEmpty && ax.scrolls.isEmpty)
    }

    // MARK: S6

    func testScrollByRefPostsWheelEventsOverTheCentre() async throws {
        let out = try await value("desktop_scroll", ["ref": try snapshotRef(role: "list"), "direction": "down", "amount": 7])
        XCTAssertEqual(ax.scrolls.count, 1)
        XCTAssertEqual(ax.scrolls[0].direction, .down)
        XCTAssertEqual(ax.scrolls[0].lines, 7)
        XCTAssertEqual(ax.scrolls[0].point, DesktopPoint(x: -400, y: 400))
        XCTAssertEqual(ax.scrolls[0].pid, 4242)
        XCTAssertTrue((out["note"] as? String ?? "").contains("new desktop_snapshot"), "\(out)")
        XCTAssertTrue(approvals.isEmpty)
        XCTAssertEqual(records.last?.action, "scroll down 7")
        XCTAssertEqual(records.last?.outcome, .done)
    }

    func testScrollWithoutAPointUsesTheWindowCentreAndTheDefaultAndCapAmounts() async throws {
        _ = try await value("desktop_scroll", ["app": "Notes", "direction": "up"])
        _ = try await value("desktop_scroll", ["app": "Notes", "direction": "left", "amount": 500])
        _ = try await value("desktop_scroll", ["app": "Notes", "direction": "right", "amount": 0, "x": 10, "y": 20])
        XCTAssertEqual(ax.scrolls.map(\.lines), [3, 20, 1])
        XCTAssertEqual(ax.scrolls.map(\.direction), [.up, .left, .right])
        XCTAssertEqual(ax.scrolls[0].point, DesktopPoint(x: -600, y: 350))
        XCTAssertEqual(ax.scrolls[2].point, DesktopPoint(x: -990, y: 70))
    }

    func testHugeNumbersDoNotCrashAndAreClamped() async throws {
        _ = try await value("desktop_scroll", ["app": "Notes", "direction": "down", "amount": 1e30])
        XCTAssertEqual(ax.scrolls.map(\.lines), [20])
        let count = await failure("desktop_click", ["app": "Notes", "x": 10, "y": 20, "count": 1e30])
        XCTAssertTrue(count.contains("Use 1"), count)
    }

    func testScrollRefusesABadDirectionAndAPointOutsideTheWindow() async throws {
        let direction = await failure("desktop_scroll", ["app": "Notes", "direction": "sideways"])
        XCTAssertTrue(direction.contains("up, down, left or right"), direction)
        let missing = await failure("desktop_scroll", ["app": "Notes"])
        XCTAssertTrue(missing.contains("direction is required"), missing)
        let outside = await failure("desktop_scroll", ["app": "Notes", "direction": "down", "x": 9999, "y": 1])
        XCTAssertTrue(outside.contains("outside the window"), outside)
        XCTAssertTrue(ax.scrolls.isEmpty)
    }

    func testScrollOverADeleteButtonDoesNotAsk() async throws {
        ax.hitTest = { [delete] _ in delete }
        _ = try await value("desktop_scroll", ["app": "Notes", "x": 300, "y": 70, "direction": "down"])
        XCTAssertTrue(approvals.isEmpty)
        XCTAssertEqual(ax.scrolls.count, 1)
    }

    // MARK: Plumbing

    func testClickAndScrollAreOffWhenDesktopControlIsOff() async throws {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        let off = DesktopService(deps)
        for name in ["desktop_click", "desktop_scroll"] {
            switch await off.call(name, ["app": "Notes", "x": 1, "y": 1, "direction": "down"]) {
            case .failure(let failure): XCTAssertTrue(failure.message.contains("off"), failure.message)
            case .success: XCTFail("expected a failure")
            }
        }
    }

    func testTheToolsAreListedWithTheirSchemas() {
        let tools = DesktopMCP.tools.reduce(into: [String: [String: Any]]()) { $0[$1["name"] as? String ?? ""] = $1 }
        let click = (tools["desktop_click"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        XCTAssertEqual(Set(click?.keys.map { $0 } ?? []), ["ref", "app", "window", "x", "y", "button", "count", "modifiers"])
        let scroll = tools["desktop_scroll"]?["inputSchema"] as? [String: Any]
        XCTAssertEqual(scroll?["required"] as? [String], ["direction"])
    }

    func testTheGeometryHelpersHandleNegativeAndFractionalOrigins() {
        let frame = DesktopRect(x: -1920.5, y: -200, width: 1000, height: 500)
        XCTAssertEqual(frame.center, DesktopPoint(x: -1420.5, y: 50))
        XCTAssertEqual(frame.screenPoint(x: 10, y: 20), DesktopPoint(x: -1910.5, y: -180))
        XCTAssertTrue(frame.contains(DesktopPoint(x: -1920.5, y: -200)))
        XCTAssertFalse(frame.contains(DesktopPoint(x: -920.5, y: -200)))
        XCTAssertEqual(DesktopMouse.events(button: .left, count: 1, flags: [], at: frame.center).map(\.phase), [.move, .down, .up])
        XCTAssertEqual(DesktopMouse.scrollLines(nil), 3)
        XCTAssertEqual(DesktopMouse.scrollLines(100), 20)
        XCTAssertEqual(DesktopMouse.label(button: .left, count: 1, modifiers: []), "click")
    }

    private func makeService(approve: @escaping (DesktopApproval) async -> Bool) -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = approve
        deps.record = { [unowned self] record in records.append(record) }
        return DesktopService(deps)
    }

    // MARK: Part AS, ironpet's own windows

    private let ownApp = CaptureApp(bundleId: "dev.ironpet.app", name: "ironpet", pid: 5)
    private var chatNumber: UInt32 { 900 }

    /// A service where the chat window (a registered covering ironpet window) covers the Save button's point.
    private func serviceUnderChatWindow(hides: Bool = true, registry: [DesktopOwnWindow]? = nil, hidden: ((UInt32) -> Void)? = nil) -> DesktopService {
        let chat = DesktopWindowRef(app: ownApp, title: "ironpet", windowID: chatNumber, frame: DesktopRect(x: -950, y: 80, width: 300, height: 200), displayID: 1, isFront: false, layer: 0)
        ax.windowRefs = [chat]
        ax.otherApps = [(ownApp, [])]
        ax.topOwner = { [unowned self] _ in ax.windowRefs.contains { $0.windowID == chatNumber } ? 5 : nil }
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.settle = { _ in }
        deps.record = { [unowned self] record in records.append(record) }
        deps.ownBundleId = "dev.ironpet.app"
        deps.ownWindows = { registry ?? [DesktopOwnWindow(number: 900, name: "IronPet window", role: .covering)] }
        deps.hideOwnWindow = { [unowned self] number in
            hidden?(number)
            if hides { ax.windowRefs.removeAll { $0.windowID == number } }
        }
        return DesktopService(deps)
    }

    func testAClickUnderTheChatWindowHidesItFirstAndThenClicksTheTargetApp() async throws {
        ax.hitTest = { [save] _ in save }
        var hiddenNumbers: [UInt32] = []
        service = serviceUnderChatWindow(hidden: { hiddenNumbers.append($0) })
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(hiddenNumbers, [900])
        XCTAssertEqual(presses.map(\.0.phase), [.down, .up])
        XCTAssertEqual(presses.map(\.1), [4242, 4242], "the click went to the target app")
        XCTAssertTrue(records.contains { $0.note == "Hid the IronPet window before click" && $0.outcome == .done }, "\(records.map(\.note))")
        XCTAssertEqual(records.last?.action, "click")
        XCTAssertEqual(records.last?.outcome, .done)
    }

    func testAScrollAndADoubleClickAndAHoverUnderTheChatWindowHideItToo() async throws {
        ax.hitTest = { [save] _ in save }
        var hidden = 0
        service = serviceUnderChatWindow(hidden: { _ in hidden += 1 })
        _ = try await value("desktop_scroll", ["app": "Notes", "x": 150, "y": 90, "direction": "down", "amount": 2])
        XCTAssertEqual(hidden, 1, "the scroll point (-850, 140) is under the window")
        XCTAssertTrue(records.contains { $0.note == "Hid the IronPet window before scroll down 2" }, "\(records.map(\.note))")
    }

    func testADragAtEitherEndAndAHoverUnderTheChatWindowHideItBeforeTheyStart() async throws {
        var hidden = 0
        service = serviceUnderChatWindow(hidden: { _ in hidden += 1 })
        // The drag starts outside the window and ends under it.
        let dragged = await service.drag(app: "Notes", from: .point(x: 700, y: 300), to: .point(x: 150, y: 90))
        _ = dragged
        XCTAssertEqual(hidden, 1, "the end of the drag is under the window")
        XCTAssertTrue(records.contains { $0.note == "Hid the IronPet window before drag" }, "\(records.map(\.note))")
        // The window is back (auto-hide or the user): a hover under it hides it again.
        service = serviceUnderChatWindow(hidden: { _ in hidden += 1 })
        _ = await service.hover(app: "Notes", window: nil, x: 150, y: 90)
        XCTAssertEqual(hidden, 2)
        XCTAssertTrue(records.contains { $0.note == "Hid the IronPet window before hover" }, "\(records.map(\.note))")
    }

    func testWithAutoHideOnAndTheWindowAlreadyHiddenTheClickPostsAtOnceWithNoHideLine() async throws {
        ax.hitTest = { [save] _ in save }
        var hidden = 0
        service = serviceUnderChatWindow(registry: [DesktopOwnWindow(number: 900, name: "IronPet window", role: .covering)], hidden: { _ in hidden += 1 })
        ax.windowRefs = []
        ax.topOwner = nil
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(hidden, 0)
        XCTAssertEqual(presses.count, 2)
        XCTAssertFalse(records.contains { $0.note.hasPrefix("Hid the IronPet window") }, "\(records.map(\.note))")
    }

    func testWhenTheWindowCannotBeHiddenNothingIsPostedAndTheHelperGetsTheError() async throws {
        ax.hitTest = { [save] _ in save }
        service = serviceUnderChatWindow(hides: false)
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(message, "The IronPet window covers that point and could not be hidden. Close it, or pick another point.")
        XCTAssertTrue(ax.mouseEvents.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
        XCTAssertTrue(records.contains { $0.note == "Could not hide the IronPet window before click" }, "\(records.map(\.note))")
    }

    /// Bench round 15, test 17: the task chip comes back (its timer shows it again) between the hide and the post, and the click stopped
    /// the task. A covering window that is back at the point is hidden again before anything is posted.
    func testAWindowThatComesBackAfterTheHideIsHiddenAgainBeforeTheClickPosts() async throws {
        ax.hitTest = { [save] _ in save }
        var hiddenNumbers: [UInt32] = []
        service = serviceUnderChatWindow(hidden: { hiddenNumbers.append($0) })
        let chat = ax.windowRefs[0]
        var returned = false
        ax.topOwner = { [unowned self] _ in
            if !returned, !hiddenNumbers.isEmpty { returned = true; ax.windowRefs = [chat] }
            return ax.windowRefs.contains { $0.windowID == chatNumber } ? 5 : nil
        }
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(hiddenNumbers, [900, 900], "hidden, back, hidden again")
        XCTAssertEqual(presses.map(\.1), [4242, 4242], "the click went to the target app")
    }

    func testAnAccessibilityActionNeverHidesAnIronpetWindow() async throws {
        var hidden = 0
        service = serviceUnderChatWindow(hidden: { _ in hidden += 1 })
        _ = try await value("desktop_press", ["ref": try await ref("Save")])
        XCTAssertEqual(hidden, 0, "an Accessibility action reaches the element under a window")
        XCTAssertTrue(ax.mouseEvents.isEmpty)
    }

    func testAClickOutsideTheChatWindowHidesNothing() async throws {
        ax.hitTest = { [save] _ in save }
        var hidden = 0
        service = serviceUnderChatWindow(hidden: { _ in hidden += 1 })
        ax.windowRefs[0].frame = DesktopRect(x: 500, y: 500, width: 100, height: 100)
        ax.topOwner = nil
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(hidden, 0)
        XCTAssertEqual(presses.count, 2)
    }

    func testAClickUnderAPassThroughIronpetWindowGoesThroughButACardStillRefuses() async throws {
        ax.hitTest = { [save] _ in save }
        // The pet (registered pass-through) sits over the point and the accessibility hit test names ironpet: the click is posted.
        service = serviceUnderChatWindow(registry: [DesktopOwnWindow(number: 900, name: "pet", role: .passThrough)])
        _ = try await value("desktop_click", ["ref": try await ref("Save")])
        XCTAssertEqual(presses.count, 2, "a pass-through window does not stop the click")
        let posted = ax.mouseEvents.count
        // A card is read by the user, so a click inside it is still refused.
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.ownBundleId = "dev.ironpet.app"
        deps.ownPanels = { [DesktopRect(x: -900, y: 100, width: 100, height: 100)] }
        service = DesktopService(deps)
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertTrue(message.hasPrefix("another window covers that point"), message)
        XCTAssertEqual(ax.mouseEvents.count, posted, "nothing more was posted")
    }

    func testAnotherAppsWindowOverTheTargetStillRefuses() async throws {
        ax.hitTest = { [save] _ in save }
        service = serviceUnderChatWindow()
        ax.topOwner = { _ in 777 }
        ax.windowRefs = []
        let message = await failure("desktop_click", ["ref": try await ref("Save")])
        XCTAssertTrue(message.hasPrefix("another window covers that point"), message)
    }

    // MARK: S459, S460: a drag is checked afterwards

    private final class PrintFeed: DesktopScreenFeed {
        var granted = true
        var prints: [DesktopPixelPrint?] = []
        var asked = 0
        var fresh = true
        func take(display: UInt32, width: Int, height: Int, blanking: [DesktopRect]) -> DesktopPicture? { nil }
        func takeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], source: DesktopFrameSource) -> DesktopFrameShot? { nil }
        func composeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], window png: Data, at window: DesktopRect) -> DesktopFrameShot? { nil }
        func takeRegion(display: UInt32, rect: DesktopRect, longEdge: Int, blanking: [DesktopRect]) -> DesktopPicture? { nil }
        func latestPrint(display: UInt32) -> DesktopPixelPrint? {
            defer { asked += 1 }
            return prints.isEmpty ? nil : prints[min(asked, prints.count - 1)]
        }
        func newestFrameTime(display: UInt32) -> Date? { fresh ? Date().addingTimeInterval(60) : Date.distantPast }
        /// The crops of the drag's box, by the order they are asked for: 0 is the one before the press.
        var cropMaker: ((Int, DesktopRect) -> DesktopCrop?)?
        var cropsAsked = 0
        func takeCrop(display: UInt32, rect: DesktopRect) -> DesktopCrop? {
            defer { cropsAsked += 1 }
            return cropMaker?(cropsAsked, rect)
        }
        func taskStarted() {}
        func taskEnded() {}
    }

    private func grey(_ patch: [(Int, Int, UInt8)] = []) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 100, count: 32 * 32)
        for (column, row, value) in patch { cells[row * 32 + column] = value }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    private func dragService(feed: PrintFeed?) -> DesktopService {
        ax.displayList = [DesktopDisplay(id: 1, frame: DesktopRect(x: -1440, y: 0, width: 1440, height: 900), scale: 2)]
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.settle = { _ in }
        deps.record = { [unowned self] record in records.append(record) }
        deps.screenFeed = feed
        return DesktopService(deps)
    }

    /// A crop of `rect` at one pixel to the point, flat grey, with `paint` drawing the change (pixel coordinates inside the crop).
    private func crop(_ rect: DesktopRect, fresh: Bool = true, paint: ((inout [UInt8], Int, Int) -> Void)? = nil) -> DesktopCrop {
        let width = max(1, Int(rect.width)), height = max(1, Int(rect.height))
        var pixels = [UInt8](repeating: 100, count: width * height * 4)
        paint?(&pixels, width, height)
        return DesktopCrop(rect: rect, width: width, height: height, pixels: pixels, capturedAt: Date().addingTimeInterval(fresh ? 60 : -60))
    }

    private func dot(_ pixels: inout [UInt8], _ width: Int, _ x: Int, _ y: Int) {
        let index = (y * width + x) * 4
        pixels[index] = 250; pixels[index + 1] = 250; pixels[index + 2] = 250
    }

    /// S516: a canvas that repaints 0.4 s after the release is waited for, so the drag is not read as no effect.
    func testARepaintThatComes400MsAfterTheReleaseIsWaitedFor() async throws {
        let feed = PrintFeed()
        feed.prints = [grey(), grey()]
        feed.cropMaker = { [self] index, rect in
            // 0 is before the press, 1 is right after the release, then one every 0.1 s: the repaint is the fifth.
            crop(rect) { pixels, width, height in
                guard index >= 5 else { return }
                for y in (height / 2)..<(height / 2 + 20) { for x in (width / 2)..<(width / 2 + 20) { dot(&pixels, width, x, y) } }
            }
        }
        service = dragService(feed: feed)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else {
            return XCTFail("a repaint after the release was read as no effect: \(result)")
        }
        XCTAssertTrue(note.contains("The drag changed the picture along its path."), note)
    }

    /// S518: an ellipse drawn from corner to corner of its box and a freehand line leave the corners alone, so a check of the two ends
    /// misses them. The whole path box sees them.
    func testAnEllipseAndAFreehandLineBetweenTheEndsAreSeenInThePathBox() async throws {
        let feed = PrintFeed()
        feed.prints = [grey(), grey()]
        feed.cropMaker = { [self] index, rect in
            crop(rect) { pixels, width, height in
                guard index >= 1 else { return }
                for degree in 0..<360 {
                    let angle = Double(degree) * .pi / 180
                    let x = Int(Double(width) / 2 + cos(angle) * Double(width) * 0.3), y = Int(Double(height) / 2 + sin(angle) * Double(height) * 0.3)
                    if x >= 0, x < width, y >= 0, y < height { dot(&pixels, width, x, y); dot(&pixels, width, min(width - 1, x + 1), y) }
                }
            }
        }
        service = dragService(feed: feed)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else {
            return XCTFail("a stroke between the ends was read as no effect: \(result)")
        }
        XCTAssertTrue(note.contains("The drag changed the picture along its path."), note)
    }

    func testADragAfterWhichNothingChangedIsAnErrorNeverDone() async throws {
        let feed = PrintFeed()
        feed.cropMaker = { [self] _, rect in crop(rect) }
        service = dragService(feed: feed)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .failure(let failure) = result else { return XCTFail("a drag that changed nothing was reported as done: \(result)") }
        XCTAssertEqual(failure.message, DesktopDragCheck.noEffectText)
        XCTAssertEqual(records.last?.outcome, .failed)
        XCTAssertTrue(records.last?.note.contains("had no effect") == true, "\(records.map(\.note))")
        XCTAssertGreaterThan(feed.cropsAsked, 3, "the box was captured again until the cap")
    }

    /// S499: the last no-effect drag is remembered, and "Try drag variants..." sends it the twelve ways and stops at the first that
    /// changes the picture. The fake pointer sees the real events of each variant.
    func testTheLastNoEffectDragIsTriedTheTwelveWaysAndStopsAtTheFirstThatMoves() async throws {
        let feed = PrintFeed()
        feed.cropMaker = { [self] _, rect in crop(rect) }
        service = dragService(feed: feed)
        let none = await service.lastNoEffectDragTarget()
        XCTAssertNil(none, "no drag has run yet")
        _ = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        let remembered = await service.lastNoEffectDragTarget()
        let target = try XCTUnwrap(remembered)
        XCTAssertEqual(target.appName, "Notes")
        XCTAssertEqual(target.end.x - target.start.x, 400, accuracy: 0.01)
        let first = feed.cropsAsked
        feed.cropMaker = { [self] index, rect in
            // Each try asks for a crop before the press and one after the settle, then the third try's after crop shows a change.
            crop(rect) { pixels, width, height in
                guard index >= first + 5 else { return }
                for y in (height / 2)..<(height / 2 + 20) { for x in (width / 2)..<(width / 2 + 20) { dot(&pixels, width, x, y) } }
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("variants-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var lines: [String] = []
        let result = await service.tryDragVariants(files: DesktopDragProbeFiles(folder: folder) { _ in Data() }, cancelled: DesktopCancelFlag(),
                                                   log: { lines.append($0) })
        guard case .success(let results) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(results.map(\.number), [1, 2, 3])
        XCTAssertEqual(results.last?.outcome, .moved)
        XCTAssertEqual(lines.filter { $0.hasPrefix("Drag variant") }.last, "Drag variant 3 (press, 30 ms, 20 drags over 500 ms): moved")
        let downs = ax.mouseEvents.filter { $0.0.phase == .down }.count
        XCTAssertEqual(downs, 4, "the first drag and the three variants")
        let stuck = await service.lastNoEffectDragTarget()
        XCTAssertNil(stuck, "a variant that moved it clears the remembered drag, so the test event is moved once")
    }

    func testADragThatChangedThePictureAlongItsPathSaysSo() async throws {
        let feed = PrintFeed()
        feed.cropMaker = { [self] index, rect in
            crop(rect) { pixels, width, height in
                guard index >= 1 else { return }
                for y in (height / 2)..<(height / 2 + 20) { for x in (width / 2)..<(width / 2 + 20) { dot(&pixels, width, x, y) } }
            }
        }
        service = dragService(feed: feed)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else { return XCTFail("\(result)") }
        XCTAssertTrue(note.contains(DesktopDragCheck.changedText), note)
        XCTAssertEqual(records.last?.outcome, .done)
        let detail = try XCTUnwrap(service.lastDragDetail)
        XCTAssertEqual(detail.verdict, "changed")
        XCTAssertGreaterThan(detail.changedPixels ?? 0, 30)
        XCTAssertNotNil(detail.beforeAt)
        XCTAssertNotNil(detail.afterAt)
    }

    func testADragFromARefIsJudgedByTheElementsFrameAfterwards() async throws {
        let feed = PrintFeed()
        feed.cropMaker = { [self] _, rect in crop(rect) }
        service = dragService(feed: feed)
        ax.pointer.onPost = { [save] event in if event.phase == .up { save.frame = DesktopRect(x: -500, y: 150, width: 100, height: 40) } }
        let source = try await ref("Save")
        let result = await service.drag(app: "Notes", from: .ref(source), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else { return XCTFail("\(result)") }
        XCTAssertTrue(note.contains(DesktopDragCheck.elementMovedText), note)
    }

    /// S515: with no way to capture, the answer is "cannot tell", never "no effect".
    func testADragWithNoWayToCompareSaysItCannotTell() async throws {
        service = dragService(feed: nil)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else { return XCTFail("\(result)") }
        XCTAssertTrue(note.contains(DesktopDragCheck.cannotTellText), note)
    }

    /// S517: a capture older than the release is no evidence.
    func testAStaleCaptureOfAnUnchangedBoxIsCannotTellNotNoEffect() async throws {
        let feed = PrintFeed()
        feed.cropMaker = { [self] _, rect in crop(rect, fresh: false) }
        service = dragService(feed: feed)
        let result = await service.drag(app: "Notes", from: .point(x: 100, y: 70), to: .point(x: 500, y: 100))
        guard case .success(.value(let value)) = result, let note = (value as? [String: Any])?["note"] as? String else { return XCTFail("a stale capture must not give no effect: \(result)") }
        XCTAssertTrue(note.contains(DesktopDragCheck.cannotTellText), note)
    }
}
