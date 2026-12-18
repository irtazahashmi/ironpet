import CoreGraphics
import XCTest
@testable import IronPet
@testable import IronPetCore

private final class FakeFeed: DesktopScreenFeed {
    var granted = true
    var takes: [(display: UInt32, width: Int, height: Int, blanking: [DesktopRect])] = []
    var started = 0
    var ended = 0
    func take(display: UInt32, width: Int, height: Int, blanking: [DesktopRect]) -> DesktopPicture? {
        takes.append((display, width, height, blanking))
        return DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: width, height: height)
    }
    var regions: [(display: UInt32, rect: DesktopRect, blanking: [DesktopRect])] = []
    func takeRegion(display: UInt32, rect: DesktopRect, longEdge: Int, blanking: [DesktopRect]) -> DesktopPicture? {
        regions.append((display, rect, blanking))
        return DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: Int(rect.width), height: Int(rect.height))
    }
    /// When set, the next frames `takeFrame` gives, in order (nil is a frame the stream did not finish); the last one repeats.
    var frames: [DesktopFrameShot?]?
    var frameSources: [DesktopFrameSource] = []
    func takeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], source: DesktopFrameSource) -> DesktopFrameShot? {
        frameSources.append(source)
        guard var list = frames else {
            return take(display: display, width: width, height: height, blanking: blanking).map { DesktopFrameShot(picture: $0) }
        }
        let next = list.count > 1 ? list.removeFirst() : list[0]
        frames = list
        return next
    }
    var print: DesktopPixelPrint?
    func latestPrint(display: UInt32) -> DesktopPixelPrint? { print }
    /// When the newest stream frame was captured, by call: the last one repeats. Nil is a feed that cannot stamp.
    var frameTimes: [Date?] = []
    var frameTimeAsked = 0
    func newestFrameTime(display: UInt32) -> Date? {
        defer { frameTimeAsked += 1 }
        guard !frameTimes.isEmpty else { return nil }
        return frameTimes[min(frameTimeAsked, frameTimes.count - 1)]
    }
    func taskStarted() { started += 1 }
    func taskEnded() { ended += 1 }
}

/// The current screen on the synthetic Mac: which display is pictured and what is painted over (S142), and `element_at` (S143).
@MainActor
final class DesktopScreenPictureServiceTests: XCTestCase {
    private var ax: FakeAX!
    private var feed: FakeFeed!
    private var service: DesktopService!
    private var screen: ServiceDesktopScreen!
    private var privacy: CapturePrivacy!
    private var enabled = true
    private var search: FakeEl!
    private var password: FakeEl!

    private let safari = CaptureApp(bundleId: "com.example.player", name: "Safari", pid: 4242)
    private let vault = CaptureApp(bundleId: "com.example.vault", name: "Vault", pid: 99)

    override func setUp() async throws {
        search = FakeEl(AXNode(role: "Button", title: "Search"), actions: ["AXPress"])
        search.frame = DesktopRect(x: 700, y: 90, width: 40, height: 18)
        password = FakeEl(AXNode(role: "SecureTextField", title: "Password", value: "hunter2"))
        password.frame = DesktopRect(x: 100, y: 200, width: 300, height: 30)
        let window = FakeEl(AXNode(role: "Window", title: "YouTube"), [search, password])
        window.frame = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        ax = FakeAX(window: window)
        ax.app = safari
        ax.windowTitle = "YouTube"
        ax.displayList = [DesktopDisplay(id: 1, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), scale: 2),
                          DesktopDisplay(id: 2, frame: DesktopRect(x: -1920, y: -300, width: 1920, height: 1080), scale: 1)]
        ax.otherApps = [(vault, [DesktopWindowInfo(title: "Vault", windowID: 30, focused: true, element: FakeEl(AXNode(role: "Window", title: "Vault")))])]
        ax.windowRefs = [DesktopWindowRef(app: safari, title: "YouTube", windowID: 77, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: true),
                         DesktopWindowRef(app: vault, title: "Vault", windowID: 30, frame: DesktopRect(x: 100, y: 100, width: 400, height: 300), displayID: 1, isFront: false)]
        feed = FakeFeed()
        privacy = CapturePrivacy()
        enabled = true
        service = makeService()
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
    }

    private func makeService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { [unowned self] in enabled }
        deps.approve = { _ in false }
        deps.screenFeed = feed
        return DesktopService(deps)
    }

    // MARK: S142

    func testThePictureIsOfTheDisplayThatHoldsTheFrontWindowAtThePictureSize() async throws {
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes.count, 1)
        XCTAssertEqual(feed.takes[0].display, 1)
        XCTAssertEqual(feed.takes[0].width, 1280)
        XCTAssertEqual(feed.takes[0].height, 800)
        XCTAssertEqual(shot.map.displayNumber, 1)
        XCTAssertEqual(shot.map.displayCount, 2)
        XCTAssertEqual(shot.frontApp, "Safari")
        XCTAssertEqual(shot.frontWindow, "YouTube")
    }

    func testAFrontWindowOnTheSecondDisplayPicturesThatDisplay() async throws {
        ax.windowRefs[0].frame = DesktopRect(x: -1900, y: -200, width: 1000, height: 700)
        (ax.window as FakeEl).frame = DesktopRect(x: -1900, y: -200, width: 1000, height: 700)
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes[0].display, 2)
        XCTAssertEqual(shot.map.displayNumber, 2)
        XCTAssertEqual(feed.takes[0].height, 720)
    }

    func testWithNoFrontWindowThePointerDisplayIsUsedThenTheFirst() async throws {
        ax.noWindows = true
        ax.pointer.current = DesktopPoint(x: -500, y: 100)
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes[0].display, 2)
        ax.pointer.current = DesktopPoint(x: 99_999, y: 99_999)
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes[1].display, 1)
    }

    func testRefusedWindowsAndPasswordFieldsAreBlankedAsPixelRects() async throws {
        privacy.setExcluded(["com.example.vault"])
        _ = try await service.screenPicture().get()
        let blanking = feed.takes[0].blanking
        XCTAssertTrue(blanking.contains(DesktopRect(x: 88, y: 88, width: 357, height: 268)), "the excluded app's window: \(blanking)")
        XCTAssertTrue(blanking.contains(DesktopRect(x: 88, y: 177, width: 268, height: 28)), "the password field: \(blanking)")
        XCTAssertEqual(blanking.count, 2)
    }

    // MARK: S264

    func testAFrontWindowWhoseReadFailsOnceIsReadAgainAndNotPainted() async throws {
        ax.readFailures = 1
        let shot = try await service.screenPicture().get()
        XCTAssertFalse(feed.takes[0].blanking.contains(DesktopRect(x: 0, y: 0, width: 1280, height: 800)),
                       "the front window was painted black after one failed read: \(feed.takes[0].blanking)")
        XCTAssertTrue(shot.notes.isEmpty)
        XCTAssertTrue(shot.log.isEmpty)
    }

    func testAFrontWindowThatStaysUnreadIsPaintedAndNamed() async throws {
        ax.readFailures = 2
        let shot = try await service.screenPicture().get()
        let failure = "could not read Safari's window. It may have closed, or it answers too slowly."
        XCTAssertTrue(feed.takes[0].blanking.contains(DesktopRect(x: 0, y: 0, width: 1280, height: 800)), "\(feed.takes[0].blanking)")
        XCTAssertEqual(shot.notes, ["The front window (Safari) could not be read, so it is hidden in the picture: \(failure)"])
        XCTAssertEqual(shot.log, ["Front window not read, hidden in the picture: \(failure)"])
    }

    func testTheRetryWaitsBeforeItReadsAgain() async throws {
        var waits: [TimeInterval] = []
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { waits.append($0) }
        ax.readFailures = 1
        _ = try await DesktopService(deps).screenPicture().get()
        XCTAssertEqual(waits, [0.3])
        XCTAssertEqual(ax.reads, 2)
    }

    // MARK: S265

    func testTheBlockNamesWhatPrivacySettingsHide() async throws {
        privacy.setExcluded(["com.example.vault"])
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(shot.notes, ["Parts of the screen are hidden by your privacy settings: Vault."])
    }

    func testAPrivateWindowIsNamedAsOneAndAProtectedAppWithoutItsName() {
        let privateWindow = DesktopWindowRef(app: CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 11), title: "Private Browsing", windowID: 5, frame: DesktopRect(x: 0, y: 0, width: 1, height: 1), displayID: 1, isFront: false)
        let manager = DesktopWindowRef(app: CaptureApp(bundleId: "com.1password.1password", name: "1Password", pid: 7), title: "Vault", windowID: 6,
                                       frame: DesktopRect(x: 0, y: 0, width: 1, height: 1), displayID: 1, isFront: false)
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        let line = DesktopService.hiddenByPrivacyLine([privateWindow, manager], deps: deps)
        XCTAssertEqual(line, "Parts of the screen are hidden by your privacy settings: a private window, a protected app.")
        XCTAssertFalse(line?.contains("1Password") ?? true)
    }

    // MARK: S263 through the service

    private func blankPrint() -> DesktopPixelPrint { DesktopPixelPrint(width: 32, height: 32, cells: [UInt8](repeating: 0, count: 1024)) }

    func testABlankFrameIsDroppedAndTheRetakeIsSent() async throws {
        var cells = [UInt8](repeating: 30, count: 1024)
        for index in stride(from: 0, to: 1024, by: 5) { cells[index] = 220 }
        let good = DesktopFrameShot(picture: DesktopPicture(data: Data([9]), mediaType: "image/jpeg", width: 1280, height: 800),
                                    print: DesktopPixelPrint(width: 32, height: 32, cells: cells))
        feed.frames = [DesktopFrameShot(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), print: blankPrint()), good]
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        let shot = try await DesktopService(deps).screenPicture().get()
        XCTAssertEqual(shot.picture.data, Data([9]))
        XCTAssertEqual(shot.log, ["Dropped a blank screen frame (reason: blank), retake 1"])
    }

    func testWhenNoCaptureIsUsableTheBlockCarriesTheWindowsTextAndNeverSaysBlack() async throws {
        feed.frames = [DesktopFrameShot(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), print: blankPrint())]
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        let service = DesktopService(deps)
        let screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
        let tree = DesktopTree(text: "Window Calendar\n  Gym, Saturday 19 December 12:30", count: 2)
        let block = await screen.screenBlock(settle: .first, listOn: false, tree: tree)
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains("No usable picture this step: the capture came back empty."), block.text)
        XCTAssertTrue(block.text.contains("Gym, Saturday 19 December 12:30"), block.text)
        for word in ["black", "unreadable", "Screen Recording"] { XCTAssertFalse(block.text.lowercased().contains(word.lowercased()), "\(word): \(block.text)") }
        XCTAssertEqual(block.log.last, "No usable picture, sent the window's text")
        XCTAssertEqual(feed.frameSources.filter { $0 == .oneShot }.count, 1)
    }

    func testWithoutScreenRecordingNothingIsTaken() async {
        ax.recording = false
        let result = await service.screenPicture()
        guard case .failure(let failure) = result else { return XCTFail("a picture was taken") }
        XCTAssertEqual(failure.message, "Screen Recording access is off")
        XCTAssertTrue(feed.takes.isEmpty)
    }

    func testWithDesktopControlOffItFails() async {
        enabled = false
        let result = await service.screenPicture()
        guard case .failure(let failure) = result else { return XCTFail("a picture was taken") }
        XCTAssertTrue(failure.message.contains("Desktop control is off"))
        XCTAssertTrue(feed.takes.isEmpty)
    }

    func testTheScreenBlockHasTheTextTheListAndThePicture() async throws {
        ax.pointer.current = DesktopPoint(x: 576, y: 270)
        let block = await screen.screenBlock(settle: .settled(after: 0.4), listOn: true)
        XCTAssertNotNil(block.picture)
        XCTAssertEqual(block.picture?.mediaType, "image/jpeg")
        XCTAssertTrue(block.text.hasPrefix("Current screen after your last actions (settled after 0.4 s). Picture of display 1 of 2, 1280x800 pixels."), block.text)
        XCTAssertTrue(block.text.contains("Front: Safari, window \"YouTube\". Pointer at 512,240."), block.text)
        XCTAssertTrue(block.text.contains("button \"Search\" 640,"), block.text)
        XCTAssertTrue(block.text.contains("textfield (password)"), block.text)
        XCTAssertFalse(block.text.contains("hunter2"))
    }

    func testTheScreenBlockWithoutScreenRecordingWorksFromTheElements() async {
        ax.recording = false
        let block = await screen.screenBlock(settle: .first, listOn: true)
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains("No picture: Screen Recording access is off."))
    }

    // MARK: S143

    func testElementAtNamesTheElementAndGivesAnIdPressAccepts() async throws {
        _ = await screen.screenBlock(settle: .first, listOn: true)
        ax.topOwner = { _ in 4242 }
        ax.hitTest = { [unowned self] _ in search }
        // Pixel 640,88 of the 1280 x 800 picture of a 1440 x 900 display is the point 720,99.
        var hit: DesktopPoint?
        ax.hitTest = { [unowned self] point in hit = point; return search }
        let result = await screen.run(DesktopToolCall(id: "1", name: "element_at", args: ["x": 640, "y": 88]))
        XCTAssertEqual(hit, DesktopPoint(x: 720, y: 99))
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("button \"Search\" ["), result.text)
        XCTAssertTrue(result.text.contains("in Safari, from 622,80 to 658,96 in pixels"), result.text)
        let id = try XCTUnwrap(Int(result.text.split(separator: "[")[1].split(separator: "]")[0]))
        let pressed = await screen.run(DesktopToolCall(id: "2", name: "press", args: ["id": id]))
        XCTAssertFalse(pressed.isError, pressed.text)
        XCTAssertEqual(ax.performed.last?.0, "AXPress")
    }

    func testElementAtOnAnotherAppNamesThatApp() async throws {
        _ = await screen.screenBlock(settle: .first, listOn: false)
        let other = FakeEl(AXNode(role: "Button", title: "Lock"), actions: ["AXPress"])
        other.frame = DesktopRect(x: 10, y: 10, width: 20, height: 20)
        ax.otherApps[0].windows = [DesktopWindowInfo(title: "Vault", windowID: 30, focused: true, element: FakeEl(AXNode(role: "Window", title: "Vault"), [other]))]
        ax.topOwner = { _ in 99 }
        ax.hitTest = { _ in other }
        let result = await screen.run(DesktopToolCall(id: "1", name: "element_at", args: ["x": 20, "y": 20]))
        XCTAssertTrue(result.text.contains("in Vault"), result.text)
        XCTAssertTrue(result.text.contains("["), "it has an id: \(result.text)")
    }

    func testElementAtOnAnExcludedAppIsRefusedWithoutAnId() async throws {
        _ = await screen.screenBlock(settle: .first, listOn: false)
        privacy.setExcluded(["com.example.vault"])
        ax.topOwner = { _ in 99 }
        ax.hitTest = { _ in FakeEl(AXNode(role: "Button", title: "Secret")) }
        let result = await screen.run(DesktopToolCall(id: "1", name: "element_at", args: ["x": 20, "y": 20]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("That part of the screen belongs to a window the helper may not read."), result.text)
        XCTAssertFalse(result.text.contains("Secret"))
        XCTAssertFalse(result.text.contains("["))
    }

    func testElementAtOutsideThePictureNamesThePictureSize() async throws {
        _ = await screen.screenBlock(settle: .first, listOn: false)
        let result = await screen.run(DesktopToolCall(id: "1", name: "element_at", args: ["x": 1_500, "y": 10]))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("1280 by 800"), result.text)
    }
    // MARK: S146, S147, S150

    func testAScreenshotRegionGivesACloserLookInPicturePixels() async throws {
        let block = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        XCTAssertNotNil(block.picture)
        let result = await screen.run(DesktopToolCall(name: "screenshot", args: ["region": ["x": 400, "y": 80, "width": 480, "height": 300]]))
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "A closer look at 400,80 to 880,380 of the current screen comes with the next screen. Its pixels are not for click_at: click_at takes pixels of the current screen picture.")
        XCTAssertNotNil(result.image)
        XCTAssertEqual(feed.regions.count, 1)
        // The picture is 1280 x 800 for a 1440 x 900 display, so a pixel is 1.125 points.
        XCTAssertEqual(feed.regions[0].rect.x, 450, accuracy: 0.01)
        XCTAssertEqual(feed.regions[0].rect.width, 540, accuracy: 0.01)
    }

    func testAScreenshotRegionPaintsOverRefusedWindows() async throws {
        privacy.setExcluded(["com.example.vault"])
        _ = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        _ = await screen.run(DesktopToolCall(name: "screenshot", args: ["region": ["x": 0, "y": 0, "width": 640, "height": 400]]))
        XCTAssertTrue(feed.regions[0].blanking.contains(DesktopRect(x: 100, y: 100, width: 400, height: 300)))
    }

    func testAScreenshotRegionNeedsAPictureAndFourNumbers() async {
        let none = await screen.run(DesktopToolCall(name: "screenshot", args: ["region": ["x": 1, "y": 1, "width": 10, "height": 10]]))
        XCTAssertEqual(none.text, "error: " + ServiceDesktopScreen.noPicture)
        _ = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        let partial = await screen.run(DesktopToolCall(name: "screenshot", args: ["region": ["x": 1, "y": 1]]))
        XCTAssertTrue(partial.isError)
        XCTAssertTrue(feed.regions.isEmpty)
    }

    func testThePixelToolsNeedAPictureAndGoThroughItsMap() async throws {
        for name in ["click_at", "hover"] {
            let before = await screen.run(DesktopToolCall(name: name, args: ["x": 640, "y": 400]))
            XCTAssertEqual(before.text, "error: " + ServiceDesktopScreen.noPicture, name)
        }
        let drag = await screen.run(DesktopToolCall(name: "drag", args: ["from_x": 1, "from_y": 1, "to_x": 2, "to_y": 2]))
        XCTAssertEqual(drag.text, "error: " + ServiceDesktopScreen.noPicture)
        _ = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        let target = await screen.target(of: DesktopToolCall(name: "click_at", args: ["x": 640, "y": 400]))
        XCTAssertEqual(target.point, DesktopPoint(x: 720, y: 450), "the middle of a 1440 x 900 display")
    }

    func testTheElementListSettingChangesTheBlockAtTheNextStep() async {
        screen.elementListOn = { true }
        let on = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        XCTAssertTrue(on.text.contains("Elements in the front window"), on.text)
        screen.elementListOn = { false }
        let off = await screen.screenBlock(after: nil, tree: DesktopTree(text: "x", count: 1))
        XCTAssertTrue(off.text.contains("Element list off."), off.text)
        XCTAssertFalse(off.text.contains("Elements in the front window"))
        XCTAssertFalse(off.text.contains("\"Search\""))
    }

    func testTheSettleWatchesThePrintsOfTheStream() async {
        let still = DesktopPixelPrint(width: 2, height: 2, cells: [1, 2, 3, 4])
        feed.print = still
        let result = await screen.settle(stopped: { false })
        XCTAssertEqual(result.first, still)
        if case .settled = result.outcome {} else { XCTFail("\(result.outcome)") }
    }

    // MARK: Part AM, a picture older than the action (S358 to S360, S363)

    private func freshService(sleeps: @escaping (TimeInterval) -> Void = { _ in }) -> (DesktopService, ServiceDesktopScreen) {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = sleeps
        let service = DesktopService(deps)
        return (service, ServiceDesktopScreen(service: service, launcher: FakeLauncher()))
    }

    private func goodShot(_ byte: UInt8) -> DesktopFrameShot {
        var cells = [UInt8](repeating: 30, count: 1024)
        for index in stride(from: 0, to: 1024, by: 5) { cells[index] = 220 }
        return DesktopFrameShot(picture: DesktopPicture(data: Data([byte]), mediaType: "image/jpeg", width: 1280, height: 800),
                                print: DesktopPixelPrint(width: 32, height: 32, cells: cells))
    }

    func testAStreamFrameOlderThanTheActionIsNotTheCurrentScreen() async throws {
        let (service, screen) = freshService()
        let action = Date()
        screen.actionFinished(at: action)
        // The stream's newest frame stays from before the action for the whole wait: the picture must come from a capture of its own.
        feed.frameTimes = [action.addingTimeInterval(-0.4)]
        feed.frames = [goodShot(7)]
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(feed.frameSources.first, .oneShot, "an old stream frame is never shown as the current screen: \(feed.frameSources)")
        XCTAssertEqual(shot.picture.data, Data([7]))
        _ = screen
    }

    func testAStreamFrameThatArrivesWithinTheWaitIsUsedWithoutACapture() async throws {
        var slept = 0.0
        let (service, screen) = freshService { slept += $0 }
        let action = Date()
        screen.actionFinished(at: action)
        // Stale at the first look, fresh at the second.
        feed.frameTimes = [action.addingTimeInterval(-0.4), action.addingTimeInterval(0.1)]
        feed.frames = [goodShot(8)]
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.frameSources.first, .stream)
        XCTAssertGreaterThan(slept, 0)
        XCTAssertLessThanOrEqual(slept, DesktopFrameStamp.wait + 0.0001)
    }

    func testAFreshFrameOrNoActionTakesTheStreamAsBefore() async throws {
        let (service, screen) = freshService()
        feed.frames = [goodShot(1)]
        feed.frameTimes = [Date().addingTimeInterval(-5)]
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.frameSources.first, .stream, "no action ran, so nothing is older than it")
        feed.frameSources = []
        screen.actionFinished(at: Date().addingTimeInterval(-10))
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.frameSources.first, .stream, "the frame is newer than the action")
    }

    func testWhenNoFreshCaptureCanBeMadeTheBlockSaysTheScreenHasNotRefreshedAndCarriesTheText() async throws {
        let (service, screen) = freshService()
        screen.actionFinished(at: Date())
        feed.frameTimes = [Date().addingTimeInterval(-5)]
        feed.frames = [nil]
        let block = await screen.screenBlock(settle: .first, listOn: false, tree: DesktopTree(text: "Window Music\n  Pause", count: 2))
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains(DesktopFrameStamp.notRefreshedText), block.text)
        XCTAssertTrue(block.text.contains("Pause"), "the window's text goes with it: \(block.text)")
        _ = service
    }

    func testTheSettleSamplesACaptureNotTheOldFrameAfterAnAction() async {
        let (service, screen) = freshService()
        screen.actionFinished(at: Date())
        feed.frameTimes = [Date().addingTimeInterval(-3)]
        feed.frames = [goodShot(2)]
        feed.print = DesktopPixelPrint(width: 32, height: 32, cells: [UInt8](repeating: 1, count: 1024))
        let print = await service.screenPrint()
        XCTAssertEqual(print, goodShot(2).print, "a print from before the action cannot say the screen settled")
        XCTAssertEqual(feed.frameSources.last, .oneShot)
    }
}

/// One smoke test of the real stream. It needs Screen Recording access for the test process, so it runs only on a Mac that has it.
@MainActor
final class LiveScreenFeedSmokeTests: XCTestCase {
    func testTheStreamGivesAPictureOfThePictureSize() async throws {
        try CISkip.unlessLocal()
        let feed = LiveScreenFeed()
        try XCTSkipUnless(feed.granted, "Screen Recording access is off for the test process")
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        let size = DesktopPictureMap.pictureSize(display: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height))
        feed.taskStarted()
        defer { feed.taskEnded() }
        let picture = try XCTUnwrap(feed.take(display: id, width: size.width, height: size.height, blanking: []))
        XCTAssertEqual(picture.mediaType, "image/jpeg")
        XCTAssertEqual(picture.width, size.width)
        XCTAssertEqual(picture.height, size.height)
        XCTAssertGreaterThan(picture.data.count, 1_000)
    }

}
