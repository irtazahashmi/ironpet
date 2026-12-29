import CoreGraphics
import IronPetMacServer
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
    /// What `composeFrame` gives, in order (nil is a capture that failed); the last one repeats. Empty means the feed cannot compose.
    var composed: [DesktopFrameShot?] = []
    var composeCalls: [(png: Data, rect: DesktopRect, blanking: [DesktopRect])] = []
    func composeFrame(display: UInt32, width: Int, height: Int, blanking: [DesktopRect], window png: Data, at window: DesktopRect) -> DesktopFrameShot? {
        composeCalls.append((png, window, blanking))
        guard !composed.isEmpty else { return nil }
        return composed.count > 1 ? composed.removeFirst() : composed[0]
    }
    /// The covered boxes the service told the feed about, one entry per picture step.
    var coveredCalls: [[DesktopCoveredBox]] = []
    func setCovered(_ boxes: [DesktopCoveredBox]) { coveredCalls.append(boxes) }
    /// The limit the service told the feed about, and the cuts it asked for.
    var limits: [(limit: DesktopImageLimit, tiles: Bool)] = []
    func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) { limits.append((limit, tiles)) }
    var cuts: [[DesktopPictureTile]] = []
    var cutWorks = true
    func cut(_ picture: DesktopPicture, into tiles: [DesktopPictureTile]) -> [DesktopPicture]? {
        cuts.append(tiles)
        guard cutWorks else { return nil }
        return tiles.map { DesktopPicture(data: Data([0xFF, 0xD8, UInt8($0.x % 200)]), mediaType: "image/jpeg", width: $0.width, height: $0.height) }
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
    /// An image limit with a 1,280 px long edge and no patch limit: the tests below pin the picture service and not the table.
    static let fixedWidth = DesktopImageLimit(name: "test-1280", maxLongEdge: 1_280, maxPatches: 1_000_000, patch: 28, tokensPerPatch: 1)

    static func sized(_ service: DesktopService) -> DesktopService {
        service.imageLimit = fixedWidth
        return service
    }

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
        return Self.sized(DesktopService(deps))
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
        // The password manager's window is in front of the page, as the window list gives them (front to back).
        ax.windowRefs = [ax.windowRefs[1], ax.windowRefs[0]]
        _ = try await service.screenPicture().get()
        let blanking = feed.takes[0].blanking
        XCTAssertTrue(blanking.contains(DesktopRect(x: 88, y: 88, width: 357, height: 268)), "the excluded app's window: \(blanking)")
        XCTAssertTrue(blanking.contains(DesktopRect(x: 88, y: 177, width: 268, height: 28)), "the password field: \(blanking)")
        XCTAssertEqual(blanking.count, 2)
    }

    // MARK: ironpet's own windows

    private var ownApp: CaptureApp { CaptureApp(bundleId: "com.ironpet.app", name: "ironpet", pid: 5) }
    private var devApp: CaptureApp { CaptureApp(bundleId: "dev.ironpet.app", name: "ironpet", pid: 5) }

    /// The sizes of the windows blanked in the frames saved on a real Mac: one covers the whole display.
    private func addOwnWindows() {
        let sizes: [(Double, Double)] = [(1440, 603), (600, 328), (401, 303), (123, 68), (94, 14), (76, 76), (44, 47)]
        for (index, size) in sizes.enumerated() {
            ax.windowRefs.append(DesktopWindowRef(app: ownApp, title: "", windowID: UInt32(500 + index), frame: DesktopRect(x: 10 * Double(index), y: 10, width: size.0, height: size.1),
                                                  displayID: 1, isFront: false))
        }
    }

    private func ownWindowService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        deps.ownBundleId = "com.ironpet.app"
        return Self.sized(DesktopService(deps))
    }

    func testIronpetsOwnWindowsAreNeverPaintedOverBecauseTheStreamLeavesThemOut() async throws {
        addOwnWindows()
        let shot = try await ownWindowService().screenPicture().get()
        let blanking = feed.takes[0].blanking
        XCTAssertEqual(blanking.count, 1, "only the password field: \(blanking)")
        XCTAssertEqual(shot.frame?.blanks.map(\.reason), ["password field"])
        XCTAssertFalse(shot.notes.contains { $0.contains("ironpet") }, "\(shot.notes)")
        XCTAssertLessThan(shot.frame?.paintedShare ?? 1, 0.1)
    }

    func testADisplaySizedOwnWindowIsNoBlankAndIsCountedForTheSavedFrame() async throws {
        addOwnWindows()
        let shot = try await ownWindowService().screenPicture().get()
        XCTAssertFalse(shot.frame?.blanks.contains { $0.reason == "window hidden by privacy settings" } ?? true, "\(shot.frame?.blanks ?? [])")
        XCTAssertEqual(shot.frame?.ownWindowsSkipped, 7)
        XCTAssertEqual(shot.frame?.painted, DesktopFramePainted.privacy, "only the password field is painted")
    }

    /// The real case: the dev build's own windows (a layer 1000 overlay as large as the display, the pet, its window) and a password
    /// manager. Everything but the password manager shows, for the dev bundle id and for the installed one.
    func testOnlyThePasswordManagerIsBlankedBesideALayer1000OwnOverlayForEitherBundleId() async throws {
        for own in ["dev.ironpet.app", "com.ironpet.app"] {
            ax.windowRefs = [ax.windowRefs[0]]
            password.node = AXNode(role: "TextField", title: "Name")
            let mine = CaptureApp(bundleId: own, name: "ironpet", pid: 5)
            let sizes: [(Double, Double, Int)] = [(1440, 603, 1000), (449, 340, 0), (84, 84, 3), (49, 52, 3)]
            for (index, size) in sizes.enumerated() {
                ax.windowRefs.append(DesktopWindowRef(app: mine, title: "", windowID: UInt32(700 + index), frame: DesktopRect(x: 0, y: 0, width: size.0, height: size.1),
                                                      displayID: 1, isFront: false, layer: size.2))
            }
            let manager = CaptureApp(bundleId: "com.bitwarden.desktop", name: "Bitwarden", pid: 8)
            privacy.setExcluded(["com.bitwarden.desktop"])
            // In front of the page, between the overlay and the page, as on the real Mac.
            ax.windowRefs.insert(DesktopWindowRef(app: manager, title: "", windowID: 800, frame: DesktopRect(x: 100, y: 100, width: 700, height: 400), displayID: 1, isFront: false, layer: 0), at: 0)
            feed.takes = []
            var deps = DesktopService.Dependencies(privacy: privacy)
            deps.ax = ax
            deps.enabled = { true }
            deps.screenFeed = feed
            deps.settle = { _ in }
            deps.ownBundleId = own
            let shot = try await DesktopService(deps).screenPicture().get()
            let blanks = shot.frame?.blanks ?? []
            XCTAssertEqual(blanks.map(\.bundleId), ["com.bitwarden.desktop"], "\(own): \(blanks)")
            XCTAssertEqual(blanks.first?.layer, 0)
            XCTAssertEqual(shot.frame?.ownWindowsSkipped, 4)
            XCTAssertLessThan(shot.frame?.paintedShare ?? 1, 0.5)
        }
    }

    func testAPictureAllPaintedByAWindowThatIsNotPrivateIsNotSentAsUsable() async throws {
        // A hidden window of another app that covers the display, with the front window allowed: the stream frame is all painted,
        // which is not a privacy hand-over, so the retake and the one-shot run and no black picture is sent.
        let cover = CaptureApp(bundleId: "com.example.cover", name: "Cover", pid: 6)
        privacy.setExcluded(["com.example.cover"])
        password.node = AXNode(role: "TextField", title: "Name")
        ax.windowRefs.append(DesktopWindowRef(app: cover, title: "", windowID: 600, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: false))
        feed.frames = [frame(1, blankPrint())]
        let result = await ownWindowService().screenPicture()
        if case .success(let shot) = result {
            XCTAssertEqual(shot.frame?.painted, DesktopFramePainted.no)
        }
        XCTAssertEqual(feed.frameSources.last, .oneShot, "the fallback ran: \(feed.frameSources)")
    }

    // MARK: Part AS, covering windows in the picture

    private func chatWindowService(registry: [DesktopOwnWindow]) -> DesktopService {
        ax.windowRefs.append(DesktopWindowRef(app: devApp, title: "ironpet", windowID: 900, frame: DesktopRect(x: 140, y: 80, width: 500, height: 600),
                                              displayID: 1, isFront: false, layer: 0))
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        deps.ownBundleId = "dev.ironpet.app"
        deps.ownWindows = { registry }
        return Self.sized(DesktopService(deps))
    }

    func testTheChatWindowIsAGreyBoxInThePictureNotBehindItAndNotABlank() async throws {
        let shot = try await chatWindowService(registry: [DesktopOwnWindow(number: 900, name: "IronPet window", role: .covering)]).screenPicture().get()
        let boxes = try XCTUnwrap(feed.coveredCalls.last)
        XCTAssertEqual(boxes.count, 1)
        XCTAssertEqual(boxes.first?.name, "IronPet window")
        // 1440 x 900 points become 1280 x 800 pixels.
        XCTAssertEqual(boxes.first?.x ?? 0, 124, accuracy: 1)
        XCTAssertEqual(boxes.first?.width ?? 0, 445, accuracy: 2)
        XCTAssertFalse(shot.frame?.blanks.contains { $0.reason == "window hidden by privacy settings" } ?? true, "it is no privacy blank")
        XCTAssertEqual(shot.frame?.covered, boxes)
        let line = try XCTUnwrap(shot.notes.first { $0.hasPrefix("Covered by the IronPet window") }, "\(shot.notes)")
        XCTAssertTrue(line.hasSuffix("What is behind it is not visible; acting there hides the window first."), line)
    }

    func testAPassThroughWindowIsNotInThePictureAndAnUnregisteredOneIsLoggedOnce() async throws {
        ax.windowRefs.append(DesktopWindowRef(app: devApp, title: "", windowID: 901, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: false, layer: 1000))
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        deps.ownBundleId = "dev.ironpet.app"
        let service = DesktopService(deps)
        let first = try await service.screenPicture().get()
        XCTAssertEqual(feed.coveredCalls.last, [])
        XCTAssertEqual(first.log.filter { $0 == "Unregistered ironpet window 901, layer 1000, left out" }.count, 1)
        let second = try await service.screenPicture().get()
        XCTAssertTrue(second.log.filter { $0.hasPrefix("Unregistered ironpet window") }.isEmpty, "named once")
    }

    func testAFrameThatIsMostlyTheChatWindowIsSentAtOnceWithNoRetake() async throws {
        let service = chatWindowService(registry: [DesktopOwnWindow(number: 900, name: "IronPet window", role: .covering)])
        var cells = [UInt8](repeating: 40, count: 1024)
        for row in 0..<32 { for column in 4..<20 { cells[row * 32 + column] = 110 } }
        for index in stride(from: 0, to: 1024, by: 7) where index % 32 >= 20 { cells[index] = 200 }
        feed.frames = [frame(1, DesktopPixelPrint(width: 32, height: 32, cells: cells))]
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(feed.frameSources, [.stream], "a covered box is on purpose, so no retake: \(feed.frameSources)")
        XCTAssertGreaterThan(shot.frame?.coveredShare ?? 0, 0.2)
    }

    // MARK: AT2, blanks respect stacking

    private func stackedService() -> DesktopService {
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        deps.settle = { _ in }
        deps.ownBundleId = "dev.ironpet.app"
        return Self.sized(DesktopService(deps))
    }

    /// Calendar in front, a password manager behind it that shows only on its left side (S462).
    func testAWindowBehindTheFrontWindowIsBlankedOnlyWhereItShows() async throws {
        useCalendar(frame: DesktopRect(x: 200, y: 100, width: 800, height: 500))
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs.append(DesktopWindowRef(app: vault, title: "Vault", windowID: 30, frame: DesktopRect(x: 100, y: 100, width: 400, height: 300), displayID: 1, isFront: false, layer: 0))
        let shot = try await stackedService().screenPicture().get()
        let windowBlanks = (shot.frame?.blanks ?? []).filter { $0.reason == "window hidden by privacy settings" }
        XCTAssertEqual(windowBlanks.count, 1, "\(windowBlanks)")
        // Only the strip left of Calendar (x 100 to 200) shows: 100 x 300 points, 88 x 267 pixels at this picture size.
        let blank = try XCTUnwrap(windowBlanks.first)
        XCTAssertLessThan(blank.width, 100, "the blank reaches under Calendar: \(blank)")
        XCTAssertEqual(blank.bundleId, "com.example.vault")
        XCTAssertEqual(blank.layer, 0)
    }

    func testAWindowFullyCoveredByTheFrontWindowIsNotBlankedAndNotNamed() async throws {
        useCalendar(frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900))
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs.append(DesktopWindowRef(app: vault, title: "Vault", windowID: 30, frame: DesktopRect(x: 100, y: 100, width: 400, height: 300), displayID: 1, isFront: false, layer: 0))
        let shot = try await stackedService().screenPicture().get()
        XCTAssertFalse((shot.frame?.blanks ?? []).contains { $0.reason == "window hidden by privacy settings" }, "\(shot.frame?.blanks ?? [])")
        XCTAssertFalse(shot.notes.contains { $0.contains("hidden by your privacy settings") }, "\(shot.notes)")
    }

    /// S463: a pass-through ironpet overlay and another app's click-through overlay in front do not hide a blank's real place.
    func testAnOverlayInFrontDoesNotHideTheBlankOfAWindowThatShows() async throws {
        useCalendar(frame: DesktopRect(x: 600, y: 100, width: 300, height: 300))
        privacy.setExcluded(["com.example.vault"])
        let own = CaptureApp(bundleId: "dev.ironpet.app", name: "ironpet", pid: 5)
        let other = CaptureApp(bundleId: "com.example.overlay", name: "Overlay", pid: 6)
        ax.windowRefs.insert(DesktopWindowRef(app: own, title: "", windowID: 700, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: false, layer: 1000), at: 0)
        ax.windowRefs.insert(DesktopWindowRef(app: other, title: "", windowID: 701, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: false, layer: 25), at: 1)
        ax.windowRefs.append(DesktopWindowRef(app: vault, title: "Vault", windowID: 30, frame: DesktopRect(x: 100, y: 100, width: 400, height: 300), displayID: 1, isFront: false, layer: 0))
        let shot = try await stackedService().screenPicture().get()
        XCTAssertTrue((shot.frame?.blanks ?? []).contains { $0.bundleId == "com.example.vault" }, "\(shot.frame?.blanks ?? [])")
    }

    // MARK: S264

    func testAFrontWindowWhoseReadFailsOnceIsReadAgainAndNotPainted() async throws {
        ax.readFailures = 1
        let shot = try await service.screenPicture().get()
        XCTAssertFalse(feed.takes[0].blanking.contains(DesktopRect(x: 0, y: 0, width: 1280, height: 800)),
                       "the front window was painted black after one failed read: \(feed.takes[0].blanking)")
        XCTAssertTrue(shot.notes.isEmpty)
        XCTAssertEqual(shot.log.filter { !$0.hasPrefix("Picture ") }.count, 1, "only the frame line: \(shot.log)")
        XCTAssertTrue(shot.log.last?.hasPrefix("Frame: source stream") == true, shot.log.last ?? "")
    }

    /// S400: when the walk for password fields cannot finish either, the window is painted and the note says why.
    func testAFrontWindowThatCannotBeCheckedForPasswordFieldsIsPaintedAndNamed() async throws {
        ax.noRead = true
        ax.secureScan = nil
        let shot = try await service.screenPicture().get()
        let failure = "could not read Safari's window. It may have closed, or it answers too slowly."
        XCTAssertTrue(feed.takes[0].blanking.contains(DesktopRect(x: 0, y: 0, width: 1280, height: 800)), "\(feed.takes[0].blanking)")
        XCTAssertEqual(shot.notes, ["Safari's window could not be checked for password fields in time, so it is hidden in the picture."])
        XCTAssertEqual(shot.log.first, "Front window not read, hidden in the picture: \(failure)")
        XCTAssertTrue(shot.log.last?.contains("(painted: unread)") == true, shot.log.last ?? "")
        XCTAssertEqual(ax.secureScans, 1)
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

    // MARK: S394, S395 (part AP)

    /// Calendar in front, its week view too big for the default read budget.
    private func useCalendar(frame: DesktopRect = DesktopRect(x: 200, y: 100, width: 800, height: 500)) {
        let calendar = CaptureApp(bundleId: "com.apple.iCal", name: "Calendar", pid: 5150)
        ax.app = calendar
        ax.windowTitle = "Week"
        ax.window.frame = frame
        ax.windowRefs = [DesktopWindowRef(app: calendar, title: "Week", windowID: 77, frame: frame, displayID: 1, isFront: true)]
        ax.otherApps = []
    }

    func testAFrontWindowThatRunsPastTheReadBudgetTwiceIsNotPaintedBlack() async throws {
        useCalendar()
        ax.readFailures = 2
        let shot = try await service.screenPicture().get()
        let window = DesktopRect(x: 177, y: 88, width: 711, height: 445)
        XCTAssertFalse(feed.takes[0].blanking.contains(window), "the whole Calendar window was painted black: \(feed.takes[0].blanking)")
        XCTAssertFalse(shot.notes.joined().contains("hidden in the picture"), shot.notes.joined())
    }

    /// A display with content everywhere except the front window, which is where Calendar is: the display-wide check passes it.
    private func printWithBlackWindow(inside: UInt8 = 0) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 90, count: 1024)
        for index in stride(from: 0, to: 1024, by: 3) { cells[index] = 200 }
        for row in 3..<22 { for column in 4..<23 { cells[row * 32 + column] = inside } }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    private func normalPrint() -> DesktopPixelPrint {
        var cells = [UInt8](repeating: 90, count: 1024)
        for index in stride(from: 0, to: 1024, by: 3) { cells[index] = 200 }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    private func frame(_ marker: UInt8, _ print: DesktopPixelPrint?) -> DesktopFrameShot {
        DesktopFrameShot(picture: DesktopPicture(data: Data([marker]), mediaType: "image/jpeg", width: 1280, height: 800), print: print)
    }

    /// S395: the first capture of the window came back black, the window itself is taken and drawn into the picture.
    func testABlackFrontWindowRegionInsideANormalFrameIsTakenAgainFromTheWindow() async throws {
        useCalendar()
        feed.frames = [frame(1, printWithBlackWindow())]
        feed.composed = [frame(2, normalPrint())]
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(ax.shots, 1, "a black Calendar region was sent as it was, with no capture of the window")
        XCTAssertEqual(feed.composeCalls.count, 1)
        XCTAssertEqual(feed.composeCalls[0].rect, DesktopRect(x: 177, y: 88, width: 712, height: 446), "the window's place in the picture")
        XCTAssertEqual(shot.picture.data, Data([2]))
        XCTAssertTrue(shot.log.last?.hasPrefix("Frame: source window, mean ") == true, shot.log.last ?? "")
        XCTAssertTrue(shot.notes.contains { $0.contains("Calendar's window is in the picture") }, "\(shot.notes)")
    }

    func testWhenTheWindowCaptureIsBlackToTheDisplayCaptureIsTried() async throws {
        useCalendar()
        feed.frames = [frame(1, printWithBlackWindow()), frame(3, normalPrint())]
        feed.composed = [frame(2, printWithBlackWindow())]
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(shot.picture.data, Data([3]))
        XCTAssertEqual(feed.frameSources.last, .oneShot)
        XCTAssertTrue(shot.log.last?.hasPrefix("Frame: source one-shot display") == true, shot.log.last ?? "")
    }

    func testWhenEveryCaptureIsBlackTheBlockCarriesTheWindowsTextAndTheMeasuredMean() async throws {
        useCalendar()
        feed.frames = [frame(1, printWithBlackWindow())]
        feed.composed = [frame(2, printWithBlackWindow())]
        let tree = DesktopTree(text: "Window Calendar\n  Gym, Saturday 19 December 12:30", count: 2)
        let block = await screen.screenBlock(settle: .first, listOn: false, tree: tree)
        XCTAssertNil(block.picture)
        XCTAssertTrue(block.text.contains("No usable picture of Calendar's window this step: the capture came back black (mean 0.00)."), block.text)
        XCTAssertTrue(block.text.contains("Gym, Saturday 19 December 12:30"), block.text)
        XCTAssertEqual(block.frame?.blackAfterAllCaptures, true)
        XCTAssertEqual(block.frame?.measuredBlack, false, "the tree read, so a black hand-over is still looked at")
        XCTAssertTrue(block.log.last?.hasPrefix("Frame: source stream") == true, block.log.last ?? "")
    }

    func testARegionPaintedOnPurposeIsNotRetaken() async throws {
        useCalendar()
        ax.noRead = true
        ax.secureScan = nil
        feed.frames = [frame(1, printWithBlackWindow())]
        _ = try await service.screenPicture().get()
        XCTAssertEqual(ax.shots, 0, "the window was painted on purpose, so its black region is no failure")
        XCTAssertTrue(feed.composeCalls.isEmpty)
    }

    // MARK: S394

    func testAnUnreadWindowWhoseScanFindsNoPasswordFieldIsShown() async throws {
        useCalendar()
        ax.noRead = true
        ax.secureScan = []
        let shot = try await service.screenPicture().get()
        XCTAssertTrue(feed.takes[0].blanking.isEmpty, "\(feed.takes[0].blanking)")
        XCTAssertFalse(shot.notes.joined().contains("hidden in the picture"), shot.notes.joined())
        XCTAssertTrue(shot.log.contains { $0.contains("checked for password fields (0 found), shown") }, "\(shot.log)")
    }

    func testAnUnreadWindowWhoseScanFindsAPasswordFieldPaintsOnlyThatField() async throws {
        useCalendar()
        ax.noRead = true
        ax.secureScan = [DesktopRect(x: 300, y: 200, width: 200, height: 40)]
        let shot = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes[0].blanking, [DesktopRect(x: 266, y: 177, width: 179, height: 37)])
        XCTAssertTrue(shot.log.last?.contains("(painted: privacy)") == true, shot.log.last ?? "")
    }

    func testTheScanAndTheLargerReadRunBeforeAnythingIsPainted() async throws {
        useCalendar()
        ax.readFailures = 2
        _ = try await service.screenPicture().get()
        XCTAssertEqual(ax.secureScans, 1)
        XCTAssertEqual(ax.reads, 3)
        XCTAssertEqual(ax.budgets.last, CaptureReadBudget(maxNodes: 20_000, maxTime: 3.0))
        XCTAssertEqual(ax.budgets.first, CaptureReadBudget(maxNodes: 6_000, maxTime: 1.0))
    }

    /// Part AX: the helper no longer needs a browser window's address, so a window that could not be read is shown like any other
    /// once the scan for password fields found none. Its page is not storable, so the picture is never saved.
    func testAnUnreadBrowserWindowIsShownWhenTheScanFindsNoPasswordField() async throws {
        ax.app = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 4243)
        ax.windowRefs = []
        ax.noRead = true
        ax.secureScan = []
        let shot = try await service.screenPicture().get()
        XCTAssertFalse(feed.takes[0].blanking.contains(DesktopRect(x: 0, y: 0, width: 1280, height: 800)), "\(feed.takes[0].blanking)")
        XCTAssertFalse(shot.notes.contains { $0.contains("address") }, "\(shot.notes)")
        XCTAssertTrue(shot.frame?.pageNotStorable == true, "an unreadable browser address is not storable")
    }

    // MARK: S397, S398

    func testReadWindowGetsOneMoreTryWithTheLargerBudget() async throws {
        ax.readFailures = 1
        let listing = try await service.windowList().get().first { $0.title == "YouTube" }
        let found = try XCTUnwrap(listing)
        _ = try await service.readWindow(found).get()
        XCTAssertEqual(ax.reads, 2)
        XCTAssertEqual(ax.budgets.last, CaptureReadBudget(maxNodes: 20_000, maxTime: 3.0))
    }

    func testTheGymQuestionOnACalendarThatRunsPastTheBudgetGetsAPictureAndFrameFacts() async throws {
        useCalendar()
        ax.readFailures = 2
        feed.frames = [frame(1, normalPrint())]
        let tree = DesktopTree(text: "Window Calendar", count: 1)
        let block = await screen.screenBlock(settle: .first, listOn: false, tree: tree)
        XCTAssertNotNil(block.picture)
        XCTAssertFalse(block.text.contains("hidden in the picture"), block.text)
        XCTAssertEqual(block.frame?.app, "Calendar")
        XCTAssertEqual(block.frame?.origin, .stream)
        XCTAssertTrue(block.log.last?.hasPrefix("Frame: source stream, mean ") == true, block.log.last ?? "")
        XCTAssertTrue(block.log.last?.contains("front window Calendar mean 0.") == true, block.log.last ?? "")
        XCTAssertNil(block.log.last?.range(of: "Gym"), "no window text in the log")
    }

    // MARK: S265

    func testTheBlockNamesWhatPrivacySettingsHide() async throws {
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs = [ax.windowRefs[1], ax.windowRefs[0]]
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
        XCTAssertEqual(shot.log.first, "Dropped a blank screen frame (reason: blank), retake 1")
        XCTAssertEqual(shot.log.filter { !$0.hasPrefix("Picture ") }.count, 2, "\(shot.log)")
        XCTAssertTrue(shot.log.last?.hasPrefix("Frame: source stream") == true, shot.log.last ?? "")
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
        ax.windowRefs = [ax.windowRefs[1], ax.windowRefs[0]]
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

    // MARK: Part AZ, the picture sized by the model's image limit (S589 to S601)

    private func bigDisplay(_ width: Double, _ height: Double, x: Double = 0) -> DesktopRect {
        let frame = DesktopRect(x: x, y: 0, width: width, height: height)
        ax.displayList = [DesktopDisplay(id: 1, frame: frame, scale: 1)]
        useCalendar(frame: DesktopRect(x: x + 200, y: 100, width: 800, height: 500))
        return frame
    }

    func testADisplayOnClaudeHighIsOnePictureAtItsLimitAndTheLogLineSaysSo() async throws {
        let frame = bigDisplay(3440, 1440)
        let high = Self.sized(service)
        high.imageLimit = DesktopImageLimits.claudeHigh
        let shot = try await high.screenPicture().get()
        XCTAssertEqual(feed.takes[0].width, 2576)
        XCTAssertEqual(feed.takes[0].height, 1078)
        XCTAssertTrue(shot.tiles.isEmpty)
        XCTAssertEqual(shot.map.width, 2576)
        XCTAssertEqual(shot.frame?.picture?.mode, "single")
        XCTAssertEqual(shot.frame?.picture?.displayWidth, frame.width)
        XCTAssertTrue(shot.log.contains("Picture 2576×1078 of 3440×1440 points, 1.34 points per pixel, single"), "\(shot.log)")
        XCTAssertTrue(feed.cuts.isEmpty)
    }

    func testAVeryLargeDisplayIsCutIntoTilesFromTheWholePictureWithTheChecksOnTheWhole() async throws {
        _ = bigDisplay(6016, 3384, x: -6016)
        service.imageLimit = DesktopImageLimits.claudeHigh
        let plan = DesktopImageLimits.plan(display: DesktopRect(x: -6016, y: 0, width: 6016, height: 3384), limit: DesktopImageLimits.claudeHigh)
        let shot = try await service.screenPicture().get()
        // One take of the whole picture at the tile scale, then the cut.
        XCTAssertEqual(feed.takes.count, 1)
        XCTAssertEqual(feed.takes[0].width, plan.width)
        XCTAssertEqual(feed.takes[0].height, plan.height)
        XCTAssertEqual(feed.cuts, [plan.tiles])
        XCTAssertEqual(shot.tiles.count, 2)
        XCTAssertEqual(shot.tiles.map(\.width), plan.tiles.map(\.width))
        // Clicks keep taking pixels of the whole picture.
        XCTAssertEqual(shot.map.width, plan.width)
        XCTAssertEqual(shot.map.point(x: 0, y: 0), DesktopPoint(x: -6016, y: 0))
        XCTAssertEqual(shot.frame?.picture?.mode, "tiles")
        XCTAssertEqual(shot.frame?.picture?.tiles.count, 2)
        XCTAssertTrue(shot.notes.contains { $0.hasPrefix("The screen is sent as 2 tiles of one \(plan.width) × \(plan.height) picture") }, "\(shot.notes)")
        XCTAssertTrue(shot.log.contains { $0.hasPrefix("Picture 2 tiles of \(plan.width)×\(plan.height) for 6016×3384 points") }, "\(shot.log)")
    }

    func testARefusedWindowAcrossTheSeamIsBlankedOnTheWholePictureSoBothTilesShowIt() async throws {
        _ = bigDisplay(6016, 3384)
        service.imageLimit = DesktopImageLimits.claudeHigh
        privacy.setExcluded(["com.example.vault"])
        ax.windowRefs.append(DesktopWindowRef(app: vault, title: "Vault", windowID: 30, frame: DesktopRect(x: 2800, y: 100, width: 400, height: 300), displayID: 1, isFront: false, layer: 0))
        let plan = DesktopImageLimits.plan(display: DesktopRect(x: 0, y: 0, width: 6016, height: 3384), limit: DesktopImageLimits.claudeHigh)
        _ = try await service.screenPicture().get()
        let blank = try XCTUnwrap(feed.takes[0].blanking.first)
        // One rect of the whole picture, drawn before the cut: it crosses the seam, so each tile that holds part of it shows it blanked.
        for tile in plan.tiles {
            XCTAssertTrue(blank.x < Double(tile.x + tile.width) && blank.x + blank.width > Double(tile.x), "tile \(tile) does not show \(blank)")
        }
    }

    func testATileCutThatFailsGivesNoPictureInsteadOfAnOversizedOne() async throws {
        _ = bigDisplay(6016, 3384)
        service.imageLimit = DesktopImageLimits.claudeHigh
        feed.cutWorks = false
        let result = await service.screenPicture()
        guard case .failure(let failure) = result else { return XCTFail("a picture the server would refuse was sent") }
        XCTAssertEqual(failure.message, DesktopService.noUsablePictureText)
        XCTAssertTrue(failure.log.contains("The picture could not be cut into tiles"), "\(failure.log)")
    }

    func testTilesOffKeepsOnePictureAtTheCap() async throws {
        _ = bigDisplay(6016, 3384)
        service.imageLimit = DesktopImageLimits.claudeHigh
        service.tilesAllowed = false
        let shot = try await service.screenPicture().get()
        XCTAssertTrue(shot.tiles.isEmpty)
        XCTAssertLessThanOrEqual(max(feed.takes[0].width, feed.takes[0].height), DesktopImageLimits.claudeHigh.maxLongEdge)
    }

    func testAModelSwitchUsesTheNewEntryOnTheNextPicture() async throws {
        _ = bigDisplay(2560, 1440)
        service.imageLimit = DesktopImageLimits.claudeHigh
        _ = try await service.screenPicture().get()
        service.imageLimit = DesktopImageLimits.chatGPTPlan
        _ = try await service.screenPicture().get()
        XCTAssertEqual(feed.takes[0].width, 2560)
        XCTAssertLessThan(feed.takes[1].width, 2560)
        XCTAssertLessThanOrEqual(DesktopImageLimits.chatGPTPlan.patches(width: feed.takes[1].width, height: feed.takes[1].height), DesktopImageLimits.chatGPTPlan.maxPatches)
        XCTAssertEqual(feed.limits.map(\.limit.name), ["claude-high", "chatgpt-plan"])
    }

    func testTheWindowAndDisplayScreenshotsUseTheTableNotAFixedEdge() async throws {
        _ = bigDisplay(3440, 1440)
        service.imageLimit = DesktopImageLimits.claudeHigh
        _ = await service.screenshotDisplay(1)
        service.imageLimit = DesktopImageLimits.claudeStandard
        _ = await service.screenshotDisplay(1)
        XCTAssertEqual(ax.shotLongEdges, [2576, 1568])
    }
}

/// The real cut of a picture into tiles: each tile is the pixels of the whole picture at its place.
@MainActor
final class LiveScreenFeedCutTests: XCTestCase {
    /// A picture whose left half is red and right half is blue, as a JPEG.
    private func twoColours(width: Int, height: Int) throws -> DesktopPicture {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let data = try XCTUnwrap(LiveScreenFeed.encode(try XCTUnwrap(context.makeImage())))
        return DesktopPicture(data: data, mediaType: "image/jpeg", width: width, height: height)
    }

    private func mean(of picture: DesktopPicture) throws -> (red: Double, blue: Double) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(picture.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Double(pixel[0]) / 255, Double(pixel[2]) / 255)
    }

    func testTheTilesAreCropsOfTheWholePictureAtTheirPlaceWithTheirOwnSize() throws {
        let whole = try twoColours(width: 400, height: 100)
        let tiles = [DesktopPictureTile(x: 0, y: 0, width: 232, height: 100), DesktopPictureTile(x: 168, y: 0, width: 232, height: 100)]
        let cut = try XCTUnwrap(LiveScreenFeed().cut(whole, into: tiles))
        XCTAssertEqual(cut.map(\.width), [232, 232])
        XCTAssertEqual(cut.map(\.height), [100, 100])
        let first = try mean(of: cut[0]), second = try mean(of: cut[1])
        // The first tile is mostly the red half, the second mostly the blue half, and the overlap (x 168 to 232) is in both.
        XCTAssertGreaterThan(first.red, first.blue)
        XCTAssertGreaterThan(second.blue, second.red)
    }

    func testATileOutsideThePictureIsRefusedInsteadOfBeingPadded() throws {
        let whole = try twoColours(width: 400, height: 100)
        XCTAssertNil(LiveScreenFeed().cut(whole, into: [DesktopPictureTile(x: 300, y: 0, width: 232, height: 100)]))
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
        let size = DesktopPictureMap.pictureSize(display: DesktopRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), limit: DesktopImageLimits.claudeStandard)
        feed.taskStarted()
        defer { feed.taskEnded() }
        let picture = try XCTUnwrap(feed.take(display: id, width: size.width, height: size.height, blanking: []))
        XCTAssertEqual(picture.mediaType, "image/jpeg")
        XCTAssertEqual(picture.width, size.width)
        XCTAssertEqual(picture.height, size.height)
        XCTAssertGreaterThan(picture.data.count, 1_000)
    }

}

/// Part AY: the working region and the key sequence against the synthetic Mac (S575 to S581).
@MainActor
final class DesktopWorkingRegionServiceTests: XCTestCase {
    private var ax: FakeAX!
    private var feed: FakeFeed!
    private var screen: ServiceDesktopScreen!
    private var gaps: [TimeInterval] = []
    private var window: FakeEl!
    private var treeRead = false

    override func setUp() async throws {
        treeRead = false
        let button = FakeEl(AXNode(role: "Button", title: "Start"), actions: ["AXPress"])
        button.frame = DesktopRect(x: 700, y: 90, width: 40, height: 18)
        window = FakeEl(AXNode(role: "Window", title: "Game"), [button])
        window.frame = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        ax = FakeAX(window: window)
        ax.app = CaptureApp(bundleId: "com.example.game", name: "Game", pid: 4242)
        ax.windowTitle = "Game"
        ax.displayList = [DesktopDisplay(id: 1, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)]
        ax.windowRefs = [DesktopWindowRef(app: ax.app, title: "Game", windowID: 77, frame: DesktopRect(x: 0, y: 0, width: 1440, height: 900), displayID: 1, isFront: true)]
        feed = FakeFeed()
        gaps = []
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in false }
        deps.screenFeed = feed
        deps.settle = { _ in }
        deps.keyGap = { [unowned self] in gaps.append($0) }
        screen = ServiceDesktopScreen(service: DesktopScreenPictureServiceTests.sized(DesktopService(deps)), launcher: FakeLauncher())
    }

    private func run(_ name: String, _ args: [String: Any]) async -> DesktopToolResult {
        if name == "key", !treeRead { _ = await screen.readTree(); treeRead = true }
        return await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { _ in false }
    }

    private func block() async -> DesktopScreenBlock {
        let tree = await screen.readTree()
        return await screen.screenBlock(after: nil, tree: tree)
    }

    private var board: [String: Any] { ["region": ["x": 96.0, "y": 96.0, "width": 128.0, "height": 256.0], "keep": true] }

    func testAKeptRegionComesWithEveryScreenAtTheDisplaysOwnResolution() async {
        _ = await block()
        let set = await run("screenshot", board)
        XCTAssertFalse(set.isError, set.text)
        for _ in 0..<2 {
            let next = await block()
            XCTAssertNotNil(next.region, "the region picture comes with the screen")
            XCTAssertTrue(next.text.contains("Working region: "), next.text)
            XCTAssertEqual(next.regionFacts?.sourceScale, 2)
            XCTAssertEqual(next.regionFacts?.pixelWidth, Int((next.regionFacts?.width ?? 0) * 2))
        }
        XCTAssertEqual(feed.regions.count, 2, "taken at each step")
        XCTAssertEqual(feed.regions.last?.display, 1)
    }

    func testRegionNullAndAResetClearIt() async {
        _ = await block()
        _ = await run("screenshot", board)
        _ = await run("screenshot", ["region": NSNull()])
        let cleared = await block()
        XCTAssertNil(cleared.region)
        _ = await run("screenshot", board)
        screen.reset()
        _ = await block()
        let afterReset = await block()
        XCTAssertNil(afterReset.region, "a new task starts without one")
        _ = await run("screenshot", board)
        screen.clearWorkingRegion()
        let afterRedirect = await block()
        XCTAssertNil(afterRedirect.region, "a redirect clears it")
    }

    func testAMovedOrClosedWindowClearsTheRegionAndLogsIt() async {
        _ = await block()
        _ = await run("screenshot", board)
        let kept = await block()
        XCTAssertNotNil(kept.region)
        window.frame = DesktopRect(x: 40, y: 0, width: 1440, height: 900)
        ax.windowRefs[0].frame = DesktopRect(x: 40, y: 0, width: 1440, height: 900)
        let moved = await block()
        XCTAssertNil(moved.region)
        XCTAssertTrue(moved.log.contains { $0.hasPrefix("Working region cleared") }, "\(moved.log)")
        let later = await block()
        XCTAssertNil(later.region, "and it stays cleared")
    }

    func testTheHelperLogLineIsWrittenOnceWhenTheRegionIsSet() async {
        _ = await block()
        _ = await run("screenshot", board)
        let first = await block()
        XCTAssertTrue(first.log.contains("Working region 144×288 points at (108, 108), native 2.0×"), "\(first.log)")
        let second = await block()
        XCTAssertFalse(second.log.contains { $0.hasPrefix("Working region ") }, "not repeated every step")
    }

    // S578
    func testAKeySequenceChecksTheFrontOnceAndPressesEachKeyWithTheGap() async {
        _ = await screen.readTree()
        treeRead = true
        ax.frontPid = 1
        let result = await run("key", ["sequence": ["up", "left", "left", "space"], "gap_ms": 30])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.text, "pressed 4 keys")
        XCTAssertEqual(ax.posted.map(\.0.label), ["up", "left", "left", "space"])
        XCTAssertEqual(ax.activated.count, 1, "the front check ran once, before the first key")
        XCTAssertEqual(gaps, [0.03, 0.03, 0.03])
    }

    func testTheGapDefaultsToThirtyMilliseconds() async {
        _ = await run("key", ["sequence": ["a", "b"]])
        XCTAssertEqual(gaps, [0.03])
    }

    func testASequenceOverTwentyKeysOrWithAGapOutOfRangeIsAnError() async {
        let long = await run("key", ["sequence": Array(repeating: "a", count: 21)])
        XCTAssertTrue(long.isError)
        XCTAssertTrue(long.text.contains("at most 20 keys"), long.text)
        let fast = await run("key", ["sequence": ["a"], "gap_ms": 5])
        XCTAssertTrue(fast.isError)
        XCTAssertTrue(fast.text.contains("gap_ms is between 20 and 500"), fast.text)
        XCTAssertTrue(ax.posted.isEmpty, "nothing was pressed")
    }

    func testAnUnknownKeyInASequenceNamesItsPlaceAndPressesNothing() async {
        let result = await run("key", ["sequence": ["up", "bogus"]])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("key 2 (bogus)"), result.text)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testAKeyThatNeedsApprovalIsRefusedInsideASequence() async {
        let result = await run("key", ["sequence": ["left", "cmd+return"]])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("cannot be part of a sequence"), result.text)
        XCTAssertTrue(ax.posted.isEmpty)
    }
}
