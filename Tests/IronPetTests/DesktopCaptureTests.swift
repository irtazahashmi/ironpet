import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A capturer that records what it was asked for and hands back a fixed picture.
final class FakeCapturer: DesktopCapturer {
    var windowCalls: [(id: UInt32, pid: Int32, plan: DesktopCapturePlan)] = []
    var displayCalls: [(id: UInt32, plan: DesktopCapturePlan)] = []
    var image: DesktopCapturedImage? = DesktopCapturedImage(png: Data([0x89, 0x50, 0x4E, 0x47, 1]), preview: Data([0x89, 0x50, 0x4E, 0x47, 2]),
                                                            pixelWidth: 800, pixelHeight: 600)
    var calls: Int { windowCalls.count + displayCalls.count }

    func captureWindow(id: UInt32, pid: Int32, plan: DesktopCapturePlan) -> DesktopCapturedImage? {
        windowCalls.append((id, pid, plan))
        return image
    }

    func captureDisplay(id: UInt32, plan: DesktopCapturePlan) -> DesktopCapturedImage? {
        displayCalls.append((id, plan))
        return image
    }
}

final class FakeClipboard: DesktopClipboard {
    var puts: [Data] = []
    var files: [URL] = []
    var restores = 0
    var accepts = true
    func put(png: Data) -> Bool {
        guard accepts else { return false }
        puts.append(png)
        return true
    }
    func put(file: URL) -> Bool {
        guard accepts else { return false }
        files.append(file)
        return true
    }
    func restoreIfUnchanged() { restores += 1 }
}

/// The `capture` tool on the synthetic app: the service takes the picture through a fake capturer and clipboard, so no screen is touched.
@MainActor
final class DesktopCaptureTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var screen: ServiceDesktopScreen!
    var capturer: FakeCapturer!
    var clipboard: FakeClipboard!
    var files: DesktopCaptureFiles!
    var records: [DesktopActionRecord] = []
    var approvals: [DesktopApproval] = []
    var folder: URL!

    let windowFrame = DesktopRect(x: 0, y: 0, width: 800, height: 600)
    let chart = FakeEl(AXNode(role: "Image", description: "Revenue chart"))
    let tiny = FakeEl(AXNode(role: "Group", description: "Dot"))
    let outside = FakeEl(AXNode(role: "Group", description: "Offscreen"))
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let send = FakeEl(AXNode(role: "Button", title: "Send"), actions: ["AXPress"])
    let display = DesktopDisplay(id: 1, frame: DesktopRect(x: 0, y: 0, width: 1600, height: 1000), scale: 2)

    override func setUp() async throws {
        try await super.setUp()
        chart.frame = DesktopRect(x: 100, y: 50, width: 400, height: 300)
        tiny.frame = DesktopRect(x: 10, y: 10, width: 2, height: 2)
        outside.frame = DesktopRect(x: 900, y: 700, width: 100, height: 100)
        secret.frame = DesktopRect(x: 150, y: 400, width: 200, height: 30)
        send.frame = DesktopRect(x: 600, y: 500, width: 80, height: 30)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [chart, tiny, outside, secret, send])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        ax.displayList = [display]
        privacy = CapturePrivacy()
        capturer = FakeCapturer()
        clipboard = FakeClipboard()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-capture-test-\(UUID().uuidString)", isDirectory: true)
        files = DesktopCaptureFiles(directory: folder)
        records = []
        approvals = []
        screen = ServiceDesktopScreen(service: makeService(), launcher: FakeLauncher())
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    func makeService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { [unowned self] request in approvals.append(request); return false }
        deps.record = { [unowned self] in records.append($0) }
        deps.capturer = capturer
        deps.clipboard = clipboard
        deps.captureFiles = files
        deps.ownBundleId = "com.ironpet.app"
        service = DesktopService(deps)
        return service
    }

    private func capture(_ target: DesktopCaptureRequest.Target, to: DesktopCaptureRequest.Destination = .clipboard, label: String = "chart") async
        -> Result<DesktopCaptured, DesktopCaptureFailure> {
        await service.capture(DesktopCaptureRequest(target: target, destination: to, label: label))
    }

    private func refusal(_ result: Result<DesktopCaptured, DesktopCaptureFailure>, file: StaticString = #filePath, line: UInt = #line) -> DesktopCaptureFailure {
        guard case .failure(let failure) = result else { XCTFail("expected a refusal", file: file, line: line); return DesktopCaptureFailure("") }
        return failure
    }

    private func elementRef(_ label: String) async throws -> String {
        guard case .success(let front) = await service.readFront() else { throw XCTSkip("no read") }
        func find(_ node: AXNode) -> String? {
            if node.description == label || node.title == label { return node.ref }
            for child in node.children { if let hit = find(child) { return hit } }
            return nil
        }
        return try XCTUnwrap(find(front.tree), "no \(label) in the tree")
    }

    private func ref(_ app: CaptureApp, _ title: String, id: UInt32, frame: DesktopRect) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: frame, displayID: 1, isFront: false)
    }

    /// A screenshot of display 1 at 800 by 500 pixels, so a pixel is two points.
    private var displayMap: DesktopShotMap { DesktopShotMap(pixelWidth: 800, pixelHeight: 500, window: display.frame)! }

    private func region(app: String? = nil) -> DesktopCaptureRequest.Target {
        .region(pixels: DesktopRect(x: 100, y: 100, width: 200, height: 100), map: displayMap, app: app, window: nil)
    }

    private func assertNothingSentOrPosted(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(ax.performed.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.mouseEvents.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.typed.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.sets.isEmpty, file: file, line: line)
        XCTAssertTrue(approvals.isEmpty, file: file, line: line)
    }

    // MARK: S1 an element

    func testAnElementIsCroppedToItsFrameAndItsPngGoesOnTheClipboard() async throws {
        let ref = try await elementRef("Revenue chart")
        guard case .success(let captured) = await capture(.element(ref: ref)) else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.windowCalls.count, 1)
        let plan = try XCTUnwrap(capturer.windowCalls.first?.plan)
        XCTAssertEqual(plan.frame, windowFrame)
        XCTAssertEqual(plan.crop, chart.frame)
        XCTAssertEqual(capturer.windowCalls.first?.id, 77)
        XCTAssertEqual(clipboard.puts, [capturer.image!.png])
        XCTAssertTrue(captured.onClipboard)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: captured.path)), capturer.image!.png)
        // On a picture of the window at twice the points, the crop is the element's frame doubled.
        let pixels = DesktopCaptureGeometry.pixels(of: plan.crop, in: plan.frame, imageWidth: 1600, imageHeight: 1200)
        XCTAssertEqual(pixels?.x, 200); XCTAssertEqual(pixels?.y, 100); XCTAssertEqual(pixels?.width, 800); XCTAssertEqual(pixels?.height, 600)
        assertNothingSentOrPosted()
        XCTAssertEqual(records.last?.action, "capture")
        XCTAssertEqual(records.last?.outcome, .done)
        XCTAssertEqual(records.last?.name, "")
    }

    func testToFileKeepsTheClipboardAlone() async throws {
        let ref = try await elementRef("Revenue chart")
        guard case .success(let captured) = await capture(.element(ref: ref), to: .file) else { return XCTFail("not captured") }
        XCTAssertTrue(clipboard.puts.isEmpty)
        XCTAssertFalse(captured.onClipboard)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.path))
        XCTAssertTrue(URL(fileURLWithPath: captured.path).lastPathComponent.hasSuffix("-chart.png"))
    }

    func testTheFrontWindowIsTheDefaultAndIsTakenWhole() async throws {
        guard case .success = await capture(.front(app: "com.example.notes"), label: "") else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.windowCalls.first?.plan.crop, windowFrame)
        XCTAssertEqual(capturer.windowCalls.first?.pid, 4242)
    }

    func testAnElementTooSmallOrOutsideTheWindowIsNotCaptured() async throws {
        let small = try await elementRef("Dot")
        let smallResult = await capture(.element(ref: small))
        XCTAssertFalse(refusal(smallResult).message.isEmpty)
        let far = try await elementRef("Offscreen")
        let farResult = await capture(.element(ref: far))
        XCTAssertFalse(refusal(farResult).message.isEmpty)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testAnUnknownRefIsNotCaptured() async {
        let failure = refusal(await capture(.element(ref: "nope")))
        XCTAssertFalse(failure.refused)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testAFailedPictureIsAFailureAndLeavesNoFile() async throws {
        capturer.image = nil
        let failure = refusal(await capture(.front(app: "com.example.notes")))
        XCTAssertFalse(failure.refused)
        XCTAssertTrue(files.list().isEmpty)
        XCTAssertTrue(clipboard.puts.isEmpty)
    }

    func testNoScreenRecordingIsAFailureBeforeAnyPicture() async {
        ax.recording = false
        _ = refusal(await capture(.front(app: "com.example.notes")))
        XCTAssertEqual(capturer.calls, 0)
    }

    // MARK: S2 a region over refused windows

    func testARegionOverAnExcludedAppIsRefusedWithoutNamingIt() async {
        privacy.setExcluded(["com.hush.notes"])
        let hush = CaptureApp(bundleId: "com.hush.notes", name: "Hush Notes", pid: 900)
        ax.windowRefs = [ref(hush, "Plans", id: 5, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        let failure = refusal(await capture(region()))
        XCTAssertTrue(failure.refused)
        XCTAssertFalse(failure.message.contains("Hush"))
        XCTAssertFalse(failure.message.contains("com.hush"))
        XCTAssertEqual(capturer.calls, 0)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testARegionOverAPasswordManagerOrAPrivateWindowIsRefused() async {
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "Vault", pid: 901)
        ax.windowRefs = [ref(vault, "Items", id: 6, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        var failure = refusal(await capture(region()))
        XCTAssertTrue(failure.refused)
        XCTAssertTrue(failure.message.contains("password manager"), failure.message)
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Browser", pid: 902)
        ax.windowRefs = [ref(browser, "Tab (Incognito)", id: 7, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        failure = refusal(await capture(region()))
        XCTAssertTrue(failure.message.contains("private browser window"), failure.message)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testARegionThatMissesTheRefusedWindowIsTaken() async {
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "Vault", pid: 901)
        ax.windowRefs = [ref(vault, "Items", id: 6, frame: DesktopRect(x: 1000, y: 700, width: 300, height: 200))]
        guard case .success = await capture(region()) else { return XCTFail("not captured") }
        // 100,100 in pixels of an 800 by 500 picture of a 1600 by 1000 display is 200,200 points, and 200 by 100 pixels is 400 by 200.
        XCTAssertEqual(capturer.displayCalls.first?.plan.crop, DesktopRect(x: 200, y: 200, width: 400, height: 200))
        XCTAssertEqual(capturer.displayCalls.first?.id, 1)
        XCTAssertEqual(capturer.displayCalls.first?.plan.frame, display.frame)
    }

    func testIronpetsOwnWindowsOverTheRegionAreNotAReasonToRefuse() async {
        let own = CaptureApp(bundleId: "com.ironpet.app", name: "ironpet", pid: 1)
        ax.windowRefs = [ref(own, "Pill", id: 8, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        guard case .success = await capture(region()) else { return XCTFail("the pill is left out of the picture, so it must not refuse") }
        XCTAssertEqual(capturer.displayCalls.count, 1)
    }

    func testTooManyWindowsOverTheRegionAreRefused() async {
        var refs: [DesktopWindowRef] = []
        var others: [(app: CaptureApp, windows: [DesktopWindowInfo])] = []
        for index in 0..<5 {
            let app = CaptureApp(bundleId: "com.example.app\(index)", name: "App\(index)", pid: Int32(2000 + index))
            let element = FakeEl(AXNode(role: "Window", title: "W\(index)"))
            element.frame = DesktopRect(x: 300, y: 250, width: 300, height: 200)
            others.append((app, [DesktopWindowInfo(title: "W\(index)", windowID: UInt32(100 + index), focused: true, element: element)]))
            refs.append(ref(app, "W\(index)", id: UInt32(100 + index), frame: DesktopRect(x: 300, y: 250, width: 300, height: 200)))
        }
        ax.otherApps = others
        ax.windowRefs = refs
        let failure = refusal(await capture(region()))
        XCTAssertTrue(failure.message.contains("too many windows"), failure.message)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testAWindowThatCannotBeReadMayHoldAPasswordSoNothingIsTaken() async {
        let other = CaptureApp(bundleId: "com.example.slow", name: "Slow", pid: 910)
        let element = FakeEl(AXNode(role: "Window", title: "Slow"))
        element.frame = DesktopRect(x: 300, y: 250, width: 300, height: 200)
        element.gone = true
        ax.otherApps = [(other, [DesktopWindowInfo(title: "Slow", windowID: 120, focused: true, element: element)])]
        ax.windowRefs = [ref(other, "Slow", id: 120, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        // The fake reads a gone window as its own root, so make the read itself fail.
        ax.noRead = true
        _ = refusal(await capture(region()))
        XCTAssertEqual(capturer.calls, 0)
    }

    func testARegionOfAWindowScreenshotCropsThatWindow() async throws {
        let map = DesktopShotMap(pixelWidth: 400, pixelHeight: 300, window: windowFrame)!
        let target = DesktopCaptureRequest.Target.region(pixels: DesktopRect(x: 50, y: 25, width: 100, height: 100), map: map, app: "com.example.notes", window: "Draft")
        guard case .success = await capture(target) else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.windowCalls.first?.plan.crop, DesktopRect(x: 100, y: 50, width: 200, height: 200))
        XCTAssertEqual(capturer.displayCalls.count, 0)
    }

    func testAMovedWindowIsNotCroppedByAnOldScreenshot() async {
        let map = DesktopShotMap(pixelWidth: 400, pixelHeight: 300, window: DesktopRect(x: 300, y: 0, width: 800, height: 600))!
        let target = DesktopCaptureRequest.Target.region(pixels: DesktopRect(x: 50, y: 25, width: 100, height: 100), map: map, app: "com.example.notes", window: nil)
        let failure = refusal(await capture(target))
        XCTAssertTrue(failure.message.contains("moved"), failure.message)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testARegionUnderFourPixelsIsNotCaptured() async {
        let target = DesktopCaptureRequest.Target.region(pixels: DesktopRect(x: 10, y: 10, width: 3, height: 50), map: displayMap, app: nil, window: nil)
        _ = refusal(await capture(target))
        XCTAssertEqual(capturer.calls, 0)
    }

    // MARK: S3 paused and locked

    func testPausedCapturesNothingInAnyForm() async throws {
        let ref = try await elementRef("Revenue chart")
        privacy.pause(for: 600)
        let listing = DesktopWindowListing(handle: 1, app: "Notes", bundleId: "com.example.notes", title: "Draft", display: 1, front: true, windowID: 77, pid: 4242)
        for target in [DesktopCaptureRequest.Target.front(app: "com.example.notes"), .element(ref: ref), .window(listing), region()] {
            let failure = refusal(await capture(target))
            XCTAssertTrue(failure.refused)
            XCTAssertTrue(failure.message.contains("paused"), failure.message)
        }
        XCTAssertEqual(capturer.calls, 0)
        XCTAssertTrue(clipboard.puts.isEmpty)
    }

    func testALockedScreenCapturesNothing() async {
        privacy.setScreenLocked(true)
        let failure = refusal(await capture(region()))
        XCTAssertTrue(failure.message.contains("locked"), failure.message)
        XCTAssertEqual(capturer.calls, 0)
    }

    // MARK: S4 the target window

    func testAnExcludedAppsWindowAndElementAreRefusedInTheWordsOfTheOtherTools() async throws {
        let ref = try await elementRef("Revenue chart")
        privacy.setExcluded(["com.example.notes"])
        let listing = DesktopWindowListing(handle: 1, app: "Notes", bundleId: "com.example.notes", title: "Draft", display: 1, front: true, windowID: 77, pid: 4242)
        for target in [DesktopCaptureRequest.Target.front(app: "com.example.notes"), .element(ref: ref), .window(listing)] {
            let failure = refusal(await capture(target))
            XCTAssertTrue(failure.refused)
            XCTAssertTrue(failure.message.hasPrefix("ironpet does not read or act on"), failure.message)
        }
        XCTAssertEqual(capturer.calls, 0)
    }

    func testAPasswordManagerWindowIsRefused() async {
        ax.app = CaptureApp(bundleId: "com.1password.1password", name: "Vault", pid: 4242)
        let failure = refusal(await capture(.front(app: "com.1password.1password")))
        XCTAssertTrue(failure.refused)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testAPrivateBrowserWindowIsRefused() async {
        ax.app = CaptureApp(bundleId: "com.google.Chrome", name: "Browser", pid: 4242)
        ax.windowTitle = "News (Incognito)"
        let failure = refusal(await capture(.front(app: "com.google.Chrome")))
        XCTAssertEqual(failure.message, "ironpet does not read or act on a private browser window.")
        XCTAssertEqual(capturer.calls, 0)
    }

    // MARK: S5 password fields

    func testAPasswordFieldInsideTheCropIsPaintedBlack() async throws {
        guard case .success = await capture(.front(app: "com.example.notes")) else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.windowCalls.first?.plan.blanking, [secret.frame!])
    }

    func testAPasswordFieldOutsideTheCropIsNotInTheBlanking() async throws {
        let ref = try await elementRef("Revenue chart")
        guard case .success = await capture(.element(ref: ref)) else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.windowCalls.first?.plan.blanking, [])
    }

    func testAPasswordFieldInAnotherWindowOfARegionIsPaintedBlack() async throws {
        ax.windowRefs = [ref(ax.app, "Draft", id: 77, frame: windowFrame)]
        guard case .success = await capture(DesktopCaptureRequest.Target.region(pixels: DesktopRect(x: 50, y: 150, width: 200, height: 100), map: displayMap, app: nil, window: nil))
        else { return XCTFail("not captured") }
        XCTAssertEqual(capturer.displayCalls.first?.plan.blanking, [DesktopCaptureGeometry.intersection(secret.frame!, capturer.displayCalls.first!.plan.crop)!])
    }

    func testAPasswordFieldItselfIsNeverCaptured() async throws {
        let found = await secureRef()
        let ref = try XCTUnwrap(found)
        let failure = refusal(await capture(.element(ref: ref)))
        XCTAssertTrue(failure.refused)
        XCTAssertEqual(capturer.calls, 0)
    }

    private func secureRef() async -> String? {
        guard case .success(let front) = await service.readFront() else { return nil }
        func find(_ node: AXNode) -> String? {
            if node.isSecure { return node.ref }
            for child in node.children { if let hit = find(child) { return hit } }
            return nil
        }
        return find(front.tree)
    }

    // MARK: S6 ironpet's own windows

    func testIronpetsOwnWindowsAreRefusedAsATarget() async {
        ax.app = CaptureApp(bundleId: "com.ironpet.app", name: "ironpet", pid: 4242)
        let failure = refusal(await capture(.front(app: "com.ironpet.app")))
        XCTAssertEqual(failure.message, "ironpet does not operate its own windows.")
        XCTAssertEqual(capturer.calls, 0)
    }

    // MARK: Through the screen and the agent's tool

    private func run(_ args: [String: Any]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: "capture", args: args), approved: false) { _ in XCTFail("capture asks nothing"); return false }
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains(label) }, "no \(label) in \(text)")
        return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
    }

    func testTheToolCapturesAnElementByIdAndGivesTheModelASmallCopy() async throws {
        let tree = await screen.readTree()
        let result = await run(["id": try id("Revenue chart", in: tree.text), "label": "chart"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.image, capturer.image?.preview)
        XCTAssertEqual(result.captured?.line, "Captured the chart")
        XCTAssertEqual(result.captured?.thumbnail, capturer.image?.preview)
        XCTAssertTrue(result.text.contains("cmd+v"))
        XCTAssertTrue(result.text.contains(folder.path), result.text)
        XCTAssertEqual(clipboard.puts.count, 1)
    }

    func testTheToolRefusesAnIdFromAnotherWindow() async throws {
        _ = await screen.readTree()
        let result = await run(["id": 9999])
        XCTAssertTrue(result.isError)
        XCTAssertNil(result.captured)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testARefusalCarriesTheLineForThePill() async throws {
        privacy.pause(for: 60)
        let result = await run([:])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.captured?.line, "Not captured: Capture is paused, so nothing was captured.")
        XCTAssertNil(result.captured?.thumbnail)
    }

    func testARegionNeedsAScreenshotFirst() async {
        let result = await run(["x": 1, "y": 1, "width": 50, "height": 50])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("screenshot"), result.text)
        let partial = await run(["x": 1, "y": 1])
        XCTAssertTrue(partial.text.contains("together"), partial.text)
    }

    func testToMustBeClipboardOrFile() async {
        let result = await run(["to": "printer"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(capturer.calls, 0)
    }

    func testTheClipboardIsPutBackWhenTheRequestEnds() async {
        _ = await run([:])
        XCTAssertEqual(clipboard.restores, 0, "the agent may paste after the capture, so nothing is restored yet")
        await screen.finish()
        XCTAssertEqual(clipboard.restores, 1)
    }

    // MARK: S10 the pill

    func testThePillModelHoldsTheCaptureAndDrawsItAtMost120PointsWide() {
        let model = DesktopAgentPillModel()
        XCTAssertNil(model.captured)
        model.captured = DesktopCapturePreview(thumbnail: Data([1]), line: "Captured the chart")
        XCTAssertEqual(model.captured?.line, "Captured the chart")
        model.captured = nil
        XCTAssertNil(model.captured)
        XCTAssertEqual(DesktopAgentPillModel.thumbnailSize(pixelWidth: 800, pixelHeight: 400), CGSize(width: 120, height: 60))
        XCTAssertEqual(DesktopAgentPillModel.thumbnailSize(pixelWidth: 60, pixelHeight: 30), CGSize(width: 60, height: 30))
    }

    // MARK: The Mac adapters

    private func solid(width: Int, height: Int, red: UInt8) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: CGFloat(red) / 255, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func pixel(_ png: Data, x: Int, y: Int) throws -> [Int] {
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [Int((color.redComponent * 255).rounded()), Int((color.greenComponent * 255).rounded()), Int((color.blueComponent * 255).rounded())]
    }

    func testTheAdapterCropsAndPaintsTheBlankingRectBlack() throws {
        // A 200 by 100 point window drawn at 2 pixels per point. The crop is 100 by 50 points, with a field at 20,10 of 40 by 20 points.
        let image = solid(width: 400, height: 200, red: 255)
        let plan = DesktopCapturePlan(frame: DesktopRect(x: 0, y: 0, width: 200, height: 100), crop: DesktopRect(x: 50, y: 25, width: 100, height: 50),
                                      blanking: [DesktopRect(x: 70, y: 35, width: 40, height: 20)])
        let made = try XCTUnwrap(DesktopImageCrop.make(image, plan: plan))
        XCTAssertEqual(made.pixelWidth, 200)
        XCTAssertEqual(made.pixelHeight, 100)
        // The field is at 40,20 pixels of the crop and 80 by 40 pixels large.
        XCTAssertEqual(try pixel(made.png, x: 41, y: 21), [0, 0, 0])
        XCTAssertEqual(try pixel(made.png, x: 118, y: 58), [0, 0, 0])
        XCTAssertEqual(try pixel(made.png, x: 10, y: 10), [255, 255, 255])
        XCTAssertEqual(try pixel(made.png, x: 130, y: 70), [255, 255, 255])
        XCTAssertEqual(try pixel(made.png, x: 41, y: 70), [255, 255, 255])
    }

    func testTheAdapterKeepsTheLongEdgeOfThePreviewAt800() throws {
        let image = solid(width: 2000, height: 1000, red: 255)
        let plan = DesktopCapturePlan(frame: DesktopRect(x: 0, y: 0, width: 1000, height: 500), crop: DesktopRect(x: 0, y: 0, width: 1000, height: 500))
        let made = try XCTUnwrap(DesktopImageCrop.make(image, plan: plan))
        XCTAssertEqual(made.pixelWidth, 2000)
        let preview = try XCTUnwrap(NSBitmapImageRep(data: made.preview))
        XCTAssertEqual(preview.pixelsWide, 800)
        XCTAssertEqual(preview.pixelsHigh, 400)
    }

    func testTheAdapterShrinksAPictureOver4096OnItsLongEdge() throws {
        let image = solid(width: 5000, height: 1000, red: 255)
        let plan = DesktopCapturePlan(frame: DesktopRect(x: 0, y: 0, width: 5000, height: 1000), crop: DesktopRect(x: 0, y: 0, width: 5000, height: 1000))
        let made = try XCTUnwrap(DesktopImageCrop.make(image, plan: plan))
        XCTAssertEqual(made.pixelWidth, 4096)
        XCTAssertEqual(made.pixelHeight, 819)
    }

    // MARK: S7 the clipboard

    private func board() -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("ironpet-capture-test-\(UUID().uuidString)"))
        addTeardownBlock { board.releaseGlobally() }
        return board
    }

    private func smallPNG() throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: solid(width: 8, height: 8, red: 255)).representation(using: .png, properties: [:]))
    }

    func testTheClipboardHoldsAPngAndATiffAndTheOldTextComesBack() throws {
        let board = board()
        board.clearContents()
        board.setString("my note", forType: .string)
        let adapter = LiveDesktopClipboard(board: board)
        XCTAssertTrue(adapter.put(png: try smallPNG()))
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertNotNil(board.data(forType: .tiff))
        XCTAssertNil(board.string(forType: .string))
        adapter.restoreIfUnchanged()
        XCTAssertEqual(board.string(forType: .string), "my note")
        XCTAssertNil(board.data(forType: .png))
    }

    func testTwoCapturesStillRestoreTheFirstContents() throws {
        let board = board()
        board.clearContents()
        board.setString("my note", forType: .string)
        let adapter = LiveDesktopClipboard(board: board)
        _ = adapter.put(png: try smallPNG())
        _ = adapter.put(png: try smallPNG())
        adapter.restoreIfUnchanged()
        XCTAssertEqual(board.string(forType: .string), "my note")
    }

    func testTheClipboardHoldsAFileUrlForAVideoAndTheOldTextComesBack() throws {
        let board = board()
        board.clearContents()
        board.setString("my note", forType: .string)
        let adapter = LiveDesktopClipboard(board: board)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("capture-test-\(UUID().uuidString).mp4")
        XCTAssertTrue(adapter.put(file: file))
        XCTAssertEqual(board.data(forType: .fileURL).flatMap { URL(dataRepresentation: $0, relativeTo: nil)?.path }, file.path)
        XCTAssertNil(board.string(forType: .string))
        adapter.restoreIfUnchanged()
        XCTAssertEqual(board.string(forType: .string), "my note")
        XCTAssertNil(board.data(forType: .fileURL))
    }

    func testSomethingElseWrittenAfterTheCaptureIsLeftAlone() throws {
        let board = board()
        board.clearContents()
        board.setString("my note", forType: .string)
        let adapter = LiveDesktopClipboard(board: board)
        _ = adapter.put(png: try smallPNG())
        board.clearContents()
        board.setString("something the user copied", forType: .string)
        adapter.restoreIfUnchanged()
        XCTAssertEqual(board.string(forType: .string), "something the user copied")
    }

    func testRestoringWithoutACaptureChangesNothing() {
        let board = board()
        board.clearContents()
        board.setString("my note", forType: .string)
        LiveDesktopClipboard(board: board).restoreIfUnchanged()
        XCTAssertEqual(board.string(forType: .string), "my note")
    }
}
