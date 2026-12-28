import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A synthetic app: elements with settable fields and a log of what the service did to them.
final class FakeEl {
    var node: AXNode
    var children: [FakeEl]
    var actions: [String]
    var settable: Set<String>
    var gone = false
    /// The element's AXHelp, the text of its tooltip.
    var help: String?
    /// Where the element is on screen, in points.
    var frame: DesktopRect?
    /// Where the element's vertical scroll bar sits, 0 to 1. Nil for an element with none.
    var scrollPosition: Double?
    /// Boolean attributes such as AXSelected and AXDisclosing.
    var bools: [String: Bool] = [:]
    /// The element's AXSelectedText.
    var selected: String?
    /// The selection or caret, in UTF-16 units. Nil until a test or a call sets one: a write to AXSelectedText then appends, as before.
    var selection: NSRange?
    /// False for an app that does not take a selection range.
    var takesRange = true
    /// Runs when an action succeeds, so a checkbox can flip its value.
    var onPerform: ((String) -> Void)?
    init(_ node: AXNode, actions: [String] = [], settable: Set<String> = [], _ children: [FakeEl] = []) {
        self.node = node
        self.actions = actions
        self.settable = settable
        self.children = children
    }

    func tree() -> AXNode {
        var out = node
        out.children = children.map { $0.tree() }
        return out
    }

    func preorder() -> [FakeEl] { [self] + children.flatMap { $0.preorder() } }
}

/// The real pointer of the fake Mac: it records every event of a drag, and `onPost` can change the screen while it runs.
final class FakePointer: DesktopPointerDriver {
    var events: [DesktopMouseEvent] = []
    var warps: [DesktopPoint] = []
    var home = DesktopPoint(x: 1, y: 2)
    var failOnEvent: Int?
    var onPost: ((DesktopMouseEvent) -> Void)?
    /// Where the pointer is now. A drag starts at `home` and a hover moves it, so a test can also move it as the user would.
    var current: DesktopPoint?
    func location() -> DesktopPoint? { current ?? home }
    func post(_ event: DesktopMouseEvent) -> Bool {
        if let failOnEvent, events.count == failOnEvent { self.failOnEvent = nil; return false }
        events.append(event)
        if event.phase == .move { current = event.point }
        onPost?(event)
        return true
    }
    var scrollEvents: [DesktopScrollEvent] = []
    var onScroll: ((DesktopScrollEvent) -> Void)?
    func scroll(_ event: DesktopScrollEvent) -> Bool {
        scrollEvents.append(event)
        onScroll?(event)
        return true
    }
    func warp(to point: DesktopPoint) { warps.append(point); current = point }
    func pause(_ seconds: TimeInterval) {}
    var displayInfo: DesktopDisplay? = DesktopDisplay(id: 2, frame: DesktopRect(x: -1440, y: 0, width: 1440, height: 900), scale: 2)
    func display(at point: DesktopPoint) -> DesktopDisplay? { displayInfo }
}

final class FakeAX: DesktopAX {
    var trusted = true
    var recording = true
    var app = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 4242)
    var windowTitle = "Draft"
    var window: FakeEl
    var performed: [(String, String)] = []
    var sets: [(String, String)] = []
    var focused: [String] = []
    var picture: Data? = Data([0x89, 0x50, 0x4E, 0x47])
    var reads = 0

    init(window: FakeEl) { self.window = window }

    var isTrusted: Bool { trusted }
    var screenRecordingGranted: Bool { recording }
    /// Other apps with their windows (the window's element is the root of its tree), for the tests that look at more than one window.
    var otherApps: [(app: CaptureApp, windows: [DesktopWindowInfo])] = []
    var noWindows = false
    var windowRefs: [DesktopWindowRef] = []
    var displayList: [DesktopDisplay] = []
    var menuBarList: [DesktopMenuBarItem] = []
    var menuTree: FakeEl?
    var openedItems: [String] = []
    var displayShots: [(id: UInt32, blanking: [DesktopRect])] = []

    func runningApp(matching query: String) -> CaptureApp? {
        ([app] + otherApps.map(\.app)).first { [$0.bundleId.lowercased(), $0.name.lowercased()].contains(query.lowercased()) }
    }

    func runningApps() -> [CaptureApp] { [app] + otherApps.map(\.app) }
    func allWindows() -> [DesktopWindowRef] { windowRefs }
    func displays() -> [DesktopDisplay] { displayList }
    func menuBarItems(including front: CaptureApp?) -> [DesktopMenuBarItem] {
        menuBarList.filter { $0.kind == .status || front?.pid == $0.app.pid }
    }
    func openMenuBarItem(_ item: DesktopMenuBarItem) -> DesktopElement? {
        openedItems.append(item.title)
        return menuTree
    }
    func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect]) -> Data? {
        displayShots.append((id, blanking))
        return picture
    }
    /// The long edge every window and display screenshot was asked for.
    var shotLongEdges: [Int] = []
    func screenshot(ofDisplay id: UInt32, blanking: [DesktopRect], longEdge: Int) -> Data? {
        shotLongEdges.append(longEdge)
        return screenshot(ofDisplay: id, blanking: blanking)
    }

    /// Set when an ironpet window is in front: the app is then the one `targets` remembers, as `LiveDesktopAX` does.
    var ironpetInFront = false
    /// An ironpet window is in front and nothing is remembered (right after a launch).
    var ownFront = false
    var ownAppInFront: Bool { ironpetInFront || ownFront }
    let targets = DesktopTargetApp()
    func frontmostApp() -> CaptureApp? {
        frontReads += 1
        guard frontmost else { return nil }
        targets.activated(app, isOwn: false)
        return ironpetInFront ? targets.target(front: nil) { _ in true } : app
    }

    /// When set, another window holds the keyboard focus and the one titled `windowTitle` does not.
    var keyWindowTitle: String?

    func windows(of app: CaptureApp) -> [DesktopWindowInfo] {
        if let other = otherApps.first(where: { $0.app.pid == app.pid }) { return other.windows }
        if noWindows { return [] }
        var list = [DesktopWindowInfo(title: windowTitle, windowID: 77, focused: keyWindowTitle == nil, element: window)]
        if let keyWindowTitle { list.append(DesktopWindowInfo(title: keyWindowTitle, windowID: 78, focused: true, element: FakeEl(AXNode(role: "Window")))) }
        return list
    }

    /// A window whose tree cannot be read (the app answers too slowly).
    var noRead = false
    /// The next this many reads fail (the budget ran out), then reads work again.
    var readFailures = 0

    /// What the walk for password fields finds. Nil is a walk that ran out of time.
    var secureScan: [DesktopRect]?
    var secureScans = 0
    var budgets: [CaptureReadBudget] = []
    func secureFields(in window: DesktopWindowInfo, budget: CaptureReadBudget) -> [DesktopRect]? { secureScans += 1; return secureScan }

    func read(app: CaptureApp, window info: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? {
        reads += 1
        budgets.append(budget)
        if noRead { return nil }
        if readFailures > 0 { readFailures -= 1; return nil }
        let root = (info.element as? FakeEl) ?? window
        return DesktopRead(app: app, window: info, root: root.tree(), elements: root.preorder())
    }

    private func el(_ element: DesktopElement) -> FakeEl? { (element as? FakeEl).flatMap { $0.gone ? nil : $0 } }
    func attributes(of element: DesktopElement) -> AXNode? {
        guard let e = el(element) else { return nil }
        var node = e.node
        node.children = []
        return node
    }

    /// Actions the app lists but then refuses to run.
    var refuses: Set<String> = []
    var actionReads = 0
    func actions(of element: DesktopElement) -> [String] { actionReads += 1; return el(element)?.actions ?? [] }
    func perform(_ action: String, on element: DesktopElement) -> Bool {
        guard let e = el(element), e.actions.contains(action), !refuses.contains(action) else { return false }
        performed.append((action, e.node.title ?? e.node.role))
        e.onPerform?(action)
        return true
    }

    func isSettable(_ attribute: String, on element: DesktopElement) -> Bool { el(element)?.settable.contains(attribute) ?? false }
    func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool {
        guard let e = el(element), e.settable.contains(attribute) else { return false }
        sets.append((attribute, text))
        if !ignoresSets {
            if attribute == "AXValue" { e.node.value = text }
            if attribute == "AXSelectedText" { replaceSelection(of: e, with: text) }
        }
        return true
    }

    /// A write to the selection replaces it. With no selection set it appends, as the older tests expect.
    private func replaceSelection(of e: FakeEl, with text: String) {
        let old = (e.node.value ?? "") as NSString
        guard let range = e.selection, NSMaxRange(range) <= old.length else { e.node.value = old as String + text; return }
        e.node.value = old.replacingCharacters(in: range, with: text)
        e.selection = NSRange(location: range.location + (text as NSString).length, length: 0)
    }

    /// How many times the text of an element was read through `textContent`.
    var textReadCount = 0
    func textContent(of element: DesktopElement) -> String? { textReadCount += 1; return el(element)?.node.value }
    func selectedRange(of element: DesktopElement) -> NSRange? { el(element)?.selection }
    func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool {
        guard let e = el(element), e.takesRange, NSMaxRange(range) <= ((e.node.value ?? "") as NSString).length else { return false }
        e.selection = range
        return true
    }
    func selectedText(of element: DesktopElement) -> String? {
        if let chosen = el(element)?.selected { return chosen }
        guard let e = el(element), let range = e.selection, let value = e.node.value as NSString?, NSMaxRange(range) <= value.length else { return nil }
        return value.substring(with: range)
    }

    func focus(_ element: DesktopElement) -> Bool {
        guard let e = el(element) else { return false }
        focused.append(e.node.title ?? e.node.role)
        onFocus?(e)
        return true
    }
    /// Runs when an element is focused or a window raised, so a test can move the front window the way the system would.
    var onFocus: ((FakeEl) -> Void)?

    /// Pictures taken, and what happens while one is taken (a test moves the front window there).
    var shots = 0
    var onScreenshot: (() -> Void)?
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? { shots += 1; onScreenshot?(); return picture }
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp, longEdge: Int) -> Data? {
        shotLongEdges.append(longEdge)
        return screenshot(of: window, app: app)
    }
    var print: DesktopPixelPrint?
    var printCalls = 0
    func pixelPrint(of window: DesktopWindowInfo, app: CaptureApp) -> DesktopPixelPrint? { printCalls += 1; return print }

    /// The window `window(containing:)` names, when it is not the app's own window.
    var containingWindow: DesktopElement?
    func window(containing element: DesktopElement) -> DesktopElement? { containingWindow ?? window }

    var frontmost = true
    var activated: [String] = []
    var posted: [(DesktopKeyStroke, Int32)] = []
    var onPost: (() -> Void)?
    /// Runs when a key is posted, so a page can move when Page Down arrives.
    var onKey: ((DesktopKeyStroke) -> Void)?
    /// Runs when a wheel scroll is posted, so a page can move when it arrives.
    var onScroll: ((DesktopScrollDirection) -> Void)?
    var postWorks = true
    var focusedEl: FakeEl?
    /// Focus answers handed out one per call before `focusedEl` takes over, to move the focus between two reads.
    var focusQueue: [FakeEl] = []
    var boolSets: [(String, Bool)] = []

    func children(of element: DesktopElement) -> [DesktopElement] { el(element)?.children ?? [] }
    func boolean(_ attribute: String, of element: DesktopElement) -> Bool? { el(element)?.bools[attribute] }
    func scrollPosition(of element: DesktopElement) -> Double? { el(element)?.scrollPosition }
    func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool {
        guard let e = el(element), e.settable.contains(attribute) else { return false }
        e.bools[attribute] = value
        boolSets.append((attribute, value))
        return true
    }

    /// When set, only this process is in front, and `activate` moves the front to the process it is given (unless `activationWorks` is false).
    var frontPid: Int32?
    var activationWorks = true
    var activatedPids: [Int32] = []
    func isFrontmost(_ app: CaptureApp) -> Bool { frontPid.map { $0 == app.pid } ?? frontmost }
    func activate(_ app: CaptureApp) {
        activated.append(app.name)
        activatedPids.append(app.pid)
        guard activationWorks else { return }
        frontmost = true
        if frontPid != nil { frontPid = app.pid }
    }
    var volumeReader: DesktopVolumeReader?
    var frontReads = 0
    var infos: [DesktopProcessInfo]?
    func processInfos() -> [DesktopProcessInfo] {
        infos ?? runningApps().map { DesktopProcessInfo(pid: $0.pid, frontmost: frontPid == $0.pid) }
    }
    func focusedElement(of app: CaptureApp) -> DesktopElement? { focusQueue.isEmpty ? focusedEl : focusQueue.removeFirst() }
    /// Every key and typed text goes through one poster, as in the app. It reads the events back as the strokes the tests assert on.
    lazy var keyPoster: DesktopKeyPoster? = StrokePoster(
        stroke: { [unowned self] stroke in
            guard postWorks else { return false }
            posted.append((stroke, frontPid ?? app.pid))
            onKey?(stroke)
            // Esc closes the menu a test opened.
            if stroke.label == "escape" { if let onPost { onPost() } else { menuTree?.gone = true } }
            return true
        },
        text: { [unowned self] text in typeText(text) })
    /// The process that owns the top window at a point. Nil means the target app's own window is there.
    var topOwner: ((DesktopPoint) -> Int32?)?
    func topWindowOwner(at point: DesktopPoint) -> Int32? { topOwner?(point) }

    /// A page that accepts an Accessibility write and keeps its own value.
    var ignoresSets = false
    var typed: [String] = []
    /// Where typed key events go: the focused element's value gets the text appended. Nil means the page ignores them.
    var typeLands = true
    func typeText(_ text: String) -> Bool {
        guard postWorks else { return false }
        typed.append(text)
        if let typeHook, let e = focusedEl { typeHook(text, e) } else if typeLands, let e = focusedEl {
            if e.selection != nil { replaceSelection(of: e, with: text) } else { e.node.value = (e.node.value ?? "") + text }
        }
        return true
    }

    /// Replaces the default append of `typeText`, so a date field can take digits the way a segmented control does.
    var typeHook: ((String, FakeEl) -> Void)?
    /// False when the app refuses a date written to AXValue.
    var dateAccepts = true
    var dateSets: [Date] = []
    func dateValue(of element: DesktopElement) -> Date? {
        el(element)?.node.value.flatMap { DesktopDateText.parse($0, current: nil) }
    }
    func setDate(_ date: Date, on element: DesktopElement) -> Bool {
        guard dateAccepts, let e = el(element), e.settable.contains("AXValue") else { return false }
        dateSets.append(date)
        e.node.value = DesktopDateText.text(date)
        return true
    }

    /// What a hit test at a screen point finds. Nil means nothing is there.
    var hitTest: (DesktopPoint) -> FakeEl? = { _ in nil }
    /// Every mouse event the real pointer got, with the process of the app a test targets.
    var mouseEvents: [(DesktopMouseEvent, Int32)] { pointer.events.map { ($0, app.pid) } }
    var scrolls: [(direction: DesktopScrollDirection, lines: Int, point: DesktopPoint, pid: Int32)] {
        pointer.scrollEvents.map { event in
            let direction: DesktopScrollDirection = event.vertical != 0 ? (event.vertical > 0 ? .up : .down) : (event.horizontal > 0 ? .left : .right)
            return (direction, max(abs(event.vertical), abs(event.horizontal)), event.point, app.pid)
        }
    }
    var cursorMoves = false
    lazy var pointer: FakePointer = {
        let driver = FakePointer()
        driver.onScroll = { [unowned self] event in
            guard let onScroll else { return }
            onScroll(event.vertical != 0 ? (event.vertical > 0 ? .up : .down) : (event.horizontal > 0 ? .left : .right))
        }
        return driver
    }()
    /// False for a Mac whose pointer cannot be driven.
    var hasPointer = true
    var pointerDriver: DesktopPointerDriver? { hasPointer ? pointer : nil }
    func frame(of element: DesktopElement) -> DesktopRect? { el(element)?.frame }
    func help(of element: DesktopElement) -> String? { el(element)?.help }
    func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? { hitTest(point) }
}

final class FakeOpener: DesktopOpener {
    var front: String?
    var installed: [(bundleId: String, name: String)] = [("com.google.Chrome", "Google Chrome"), ("com.apple.Safari", "Safari")]
    var opened: [(URL, String?)] = []
    var works = true

    func frontmostBrowser() -> String? { front }
    func browser(matching query: String) -> (bundleId: String, name: String)? {
        installed.first { $0.bundleId.lowercased() == query.lowercased() || $0.name.lowercased() == query.lowercased() }
    }

    func open(_ url: URL, inBrowser bundleId: String?) -> Bool {
        guard works else { return false }
        opened.append((url, bundleId))
        return true
    }

    var withArguments: [(url: URL, bundleId: String, arguments: [String])] = []
    func open(_ url: URL, inBrowser bundleId: String, arguments: [String]) -> Bool {
        guard works else { return false }
        withArguments.append((url, bundleId, arguments))
        return true
    }

    var navigated: [(URL, String)] = []
    /// The processes of each bundle id, and the browser process in front. By default one process of each browser, in front when `front` names it.
    var processList: [String: [Int32]] = [:]
    var frontPid: Int32?
    var navigatedPids: [Int32] = []
    func frontmostBrowserProcess() -> (bundleId: String, pid: Int32)? {
        guard let front else { return nil }
        return (front, frontPid ?? processList[front]?.first ?? 1)
    }
    func processes(ofBundle bundleId: String) -> [Int32] { processList[bundleId] ?? [1] }
    var tabPids: [Int32] = []
    func openTab(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool {
        guard works else { return false }
        tabPids.append(pid)
        return true
    }
    func navigate(_ url: URL, inBrowser bundleId: String, pid: Int32) -> Bool {
        guard works else { return false }
        navigated.append((url, bundleId))
        navigatedPids.append(pid)
        return true
    }
}

final class DesktopControlTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var enabled = true
    var approvals: [DesktopApproval] = []
    var answer = true
    var records: [DesktopActionRecord] = []

    let save = FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])
    let send = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])
    let field = FakeEl(AXNode(role: "TextField", title: "Subject", value: "hi"), settable: ["AXValue", "AXSelectedText"])
    let area = FakeEl(AXNode(role: "TextArea", value: "line", description: "Body"), settable: ["AXValue"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let label = FakeEl(AXNode(role: "StaticText", value: "Welcome back"))

    override func setUp() {
        super.setUp()
        let group = FakeEl(AXNode(role: "Group", description: "Form"), [save, send, field, area, secret])
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft"), [group, label]))
        privacy = CapturePrivacy()
        enabled = true
        answer = true
        approvals = []
        records = []
        service = makeService()
    }

    func makeService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { [unowned self] in enabled }
        deps.approve = { [unowned self] request in approvals.append(request); return answer }
        deps.record = { [unowned self] record in records.append(record) }
        return DesktopService(deps)
    }

    private func call(_ name: String, _ args: [String: Any]) async -> Result<DesktopOutput, ScreenMCP.Failure> { await service.call(name, args) }

    private func value(_ name: String, _ args: [String: Any], file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
        switch await call(name, args) {
        case .success(.value(let value)): return try XCTUnwrap(value as? [String: Any], file: file, line: line)
        case .success: XCTFail("expected a value", file: file, line: line); return [:]
        case .failure(let failure): XCTFail(failure.message, file: file, line: line); return [:]
        }
    }

    private func failure(_ name: String, _ args: [String: Any]) async -> String {
        switch await call(name, args) {
        case .failure(let failure): return failure.message
        case .success: XCTFail("expected a failure"); return ""
        }
    }

    /// The ref of the line that starts with `prefix` in a snapshot outline.
    private func refFor(_ prefix: String, in out: [String: Any]) throws -> String {
        let outline = try XCTUnwrap(out["outline"] as? String ?? out["elements"] as? String ?? out["elements_found"] as? String)
        let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(prefix) }, outline)
        return String(try XCTUnwrap(line.split(separator: " ").last))
    }

    // MARK: S1

    func testSnapshotListsElementsWithRefsAndTheirWindows() async throws {
        let out = try await value("desktop_snapshot", ["app": "com.example.notes"])
        let outline = try XCTUnwrap(out["outline"] as? String)
        XCTAssertTrue(outline.contains("button \"Save\" #"), outline)
        XCTAssertTrue(outline.contains("statictext \"Welcome back\" #"), outline)
        XCTAssertEqual(out["app"] as? String, "Notes")
        XCTAssertEqual((out["windows"] as? [[String: Any]])?.first?["title"] as? String, "Draft")
    }

    // MARK: AXHelp in the element list (S714)

    func testAnImageWithHelpIsListedWithItsHelpAndAnImageWithoutItIsNot() async throws {
        let key = FakeEl(AXNode(role: "Image", description: "Passwords"))
        key.help = "2314"
        key.frame = DesktopRect(x: 10, y: 10, width: 20, height: 20)
        let plain = FakeEl(AXNode(role: "Image", description: "Logo"))
        plain.frame = DesktopRect(x: 40, y: 10, width: 20, height: 20)
        let save = FakeEl(AXNode(role: "Button", title: "Save"))
        save.help = "Save"
        save.frame = DesktopRect(x: 70, y: 10, width: 20, height: 20)
        ax.window.children.append(contentsOf: [key, plain, save])
        guard case .success(let listed) = await service.screenElements() else { return XCTFail("the list failed") }
        let image = try XCTUnwrap(listed.first { $0.role == "Image" })
        XCTAssertEqual(image.label, "Passwords")
        XCTAssertEqual(image.help, "2314")
        XCTAssertEqual(listed.filter { $0.role == "Image" }.count, 1, "an image with no help has no line")
        XCTAssertEqual(listed.first { $0.role == "Button" && $0.label == "Save" }?.help, "", "help that repeats the title is left out")
    }

    // MARK: full_text

    private func addLongText(_ text: String) {
        ax.window.children.append(FakeEl(AXNode(role: "StaticText", value: text)))
    }

    func testFullTextReturnsAnElementsWholeTextWithNewlines() async throws {
        let text = String(repeating: "a", count: 90) + "\n" + String(repeating: "b", count: 110)
        addLongText(text)
        let out = try await value("desktop_snapshot", ["app": "Notes", "role": "statictext", "full_text": true])
        let found = try XCTUnwrap(out["elements_found"] as? String)
        XCTAssertTrue(found.contains("\"" + text + "\""), found)
    }

    func testFullTextCutsAnElementAt2000Characters() async throws {
        addLongText(String(repeating: "x", count: 2_500))
        let out = try await value("desktop_snapshot", ["app": "Notes", "role": "statictext", "full_text": true])
        let found = try XCTUnwrap(out["elements_found"] as? String)
        XCTAssertTrue(found.contains(String(repeating: "x", count: 1_999) + "…"), found)
        XCTAssertFalse(found.contains(String(repeating: "x", count: 2_000)), found)
    }

    func testRootOfASingleElementReturnsItsWholeTextWithoutTheFlag() async throws {
        addLongText(String(repeating: "y", count: 300))
        let found = try await value("desktop_snapshot", ["app": "Notes", "role": "statictext"])
        let ref = try refFor("statictext \"yyyy", in: found)
        let out = try await value("desktop_snapshot", ["root": ref])
        let outline = try XCTUnwrap(out["outline"] as? String)
        XCTAssertTrue(outline.contains(String(repeating: "y", count: 300)), outline)
    }

    func testPlainSnapshotStillClipsAt100Characters() async throws {
        addLongText(String(repeating: "z", count: 300))
        let plain = try await value("desktop_snapshot", ["app": "Notes"])
        let outline = try XCTUnwrap(plain["outline"] as? String)
        XCTAssertTrue(outline.contains(String(repeating: "z", count: 99) + "…"), outline)
        XCTAssertFalse(outline.contains(String(repeating: "z", count: 100)), outline)
        let byRole = try await value("desktop_snapshot", ["app": "Notes", "role": "statictext"])
        let found = try XCTUnwrap(byRole["elements_found"] as? String)
        XCTAssertFalse(found.contains(String(repeating: "z", count: 100)), found)
    }

    func testFullTextKeepsASecureFieldUnreadable() async throws {
        let out = try await value("desktop_snapshot", ["app": "Notes", "role": "textfield", "full_text": true])
        XCTAssertFalse(try XCTUnwrap(out["elements_found"] as? String).contains("hunter2"))
        let whole = try await value("desktop_snapshot", ["app": "Notes", "full_text": true])
        let outline = try XCTUnwrap(whole["outline"] as? String)
        XCTAssertFalse(outline.contains("hunter2"), outline)
    }

    func testSnapshotDescriptionExplainsFullText() throws {
        let tool = try XCTUnwrap(DesktopMCP.tools.first { $0["name"] as? String == "desktop_snapshot" })
        let description = try XCTUnwrap(tool["description"] as? String)
        XCTAssertTrue(description.contains("full_text") && description.contains("100 characters"), description)
        let properties = try XCTUnwrap((tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual((properties["full_text"] as? [String: Any])?["type"] as? String, "boolean")
    }

    func testSecureFieldReturnsRoleOnly() async throws {
        let out = try await value("desktop_snapshot", ["app": "Notes"])
        let outline = try XCTUnwrap(out["outline"] as? String)
        XCTAssertTrue(outline.contains("textfield.securetextfield #"), outline)
        XCTAssertFalse(outline.contains("hunter2"))
        let found = try await value("desktop_find", ["app": "Notes", "role": "textfield"])
        XCTAssertFalse((found["elements"] as? String ?? "").contains("hunter2"))
    }

    func testRootReturnsASubtreeAndRoleFiltersByRole() async throws {
        let first = try await value("desktop_snapshot", ["app": "Notes", "depth": 2])
        let group = try refFor("group", in: first)
        let sub = try await value("desktop_snapshot", ["root": group])
        let outline = try XCTUnwrap(sub["outline"] as? String)
        XCTAssertTrue(outline.hasPrefix("group"), outline)
        XCTAssertTrue(outline.contains("button \"Send\""))
        XCTAssertFalse(outline.contains("Welcome back"))
        let buttons = try await value("desktop_snapshot", ["app": "Notes", "role": "button"])
        let lines = try XCTUnwrap(buttons["elements_found"] as? String).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let filtered = try await value("desktop_snapshot", ["app": "Notes", "role": "button", "text": "sav"])
        XCTAssertEqual((filtered["elements_found"] as? String)?.split(separator: "\n").count, 1)
    }

    func testIdenticalElementsGetDistinctRefs() async throws {
        ax.window.children.append(FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"]))
        let out = try await value("desktop_find", ["app": "Notes", "name": "save"])
        let found = (out["elements"] as? String ?? "").split(separator: "\n").map { String($0.split(separator: " ").last ?? "") }
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(Set(found).count, 2)
        XCTAssertTrue(found[1].contains("~2"), "\(found)")
        let second = found[1]
        _ = try await value("desktop_press", ["ref": second])
        XCTAssertEqual(ax.performed.count, 1)
    }

    // MARK: S2

    func testFindMatchesRoleNameAndValue() async throws {
        let byName = try await value("desktop_find", ["app": "Notes", "name": "subj"])
        XCTAssertEqual(byName["count"] as? Int, 1)
        XCTAssertTrue((byName["elements"] as? String ?? "").contains("textfield \"Subject\" value=\"hi\""))
        let byValue = try await value("desktop_find", ["app": "Notes", "value": "line"])
        XCTAssertTrue((byValue["elements"] as? String ?? "").hasPrefix("textarea"))
        let byRole = try await value("desktop_find", ["app": "Notes", "role": "AXButton"])
        XCTAssertEqual(byRole["count"] as? Int, 2)
        let none = try await value("desktop_find", ["app": "Notes", "role": "button", "name": "nothing"])
        XCTAssertEqual(none["count"] as? Int, 0)
        let message = await failure("desktop_find", ["app": "Notes"])
        XCTAssertTrue(message.contains("at least one"))
    }

    // MARK: S3

    func testPressPerformsAXPress() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Save"])
        let ref = try refFor("button", in: out)
        let done = try await value("desktop_press", ["ref": ref])
        XCTAssertEqual(done["action"] as? String, "AXPress")
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
        XCTAssertTrue(approvals.isEmpty)
        XCTAssertEqual(records.map(\.outcome), [.done])
        XCTAssertEqual(records.first?.app, "Notes")
        XCTAssertEqual(records.first?.window, "Draft")
        XCTAssertEqual(records.first?.role, "Button")
        XCTAssertEqual(records.first?.name, "Save")
        XCTAssertEqual(records.first?.action, "press")
    }

    func testPressFallsBackToTheDefaultAction() async throws {
        let row = FakeEl(AXNode(role: "Row", title: "Inbox"), actions: ["AXOpen"])
        ax.window.children.append(row)
        let out = try await value("desktop_find", ["app": "Notes", "role": "row"])
        _ = try await value("desktop_press", ["ref": try refFor("row", in: out)])
        XCTAssertEqual(ax.performed.map(\.0), ["AXOpen"])
        let bare = FakeEl(AXNode(role: "Image", description: "Logo"))
        ax.window.children.append(bare)
        let image = try await value("desktop_find", ["app": "Notes", "role": "image"])
        let message = await failure("desktop_press", ["ref": try refFor("image", in: image)])
        XCTAssertTrue(message.contains("no press action"), message)
    }

    func testSetValueSetsAXValueAndRefusesWhatIsNotSettable() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Subject"])
        let ref = try refFor("textfield", in: out)
        _ = try await value("desktop_set_value", ["ref": ref, "text": "Hello"])
        XCTAssertEqual(ax.sets.map(\.1), ["Hello"])
        XCTAssertEqual(field.node.value, "Hello")
        // Typing into an input does not stale its ref.
        _ = try await value("desktop_set_value", ["ref": ref, "text": "Hello again"])
        let labelOut = try await value("desktop_find", ["app": "Notes", "role": "statictext"])
        let message = await failure("desktop_set_value", ["ref": try refFor("statictext", in: labelOut), "text": "x"])
        XCTAssertTrue(message.contains("cannot be set"), message)
    }

    func testTypeInsertsAtTheCaretAndFallsBackToAppending() async throws {
        let subject = try await value("desktop_find", ["app": "Notes", "name": "Subject"])
        _ = try await value("desktop_type", ["ref": try refFor("textfield", in: subject), "text": "abc"])
        XCTAssertEqual(ax.sets.last?.0, "AXSelectedText")
        XCTAssertEqual(ax.focused, ["Subject"])
        let body = try await value("desktop_find", ["app": "Notes", "role": "textarea"])
        let done = try await value("desktop_type", ["ref": try refFor("textarea", in: body), "text": " more"])
        XCTAssertEqual(done["action"] as? String, "append AXValue")
        XCTAssertEqual(area.node.value, "line more")
    }

    func testTypeFallsBackToKeyEventsWhenThePageIgnoresTheWrite() async throws {
        let subject = try await value("desktop_find", ["app": "Notes", "name": "Subject"])
        let ref = try refFor("textfield", in: subject)
        ax.ignoresSets = true
        ax.focusedEl = field
        let before = field.node.value ?? ""
        let out = try await value("desktop_type", ["ref": ref, "text": "abc"])
        XCTAssertEqual(out["action"] as? String, "type key events")
        XCTAssertEqual(out["verified"] as? Bool, true)
        XCTAssertEqual(ax.typed, ["abc"])
        XCTAssertEqual(field.node.value, before + "abc")
    }

    func testTypeFailsWhenNeitherMethodChangesTheValue() async throws {
        let subject = try await value("desktop_find", ["app": "Notes", "name": "Subject"])
        let ref = try refFor("textfield", in: subject)
        ax.ignoresSets = true
        ax.typeLands = false
        ax.focusedEl = field
        let message = await failure("desktop_type", ["ref": ref, "text": "abc"])
        XCTAssertTrue(message.contains("did not land"), message)
        XCTAssertEqual(records.last?.outcome, .failed)
    }

    func testSetValueFallsBackToSelectAllAndKeyEvents() async throws {
        let subject = try await value("desktop_find", ["app": "Notes", "name": "Subject"])
        let ref = try refFor("textfield", in: subject)
        ax.ignoresSets = true
        ax.typeLands = false
        ax.focusedEl = field
        let message = await failure("desktop_set_value", ["ref": ref, "text": "Hello"])
        XCTAssertTrue(message.contains("did not land"), message)
        XCTAssertEqual(ax.posted.last?.0.label, "cmd+a")
    }

    func testFocusFocuses() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Save"])
        _ = try await value("desktop_focus", ["ref": try refFor("button", in: out)])
        XCTAssertEqual(ax.focused, ["Save"])
    }

    func testAStaleRefAsksForANewSnapshot() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Save"])
        let ref = try refFor("button", in: out)
        save.node.title = "Saved"
        let changed = await failure("desktop_press", ["ref": ref])
        XCTAssertTrue(changed.contains("new desktop_snapshot"), changed)
        let unknown = await failure("desktop_press", ["ref": "#doesnotexist"])
        XCTAssertTrue(unknown.contains("new desktop_snapshot"), unknown)
        save.node.title = "Save"
        save.gone = true
        let gone = await failure("desktop_press", ["ref": ref])
        XCTAssertTrue(gone.contains("new desktop_snapshot"), gone)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    // MARK: S4

    func testScreenshotNeedsScreenRecording() async throws {
        ax.recording = false
        let message = await failure("desktop_screenshot", ["app": "Notes"])
        XCTAssertTrue(message.contains("Screen Recording"), message)
        ax.recording = true
        guard case .success(.image(let data, let caption)) = await call("desktop_screenshot", ["app": "Notes"]) else { return XCTFail("expected an image") }
        XCTAssertEqual(data, ax.picture)
        XCTAssertEqual(caption, "Notes: Draft")
    }

    func testScreenshotFollowsThePrivacyRules() async throws {
        privacy.setExcluded(["com.example.notes"])
        let message = await failure("desktop_screenshot", ["app": "Notes"])
        XCTAssertTrue(message.contains("excluded in Settings"), message)
    }

    // MARK: S5

    func testRiskyVerbsAreGenericWords() {
        for text in ["Send", "Send message", "Pay now", "Delete account", "Submit", "Buy", "Checkout", "Check out", "Transfer funds", "sending…"] {
            XCTAssertNotNil(DesktopSafety.riskyVerb(in: text), text)
        }
        for text in ["Save", "Payload", "Sender", "Suspend", "Subject", "Buyer notes", "Open"] {
            XCTAssertNil(DesktopSafety.riskyVerb(in: text), text)
        }
        XCTAssertNotNil(DesktopSafety.approvalReason(element: ["Cancel"], window: "Delete account"))
        XCTAssertNil(DesktopSafety.approvalReason(element: ["Cancel"], window: "Notes"))
    }

    func testARiskyElementWaitsForApprovalAndRunsOnlyWhenApproved() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Send"])
        let ref = try refFor("button", in: out)
        answer = false
        let declined = await failure("desktop_press", ["ref": ref])
        XCTAssertTrue(declined.contains("declined"), declined)
        XCTAssertEqual(approvals.count, 1)
        XCTAssertTrue(approvals[0].title.contains("Send"))
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertEqual(records.map(\.outcome), [.declined])
        answer = true
        _ = try await value("desktop_press", ["ref": ref])
        XCTAssertEqual(approvals.count, 2)
        XCTAssertEqual(ax.performed.map(\.1), ["Send"])
        XCTAssertEqual(records.map(\.outcome), [.declined, .done])
    }

    func testARiskyWindowTitleAlsoAsks() async throws {
        ax.windowTitle = "Delete account"
        let out = try await value("desktop_find", ["app": "Notes", "name": "Save"])
        _ = try await value("desktop_press", ["ref": try refFor("button", in: out)])
        XCTAssertEqual(approvals.count, 1)
        XCTAssertTrue(approvals[0].detail.contains("window title"), approvals[0].detail)
    }

    func testAnElementThatChangesWhileTheUserDecidesDoesNotRun() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Send"])
        let ref = try refFor("button", in: out)
        service = {
            var deps = DesktopService.Dependencies(privacy: privacy)
            deps.ax = ax
            deps.enabled = { true }
            deps.approve = { [unowned self] _ in send.node.title = "Send all"; return true }
            deps.record = { [unowned self] in records.append($0) }
            return DesktopService(deps)
        }()
        let out2 = try await value("desktop_find", ["app": "Notes", "name": "Send"])
        let ref2 = try refFor("button", in: out2)
        _ = ref
        let message = await failure("desktop_press", ["ref": ref2])
        XCTAssertTrue(message.contains("new desktop_snapshot"), message)
        XCTAssertTrue(ax.performed.isEmpty)
        XCTAssertEqual(records.map(\.outcome), [.refused])
    }

    func testNeverActsOnASecureField() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "role": "securetextfield"])
        let ref = try refFor("textfield", in: out)
        for (tool, extra) in [("desktop_press", [:]), ("desktop_set_value", ["text": "x"]), ("desktop_type", ["text": "x"]), ("desktop_focus", [:])] as [(String, [String: Any])] {
            let message = await failure(tool, ["ref": ref].merging(extra) { a, _ in a })
            XCTAssertTrue(message.contains("password"), "\(tool): \(message)")
        }
        XCTAssertTrue(ax.sets.isEmpty && ax.performed.isEmpty && ax.focused.isEmpty)
    }

    func testNeverReadsOrActsInAppsOnTheDenyList() async throws {
        let out = try await value("desktop_find", ["app": "Notes", "name": "Save"])
        let ref = try refFor("button", in: out)
        privacy.setExcluded(["Notes"])
        var message = await failure("desktop_press", ["ref": ref])
        XCTAssertTrue(message.contains("Notes is excluded in Settings > Screen."), message)
        message = await failure("desktop_snapshot", ["app": "Notes"])
        XCTAssertTrue(message.contains("Notes is excluded in Settings > Screen."), message)
        privacy.setExcluded([])
        ax.app = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 9)
        message = await failure("desktop_snapshot", ["app": "Vault"])
        XCTAssertTrue(message.contains("Vault is a password manager"), message)
        ax.app = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 4242)
        privacy.pause(for: 60)
        message = await failure("desktop_snapshot", ["app": "Notes"])
        XCTAssertTrue(message.contains("paused"), message)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testNeverReadsAPrivateBrowserWindow() async throws {
        ax.app = CaptureApp(bundleId: "com.apple.Safari", name: "Browser", pid: 5)
        ax.windowTitle = "Reading — Private Browsing"
        let message = await failure("desktop_snapshot", ["app": "Browser"])
        XCTAssertTrue(message.contains("private browser window"), message)
    }

    func testOffByDefaultAndWithoutAccessibility() async throws {
        enabled = false
        let off = await failure("desktop_snapshot", ["app": "Notes"])
        XCTAssertTrue(off.contains("off"), off)
        enabled = true
        ax.trusted = false
        let untrusted = await failure("desktop_snapshot", ["app": "Notes"])
        XCTAssertTrue(untrusted.contains("Accessibility"), untrusted)
    }

    func testActionRecordBecomesAnActivityEvent() {
        let record = DesktopActionRecord(at: Date(timeIntervalSince1970: 100), app: "Notes", window: "Draft", role: "Button", name: "Save",
                                         action: "press", outcome: .done, note: "AXPress")
        let event = ActivityEvent.desktopAction(record)
        XCTAssertEqual(event.kind, .desktopAction)
        XCTAssertEqual(event.title, "press Button \"Save\" in Notes")
        XCTAssertEqual(event.extra[ActivityEvent.DesktopKey.window], "Draft")
        XCTAssertEqual(event.extra[ActivityEvent.DesktopKey.outcome], "done")
        XCTAssertEqual(DesktopLogText.line(event), "done, window: Draft, AXPress")
    }

    func testTheLogGoesToTheActivityLog() throws {
        let log = ActivityLog(database: Database.open(path: nil, migrations: AppMigrations.all).database)
        let record = DesktopActionRecord(at: Date(), app: "Notes", window: "Draft", role: "Button", name: "Send", action: "press", outcome: .declined, note: "the element says \"send\"")
        log.record(.desktopAction(record))
        let events = log.events(in: DateInterval(start: Date().addingTimeInterval(-60), end: Date().addingTimeInterval(60)), kinds: [.desktopAction])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.extra[ActivityEvent.DesktopKey.name], "Send")
        XCTAssertEqual(events.first?.extra[ActivityEvent.DesktopKey.app], "Notes")
        XCTAssertEqual(events.first?.extra[ActivityEvent.DesktopKey.action], "press")
    }

    @MainActor
    func testApprovalBubbleAnswersAndTimesOut() async {
        var decide: ((Bool) -> Void)?
        var dismissed: [DesktopApproval] = []
        let request = DesktopApproval(title: "press button \"Send\"", detail: "x")
        // The answering half uses a long timeout so a slow runner cannot time the question out before the answer.
        let answering = DesktopApprovals(timeout: 60, present: { _, answer in decide = answer }, dismiss: { dismissed.append($0) })
        async let yes = answering.ask(request)
        while decide == nil { await Task.yield() }
        decide?(true)
        let approved = await yes
        XCTAssertTrue(approved)
        XCTAssertTrue(dismissed.isEmpty)
        // The time-out half never answers, so only the timeout can finish it.
        let timingOut = DesktopApprovals(timeout: 0.05, present: { _, _ in }, dismiss: { dismissed.append($0) })
        let timedOut = await timingOut.ask(request)
        XCTAssertFalse(timedOut)
        XCTAssertEqual(dismissed, [request], "a timed out question leaves no bubble behind")
    }

    // MARK: Tools

    func testToolsAreListedAndDescribed() async throws {
        XCTAssertEqual(DesktopMCP.names, ["desktop_snapshot", "desktop_find", "desktop_press", "desktop_set_value", "desktop_type", "desktop_focus", "desktop_screenshot",
                                          "desktop_key", "desktop_open_url", "desktop_select", "desktop_check", "desktop_expand", "desktop_click", "desktop_scroll", "desktop_do", "desktop_activity", "desktop_helper_stop"])
        for tool in DesktopMCP.tools {
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["type"] as? String, "object")
            XCTAssertFalse((tool["description"] as? String ?? "").isEmpty)
        }
        let stop = try XCTUnwrap(DesktopMCP.tools.first { $0["name"] as? String == "desktop_helper_stop" })
        let description = try XCTUnwrap(stop["description"] as? String)
        XCTAssertTrue(description.contains("stops") || description.contains("Stop"))
        XCTAssertTrue(description.contains("turn desktop mode off") && description.contains("hide its helper"))
        XCTAssertTrue(description.contains("changes nothing in other apps"))
    }

    @MainActor
    func testTheEndpointListsTheDesktopTools() {
        XCTAssertTrue(DesktopMCP.names.isSubset(of: Set(MCPEndpoint.tools.compactMap { $0["name"] as? String })))
    }

    @MainActor
    func testTheEndpointReturnsAnImageAndErrors() async throws {
        func rpc(_ name: String, _ args: [String: Any], desktop: DesktopService?) async throws -> [String: Any] {
            let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args]])
            let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, desktop: desktop.map { DesktopAPI(service: $0, settings: .live) })
            return try XCTUnwrap(try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])["result"] as? [String: Any])
        }
        let picture = try await rpc("desktop_screenshot", ["app": "Notes"], desktop: service)
        let content = try XCTUnwrap(picture["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "image")
        XCTAssertEqual(content.first?["mimeType"] as? String, "image/png")
        XCTAssertEqual(content.first?["data"] as? String, ax.picture?.base64EncodedString())
        let missing = try await rpc("desktop_press", ["ref": "#x"], desktop: nil)
        XCTAssertEqual(missing["isError"] as? Bool, true)
    }

    func testDesktopToolsAskInTheChatUnlessAutoIsOn() {
        let call = ACPToolCall(id: "1", title: "mcp__ironpet__desktop_press", kind: "other", rawInput: ["ref": "#abc"])
        if case .allow = ApprovalRules.policy(for: call) { XCTFail("a desktop action must ask in the chat") }
        let find = ACPToolCall(id: "1", title: "mcp__ironpet__desktop_find", kind: "other", rawInput: ["app": "Notes"])
        if case .allow = ApprovalRules.policy(for: find) { XCTFail("reading another app must ask in the chat") }
    }

    // MARK: S6

    func testDesktopCodeNamesNoApp() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directories = ["Sources/IronPet/Desktop", "Sources/IronPetCore/Desktop"].map { repo.appendingPathComponent($0) }
        let names = try NSRegularExpression(pattern: #"\b(slack|discord|gmail|whatsapp|telegram|safari|chrome|firefox|zoom|outlook|notion|github|cursor|xcode|iterm|vscode|mail\.app)\b"#, options: .caseInsensitive)
        let bundle = try NSRegularExpression(pattern: #"\b(com|org|net|io)\.[a-z0-9_-]+\.[a-z0-9_.-]+"#)
        var found: [String] = []
        let files = try directories.flatMap { directory in
            try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.map { directory.appendingPathComponent($0) }
        }
        XCTAssertGreaterThanOrEqual(files.count, 4)
        // The one data file about browser profiles (the folders of the Chromium browsers) and the words that tell the model which
        // browsers take `profile` are the only names allowed here.
        let profileData = "DesktopBrowserProfiles.swift"
        for file in files where file.lastPathComponent != profileData {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if line.contains("rofile") && !line.contains("com.") { continue }
                if names.firstMatch(in: String(line), range: range) != nil
                    || (bundle.firstMatch(in: String(line), range: range) != nil && !line.contains("com.ironpet")) {
                    found.append("\(file.lastPathComponent):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(found, [], "desktop code must not name an app; the deny lists live in CapturePrivacy")
    }

    // MARK: view probe rule (issue 1189)

    private func probe(_ titles: [String], frames: [DesktopRect]? = nil, bar: Int? = nil) -> (DesktopViewProbe, [NSObject]) {
        let elements = titles.map { _ in NSObject() }
        let points = titles.enumerated().map { index, title in
            DesktopViewProbe.Point(signature: title, element: elements[index], frame: frames?[index])
        }
        return (DesktopViewProbe(points: points, bar: bar), elements)
    }

    func testOneChangedPointOfThreeIsNotMovement() {
        let (before, _) = probe(["a", "b", "c"])
        let (now, _) = probe(["a", "preview", "c"])
        XCTAssertFalse(DesktopViewProbe.moved(from: before, to: now, horizontal: false) { _ in nil })
    }

    func testTwoChangedPointsAreMovement() {
        let (before, _) = probe(["a", "b", "c"])
        let (now, _) = probe(["x", "preview", "c"])
        XCTAssertTrue(DesktopViewProbe.moved(from: before, to: now, horizontal: false) { _ in nil })
    }

    func testABarThatMovedIsMovementWhateverThePoints() {
        let (before, _) = probe(["a", "b", "c"], bar: 100)
        let (now, _) = probe(["a", "b", "c"], bar: 400)
        XCTAssertTrue(DesktopViewProbe.moved(from: before, to: now, horizontal: false) { _ in nil })
    }

    func testAnOldElementThatShiftedAlongTheAxisCountsAsAChangedPoint() {
        let frame = DesktopRect(x: 0, y: 100, width: 50, height: 50)
        let (before, elements) = probe(["a", "b", "c"], frames: [frame, frame, frame])
        let (now, _) = probe(["a", "b", "c"], frames: [frame, frame, frame])
        // The signatures are equal, but two of the old elements sit 200 points higher now.
        let shifted: (DesktopElement) -> DesktopRect? = { element in
            element === elements[2] ? frame : DesktopRect(x: 0, y: -100, width: 50, height: 50)
        }
        XCTAssertTrue(DesktopViewProbe.moved(from: before, to: now, horizontal: false, frameNow: shifted))
        let sideways: (DesktopElement) -> DesktopRect? = { _ in DesktopRect(x: 300, y: 100, width: 50, height: 50) }
        XCTAssertFalse(DesktopViewProbe.moved(from: before, to: now, horizontal: false, frameNow: sideways), "a shift across the axis is not a scroll")
        XCTAssertTrue(DesktopViewProbe.moved(from: before, to: now, horizontal: true, frameNow: sideways))
    }

    func testAShiftOfLessThanOnePointIsNoMovement() {
        let frame = DesktopRect(x: 0, y: 100, width: 50, height: 50)
        let (before, _) = probe(["a", "b", "c"], frames: [frame, frame, frame])
        let (now, _) = probe(["a", "b", "c"], frames: [frame, frame, frame])
        XCTAssertFalse(DesktopViewProbe.moved(from: before, to: now, horizontal: false) { _ in DesktopRect(x: 0, y: 100.5, width: 50, height: 50) })
    }
}
