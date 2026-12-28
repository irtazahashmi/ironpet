import IronPetMacServer
import XCTest
@testable import IronPet
@testable import IronPetCore

/// A recorder that records what it was asked for and writes a small file in place of a video.
final class FakeRecorder: DesktopRecorder {
    var jobs: [DesktopRecordingJob] = []
    var stops = 0
    var cancels = 0
    var starts = true
    var frame: DesktopCapturedImage? = DesktopCapturedImage(png: Data([0x89, 0x50, 0x4E, 0x47, 7]), preview: Data([0x89, 0x50, 0x4E, 0x47, 8]),
                                                            pixelWidth: 800, pixelHeight: 600)

    func start(_ job: DesktopRecordingJob) -> Bool {
        jobs.append(job)
        guard starts else { return false }
        try? Data([0, 0, 0, 24]).write(to: job.output)
        return true
    }

    func stop() -> DesktopCapturedImage? {
        stops += 1
        return frame
    }

    func cancel() { cancels += 1 }
}

/// `capture` with `seconds`: the service records through a fake recorder, with a clock the fake sleeper moves.
@MainActor
final class DesktopRecordingTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var screen: ServiceDesktopScreen!
    var recorder: FakeRecorder!
    var capturer: FakeCapturer!
    var clipboard: FakeClipboard!
    var files: DesktopCaptureFiles!
    var records: [DesktopActionRecord] = []
    var approvals: [DesktopApproval] = []
    var folder: URL!
    var clock = Date()
    var sleeps: [TimeInterval] = []
    /// Runs at each check of the recording with the number of sleeps so far, so a test changes the world mid-recording.
    var onSleep: ((Int) -> Void)?

    let windowFrame = DesktopRect(x: 0, y: 0, width: 800, height: 600)
    let display = DesktopDisplay(id: 1, frame: DesktopRect(x: 0, y: 0, width: 1600, height: 1000), scale: 2)
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])
    let chart = FakeEl(AXNode(role: "Image", description: "Revenue chart"))

    override func setUp() async throws {
        try await super.setUp()
        chart.frame = DesktopRect(x: 100, y: 50, width: 400, height: 300)
        secret.frame = DesktopRect(x: 150, y: 400, width: 200, height: 30)
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [chart])
        window.frame = windowFrame
        ax = FakeAX(window: window)
        ax.displayList = [display]
        privacy = CapturePrivacy()
        recorder = FakeRecorder()
        capturer = FakeCapturer()
        clipboard = FakeClipboard()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-recording-test-\(UUID().uuidString)", isDirectory: true)
        files = DesktopCaptureFiles(directory: folder)
        records = []
        approvals = []
        sleeps = []
        clock = Date()
        service = makeService()
        screen = ServiceDesktopScreen(service: service, launcher: FakeLauncher())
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
        deps.now = { [unowned self] in clock }
        deps.capturer = capturer
        deps.clipboard = clipboard
        deps.captureFiles = files
        deps.recorder = recorder
        deps.ownBundleId = "com.ironpet.app"
        deps.recordingSleep = { [unowned self] seconds in
            sleeps.append(seconds)
            clock = clock.addingTimeInterval(seconds)
            onSleep?(sleeps.count)
        }
        return DesktopService(deps)
    }

    private func record(_ target: DesktopCaptureRequest.Target = .front(app: "com.example.notes"), seconds: Int = 3, to: DesktopCaptureRequest.Destination = .clipboard,
                        label: String = "animation") async -> Result<DesktopCaptured, DesktopCaptureFailure> {
        await service.capture(DesktopCaptureRequest(target: target, destination: to, label: label, seconds: seconds))
    }

    private func failure(_ result: Result<DesktopCaptured, DesktopCaptureFailure>, file: StaticString = #filePath, line: UInt = #line) -> DesktopCaptureFailure {
        guard case .failure(let failure) = result else { XCTFail("expected a failure", file: file, line: line); return DesktopCaptureFailure("") }
        return failure
    }

    private func ref(_ app: CaptureApp, _ title: String, id: UInt32, frame: DesktopRect) -> DesktopWindowRef {
        DesktopWindowRef(app: app, title: title, windowID: id, frame: frame, displayID: 1, isFront: false)
    }

    private var displayMap: DesktopShotMap { DesktopShotMap(pixelWidth: 800, pixelHeight: 500, window: display.frame)! }
    private var region: DesktopCaptureRequest.Target {
        .region(pixels: DesktopRect(x: 100, y: 100, width: 200, height: 100), map: displayMap, app: nil, window: nil)
    }

    private func assertNothingPosted(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(ax.performed.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.mouseEvents.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.typed.isEmpty, file: file, line: line)
        XCTAssertTrue(ax.posted.isEmpty, file: file, line: line)
        XCTAssertTrue(approvals.isEmpty, file: file, line: line)
    }

    // MARK: S1 the flow

    func testThreeSecondsOfTheFrontWindowAreRecordedToTheStoreAndTheFileIsOnTheClipboard() async throws {
        guard case .success(let captured) = await record() else { return XCTFail("not recorded: \(records)") }
        XCTAssertEqual(captured.seconds, 3)
        let job = try XCTUnwrap(recorder.jobs.first)
        XCTAssertEqual(job.source, .window(id: 77, pid: 4242))
        XCTAssertEqual(job.plan.crop, windowFrame)
        XCTAssertEqual(job.output.pathExtension, "mp4")
        XCTAssertEqual(job.output.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(captured.path, job.output.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.path))
        XCTAssertEqual(clipboard.files, [job.output])
        XCTAssertTrue(clipboard.puts.isEmpty, "a video puts a file URL, not a picture")
        XCTAssertTrue(captured.onClipboard)
        XCTAssertEqual(captured.image, recorder.frame)
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(recorder.cancels, 0)
        XCTAssertEqual(sleeps.count, 6, "a check every half second")
        XCTAssertEqual(sleeps.reduce(0, +), 3, accuracy: 0.001)
        XCTAssertEqual(capturer.calls, 0)
        assertNothingPosted()
        XCTAssertEqual(records.last?.outcome, .done)
    }

    func testToFileKeepsTheClipboardAlone() async {
        guard case .success(let captured) = await record(to: .file) else { return XCTFail("not recorded") }
        XCTAssertFalse(captured.onClipboard)
        XCTAssertTrue(clipboard.files.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.path))
    }

    func testAnElementRecordingCropsTheWindowToTheElement() async throws {
        guard case .success(let front) = await service.readFront() else { return XCTFail("no read") }
        let ref = try XCTUnwrap(front.tree.children.first?.ref)
        guard case .success = await record(.element(ref: ref)) else { return XCTFail("not recorded") }
        XCTAssertEqual(recorder.jobs.first?.plan.crop, chart.frame)
        XCTAssertEqual(recorder.jobs.first?.plan.frame, windowFrame)
    }

    func testARegionIsRecordedFromTheDisplayWithTheRefusedWindowsLeftOut() async throws {
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "Vault", pid: 901)
        ax.windowRefs = [ref(vault, "Items", id: 6, frame: DesktopRect(x: 1000, y: 700, width: 300, height: 200))]
        guard case .success = await record(region) else { return XCTFail("not recorded") }
        let job = try XCTUnwrap(recorder.jobs.first)
        XCTAssertEqual(job.source, .display(id: 1))
        XCTAssertEqual(job.plan.crop, DesktopRect(x: 200, y: 200, width: 400, height: 200))
        XCTAssertEqual(job.refusedWindows, [6])
    }

    func testAFailedStartLeavesNoFile() async {
        recorder.starts = false
        let failed = failure(await record())
        XCTAssertFalse(failed.refused)
        XCTAssertTrue(files.list().isEmpty)
        XCTAssertTrue(clipboard.files.isEmpty)
    }

    func testAFileThatCouldNotBeFinishedIsDeleted() async {
        recorder.frame = nil
        _ = failure(await record())
        XCTAssertTrue(files.list().isEmpty)
        XCTAssertTrue(clipboard.files.isEmpty)
    }

    func testNoScreenRecordingIsAFailureBeforeTheRecorderStarts() async {
        ax.recording = false
        let failed = failure(await record())
        XCTAssertTrue(failed.message.contains("Screen Recording"))
        XCTAssertTrue(recorder.jobs.isEmpty)
    }

    // MARK: S2 the length

    func testTheLengthIsParsedAndClamped() {
        typealias R = DesktopCaptureRequest
        XCTAssertNil(R.seconds(from: [:]))
        XCTAssertNil(R.seconds(from: ["seconds": NSNull()]))
        XCTAssertEqual(R.seconds(from: ["seconds": 5])?.seconds, 5)
        XCTAssertEqual(R.seconds(from: ["seconds": 2.6])?.seconds, 3)
        XCTAssertEqual(R.seconds(from: ["seconds": "4"])?.seconds, 4)
        XCTAssertEqual(R.seconds(from: ["seconds": "a few"])?.seconds, 3)
        XCTAssertEqual(R.seconds(from: ["seconds": true])?.seconds, 3)
        XCTAssertEqual(R.seconds(from: ["seconds": Double.nan])?.seconds, 3)
        XCTAssertEqual(R.seconds(from: ["seconds": 0])?.seconds, 1)
        XCTAssertEqual(R.seconds(from: ["seconds": -4])?.seconds, 1)
        XCTAssertEqual(R.seconds(from: ["seconds": 30])?.seconds, 30)
        XCTAssertEqual(R.seconds(from: ["seconds": 30])?.tooLong, false)
        let long = R.seconds(from: ["seconds": 90])
        XCTAssertEqual(long?.seconds, 30)
        XCTAssertEqual(long?.tooLong, true)
    }

    func testAValueOver30RecordsThirtySecondsAndTheResultSaysSo() async {
        let result = await screen.perform(DesktopToolCall(name: "capture", args: ["seconds": 90, "label": "demo"]), approved: false) { _ in false }
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(sleeps.reduce(0, +), 30, accuracy: 0.001)
        XCTAssertTrue(result.text.contains("at most 30 s"), result.text)
        XCTAssertTrue(result.text.contains("Recorded 30 s"), result.text)
    }

    func testTheResultNamesThePathAndSaysThereIsNoSound() async {
        let result = await screen.perform(DesktopToolCall(name: "capture", args: ["seconds": 3, "label": "animation"]), approved: false) { _ in false }
        XCTAssertEqual(result.captured?.line, "Recorded 3 s of animation")
        XCTAssertEqual(result.captured?.thumbnail, recorder.frame?.preview)
        XCTAssertEqual(result.image, recorder.frame?.preview)
        XCTAssertTrue(result.text.contains(folder.path), result.text)
        XCTAssertTrue(result.text.contains("no sound"), result.text)
        XCTAssertTrue(result.text.contains("cmd+v"), result.text)
    }

    // MARK: S3 refused before the start

    func testARegionOverAnExcludedAppIsNotRecordedAndTheResultSaysWhy() async {
        privacy.setExcluded(["com.hush.notes"])
        let hush = CaptureApp(bundleId: "com.hush.notes", name: "Hush Notes", pid: 900)
        ax.windowRefs = [ref(hush, "Plans", id: 5, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        let failed = failure(await record(region))
        XCTAssertTrue(failed.refused)
        XCTAssertFalse(failed.message.contains("Hush"))
        XCTAssertTrue(recorder.jobs.isEmpty, "the recorder never started")
        XCTAssertTrue(files.list().isEmpty)
    }

    func testAPasswordManagerOrAPrivateWindowInTheRegionIsNotRecorded() async {
        let vault = CaptureApp(bundleId: "com.1password.1password", name: "Vault", pid: 901)
        ax.windowRefs = [ref(vault, "Items", id: 6, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        var failed = failure(await record(region))
        XCTAssertTrue(failed.message.contains("password manager"), failed.message)
        let browser = CaptureApp(bundleId: "com.google.Chrome", name: "Browser", pid: 902)
        ax.windowRefs = [ref(browser, "Tab (Incognito)", id: 7, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))]
        failed = failure(await record(region))
        XCTAssertTrue(failed.message.contains("private browser window"), failed.message)
        XCTAssertTrue(recorder.jobs.isEmpty)
    }

    func testAPasswordFieldInsideTheRectangleIsNotBlankedButRefused() async {
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [chart, secret])
        window.frame = windowFrame
        ax.window = window
        let failed = failure(await record())
        XCTAssertTrue(failed.refused)
        XCTAssertTrue(failed.message.contains("password field"), failed.message)
        XCTAssertTrue(recorder.jobs.isEmpty)
        XCTAssertEqual(records.last?.outcome, .refused)
    }

    func testAPasswordFieldOutsideTheElementDoesNotStopAnElementRecording() async throws {
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [chart, secret])
        window.frame = windowFrame
        ax.window = window
        guard case .success(let front) = await service.readFront() else { return XCTFail("no read") }
        let ref = try XCTUnwrap(front.tree.children.first { $0.description == "Revenue chart" }?.ref)
        guard case .success = await record(.element(ref: ref)) else { return XCTFail("the field is outside the element, so it is not in view") }
    }

    func testPausedOrLockedRecordsNothing() async {
        privacy.pause(for: 600, now: clock)
        var failed = failure(await record())
        XCTAssertTrue(failed.message.contains("paused"), failed.message)
        privacy.pause(for: 0, now: clock)
        privacy.setScreenLocked(true)
        failed = failure(await record(region))
        XCTAssertTrue(failed.message.contains("locked"), failed.message)
        XCTAssertTrue(recorder.jobs.isEmpty)
    }

    func testTheRefusalReachesThePillAsNotCaptured() async {
        privacy.pause(for: 600, now: clock)
        let result = await screen.perform(DesktopToolCall(name: "capture", args: ["seconds": 3]), approved: false) { _ in false }
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.captured?.line, "Not captured: Capture is paused, so nothing was captured.")
    }

    // MARK: S4 a rule changes mid-recording

    private func assertStoppedWithin(_ ticks: Int, reason: String, file: StaticString = #filePath, line: UInt = #line) async {
        let failed = failure(await record(), file: file, line: line)
        XCTAssertTrue(failed.refused, file: file, line: line)
        XCTAssertTrue(failed.message.contains(reason), failed.message, file: file, line: line)
        XCTAssertTrue(failed.message.contains("deleted"), failed.message, file: file, line: line)
        XCTAssertEqual(sleeps.count, ticks, "stopped at the first check after the change, which is within 0.5 s", file: file, line: line)
        XCTAssertEqual(recorder.cancels, 1, file: file, line: line)
        XCTAssertEqual(recorder.stops, 0, file: file, line: line)
        XCTAssertTrue(files.list().isEmpty, "the partial file is deleted", file: file, line: line)
        XCTAssertTrue(clipboard.files.isEmpty, file: file, line: line)
    }

    func testPausingCaptureStopsTheRecording() async {
        onSleep = { [unowned self] count in if count == 2 { privacy.pause(for: 600, now: clock) } }
        await assertStoppedWithin(2, reason: "capture was paused")
    }

    func testLockingTheScreenStopsTheRecording() async {
        onSleep = { [unowned self] count in if count == 1 { privacy.setScreenLocked(true) } }
        await assertStoppedWithin(1, reason: "the screen was locked")
    }

    func testTheRecordedWindowsAppBeingExcludedStopsTheRecording() async {
        onSleep = { [unowned self] count in if count == 3 { privacy.setExcluded(["com.example.notes"]) } }
        await assertStoppedWithin(3, reason: "became private or excluded")
    }

    func testTheRecordedWindowClosingStopsTheRecording() async {
        onSleep = { [unowned self] count in if count == 2 { ax.noWindows = true } }
        await assertStoppedWithin(2, reason: "became private or excluded")
    }

    func testAnExcludedWindowMovingIntoTheRegionStopsTheRecording() async {
        privacy.setExcluded(["com.hush.notes"])
        let hush = CaptureApp(bundleId: "com.hush.notes", name: "Hush Notes", pid: 900)
        ax.windowRefs = [ref(hush, "Plans", id: 5, frame: DesktopRect(x: 1200, y: 800, width: 300, height: 150))]
        onSleep = { [unowned self] count in
            if count == 2 { ax.windowRefs = [ref(hush, "Plans", id: 5, frame: DesktopRect(x: 300, y: 250, width: 300, height: 200))] }
        }
        let failed = failure(await record(region))
        XCTAssertTrue(failed.message.contains("moved into the recorded area"), failed.message)
        XCTAssertFalse(failed.message.contains("Hush"))
        XCTAssertEqual(sleeps.count, 2)
        XCTAssertEqual(recorder.jobs.first?.refusedWindows, [5], "it was left out of the picture from the start")
        XCTAssertTrue(files.list().isEmpty)
    }

    func testAPasswordFieldTakingTheFocusStopsTheRecording() async {
        onSleep = { [unowned self] count in if count == 4 { ax.focusedEl = secret } }
        await assertStoppedWithin(4, reason: "a password field took the focus")
    }

    func testTheGuardIsPure() {
        let region = DesktopRect(x: 0, y: 0, width: 400, height: 300)
        let inside = DesktopRect(x: 300, y: 200, width: 300, height: 300)
        let outside = DesktopRect(x: 500, y: 400, width: 100, height: 100)
        XCTAssertNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(region: region)))
        XCTAssertNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(windows: [.init(frame: inside, refused: false), .init(frame: outside, refused: true)], region: region)))
        XCTAssertNotNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(windows: [.init(frame: inside, refused: true)], region: region)))
        XCTAssertNotNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(block: .paused, region: region)))
        XCTAssertNotNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(block: .locked, region: region)))
        XCTAssertNotNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(region: region, recordedWindowRefused: true)))
        XCTAssertNotNil(DesktopRecordingGuard.reason(DesktopRecordingInputs(region: region, focusIsSecure: true)))
        XCTAssertTrue(DesktopRecordingGuard.reason(DesktopRecordingInputs(block: .locked, region: region))?.contains("locked") == true)
    }

    // MARK: S5 ironpet's own windows

    func testTheMacRecordersExclusionListComesFromTheOverlayRule() {
        let windows: [(id: UInt32, pid: Int32)] = [(1, 100), (2, 4242), (3, 100), (4, 5000)]
        let ids = LiveDesktopRecorder.excludedWindowIDs(windows, ownPid: 100, refused: [4, 99, 4])
        XCTAssertEqual(Set(ids), Set(DesktopOverlayWindows.excluded(windows: windows, ownPid: 100) + [4]))
        XCTAssertEqual(ids.count, 3, "no id twice, and an id that is not a window is dropped")
    }

    func testTheVideoSizeIsEvenAndAtMost1920() {
        XCTAssertEqual(DesktopRecordingGeometry.outputSize(crop: DesktopRect(x: 0, y: 0, width: 1600, height: 1000), pointPixelScale: 2).width, 1920)
        let small = DesktopRecordingGeometry.outputSize(crop: DesktopRect(x: 0, y: 0, width: 401, height: 301), pointPixelScale: 1)
        XCTAssertEqual(small.width, 400)
        XCTAssertEqual(small.height, 300)
        XCTAssertEqual(DesktopRecordingGeometry.sourceRect(of: DesktopCapturePlan(frame: DesktopRect(x: 100, y: 50, width: 800, height: 600), crop: DesktopRect(x: 150, y: 80, width: 200, height: 100))),
                       DesktopRect(x: 50, y: 30, width: 200, height: 100))
    }

    // MARK: S6 stop

    func testStopDuringARecordingDeletesTheFileAndPastesNothing() async {
        onSleep = { [unowned self] count in if count == 2 { service.cancelRecording() } }
        let failed = failure(await record())
        XCTAssertFalse(failed.refused)
        XCTAssertEqual(sleeps.count, 2)
        XCTAssertEqual(recorder.cancels, 1)
        XCTAssertEqual(recorder.stops, 0)
        XCTAssertTrue(files.list().isEmpty)
        XCTAssertTrue(clipboard.files.isEmpty)
    }

    func testTheScreenForwardsTheStopToTheService() async {
        onSleep = { [unowned self] count in if count == 1 { screen.cancelRecording() } }
        _ = failure(await record())
        XCTAssertEqual(recorder.cancels, 1)
        // The next recording is not cancelled by the old stop.
        onSleep = nil
        guard case .success = await record() else { return XCTFail("a new request starts clean") }
    }

    // MARK: S8 the clipboard and the files

    func testTheVideoFileStaysAfterTheRequestAndTheClipboardIsRestored() async {
        guard case .success(let captured) = await record() else { return XCTFail("not recorded") }
        XCTAssertEqual(clipboard.restores, 0)
        await screen.finish()
        XCTAssertEqual(clipboard.restores, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.path), "kept until the conversation is cleared")
        files.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: captured.path))
    }

    func testAClipboardThatRefusesLeavesTheFileAndSaysWhere() async {
        clipboard.accepts = false
        let failed = failure(await record())
        XCTAssertTrue(failed.message.contains(".mp4"), failed.message)
        XCTAssertEqual(files.list().count, 1)
    }
}
