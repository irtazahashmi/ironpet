import ActivityKit
import AppIntents
import IronPetIntents
import IronPetKit
import XCTest
@testable import IronPetRemote

@MainActor
private final class FakeRecorder: RoomRecording {
    private(set) var isRecording = false
    var startFailure: String?
    private(set) var starts = 0
    private(set) var stops = 0
    func start() { starts += 1; isRecording = startFailure == nil }
    func stop() { stops += 1; isRecording = false }
}

private final class ScriptedMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    private var continuation: AsyncStream<Data>.Continuation?
    func start() async throws -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }
    func stop() { continuation?.finish() }
    func emit(_ pcm: Data) { continuation?.yield(pcm) }
}

private final class RefusedMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    func start() async throws -> AsyncStream<Data> { throw MicError.denied }
    func stop() {}
}

@MainActor
private final class CountingActivity: RecordingActivityControlling {
    private(set) var starts = 0
    /// Whether the system shows the activity. False models Live Activities turned off or refused in the background.
    var shows = true
    var onStart: () -> Void = {}
    func start(startedAt: Date) -> LiveActivityStart { starts += 1; onStart(); return shows ? .shown : .disabled }
    private(set) var updates: [MeetingRecordingAttributes.ContentState] = []
    func update(_ content: MeetingRecordingAttributes.ContentState) { updates.append(content) }
    func end(_ content: MeetingRecordingAttributes.ContentState) {}
}

/// A microphone whose start never answers, as on a cold launch with the audio system busy.
private final class HangingMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    private(set) var stopped = false
    func start() async throws -> AsyncStream<Data> {
        try await Task.sleep(for: .seconds(30))
        return AsyncStream<Data>.makeStream().stream
    }
    func stop() { stopped = true }
}

@MainActor
private final class FakeActivity: RecordingActivityControlling {
    func start(startedAt: Date) -> LiveActivityStart { .shown }
    private(set) var updates: [MeetingRecordingAttributes.ContentState] = []
    func update(_ content: MeetingRecordingAttributes.ContentState) { updates.append(content) }
    func end(_ content: MeetingRecordingAttributes.ContentState) {}
}

/// The Action button and Control Center entry to a room recording. The button itself and the microphone in the background need a phone.
@MainActor
final class RoomRecordingIntentTests: XCTestCase {
    private var dir: URL!
    private var suite: String!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-intent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "ironpet-control-\(UUID().uuidString)"
        RecordingLaunch.shared.reset()
        if #available(iOS 18.0, *) { RecordingLaunch.shared.installControlHandler() }
    }

    override func tearDownWithError() throws {
        RecordingLaunch.shared.reset()
        RecordingLaunch.timeout = .seconds(10)
        try? FileManager.default.removeItem(at: dir)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    private func state() -> RecordingControlState { RecordingControlState(defaults: UserDefaults(suiteName: suite)) }

    // S1
    @available(iOS 18.0, *)
    func testTheIntentStartsARecordingWithoutOpeningTheApp() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.recorder = recorder
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(ToggleRoomRecordingIntent.openAppWhenRun, "the intent must not unlock the phone")
        XCTAssertTrue(ToggleRoomRecordingIntent() is any AudioRecordingIntent, "the system lets it record from the background")
        XCTAssertEqual(IronPetShortcuts.appShortcuts.count, 2)
    }

    // S1
    @available(iOS 18.0, *)
    func testARequestBeforeTheTabsExistWaitsForTheRecorder() async throws {
        let recorder = FakeRecorder()
        let request = Task { await RecordingLaunch.shared.toggle() }
        try await Task.sleep(for: .milliseconds(50))
        RecordingLaunch.shared.recorder = recorder
        let result = await request.value
        XCTAssertEqual(result, true)
        XCTAssertEqual(recorder.starts, 1)
    }

    private func device() -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.2:47380")!, pin: String(repeating: "a", count: 64)), token: "t", deviceID: "d")
    }

    /// A cold background launch: no tab registered a recorder. The phone's own recorder answers, paired or not.
    private func installColdFallback(phone: FakeRecorder, demo: Bool = false) {
        RecordingLaunch.shared.installFallback(isDemo: { demo }, phone: { phone })
    }

    // S1 (#929)
    @available(iOS 18.0, *)
    func testAColdLaunchStartsThePhonesOwnRecorder() async throws {
        let phone = FakeRecorder()
        installColdFallback(phone: phone)
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(phone.starts, 1)
    }

    // S3 (#929)
    @available(iOS 18.0, *)
    func testAColdLaunchStartsFromTheControlToggle() async throws {
        let phone = FakeRecorder()
        installColdFallback(phone: phone)
        var intent = SetRoomRecordingIntent()
        intent.value = true
        _ = try await intent.perform()
        XCTAssertEqual(phone.starts, 1)
    }

    // S7 (#929)
    /// No pairing, no network and no tab: the intent starts the real recorder, which saves the audio on the phone and shows the Live Activity.
    @available(iOS 18.0, *)
    func testAColdLaunchWithNoNetworkRecordsToThePhoneAndShowsTheLiveActivity() async throws {
        let mic = ScriptedMic()
        let activity = CountingActivity()
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, control: state())
        RecordingLaunch.shared.installFallback(isDemo: { false }, phone: { recorder })
        _ = try await ToggleRoomRecordingIntent().perform()
        try await wait { recorder.state == .recording }
        mic.emit(Data(repeating: 3, count: 32_000 * 2))
        recorder.stop()
        try await wait { recorder.state == .idle }
        XCTAssertEqual(activity.starts, 1)
        XCTAssertEqual(queue.pending.count, 1, "the audio is on the phone")
        XCTAssertNil(recorder.message)
    }

    // S1, S2 (#929)
    /// What `IronPetRemoteApp.init` installs, with the model and the phone released: the fallback still returns a recorder, because
    /// the closures hold them.
    @available(iOS 18.0, *)
    func testTheFallbackTheAppInstallsStillReturnsARecorderWhenNothingElseHoldsTheModelOrThePhone() async throws {
        let recorder = FakeRecorder()
        // The way `IronPetRemoteApp.init` does it. The locals of `install` are gone when it returns, so only the closures hold them.
        func install() {
            let store = MemoryCredentialStore()
            let model = AppModel(store: store)
            RecordingLaunch.shared.installFallback(isDemo: { model.phase == .demo }, phone: { recorder })
        }
        install()
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(recorder.starts, 1)
    }

    // S5 (#929)
    @available(iOS 18.0, *)
    func testARegisteredRecorderWinsOverTheFallback() async throws {
        let phone = FakeRecorder(), tabs = FakeRecorder()
        installColdFallback(phone: phone)
        RecordingLaunch.shared.recorder = tabs
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(tabs.starts, 1)
        XCTAssertEqual(phone.starts, 0)
    }

    @available(iOS 18.0, *)
    func testTheDemoHasNoFallbackRecorder() async {
        let phone = FakeRecorder()
        installColdFallback(phone: phone, demo: true)
        let state = await RecordingLaunch.shared.toggle()
        XCTAssertNil(state)
        XCTAssertEqual(phone.starts, 0)
    }

    @available(iOS 18.0, *)
    func testTheIntentThrowsWhenNoRecorderComes() async {
        RecordingLaunch.timeout = .milliseconds(50)
        do {
            _ = try await ToggleRoomRecordingIntent().perform()
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is RecordingIntentError)
        }
    }

    // S2
    @available(iOS 18.0, *)
    func testRunningTheIntentAgainStopsTheRecording() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.recorder = recorder
        _ = try await ToggleRoomRecordingIntent().perform()
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertFalse(recorder.isRecording)
    }

    // S2: the stop is the recorder's own stop, which sends the chunks as in the room recording.
    func testStoppingFromTheIntentUploadsTheRecordingAsAMeeting() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { ScriptedMic() }, activity: FakeActivity(), control: state())
        RecordingLaunch.shared.recorder = recorder
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .recording }
        let id = try XCTUnwrap(recorder.currentID)
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .idle }
        XCTAssertEqual(queue.pending.first { $0.id == id }?.stopped, true, "the recording is closed and waits for the upload")
    }

    // S2: the Action button and Control Center stop the recording, and the activity gets a phase other than recording.
    func testStoppingFromTheActionButtonOrControlShowsANonRecordingPhase() async throws {
        for useSet in [false, true] {
            let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings-\(useSet)"))
            let mic = ScriptedMic()
            let activity = FakeActivity()
            let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, control: state(), schedule: { _, _ in }, isInBackground: { false })
            RecordingLaunch.shared.recorder = recorder
            _ = await RecordingLaunch.shared.toggle()
            try await wait { recorder.state == .recording }
            mic.emit(Data(repeating: 3, count: 32_000))
            if useSet { _ = await RecordingLaunch.shared.set(false) } else { _ = await RecordingLaunch.shared.toggle() }
            try await wait { recorder.state == .idle }
            XCTAssertNotNil(activity.updates.last)
            XCTAssertNotEqual(activity.updates.last?.phase, .recording)
        }
    }

    // S1, S2: the tabs went away while the recording ran. The press must stop it and not wait for the tabs.
    @available(iOS 18.0, *)
    func testThePressStopsARecordingWhoseTabsWentAway() async throws {
        RecordingLaunch.timeout = .milliseconds(50)
        let recorder = FakeRecorder()
        RecordingLaunch.shared.recorder = recorder
        _ = try await ToggleRoomRecordingIntent().perform()
        RecordingLaunch.shared.recorder = nil
        _ = try await ToggleRoomRecordingIntent().perform()
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertFalse(recorder.isRecording)
    }

    // S1: new tabs bring a second, idle recorder. The press stops the running one and does not start another.
    @available(iOS 18.0, *)
    func testThePressStopsTheRunningRecorderWhenNewTabsRegisterAnother() async throws {
        let first = FakeRecorder()
        RecordingLaunch.shared.recorder = first
        _ = await RecordingLaunch.shared.toggle()
        let second = FakeRecorder()
        RecordingLaunch.shared.recorder = second
        _ = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.starts, 0)
        _ = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(second.starts, 1, "once the first one stopped, the new tabs' recorder is used")
        XCTAssertEqual(first.starts, 1)
    }

    // S3
    @available(iOS 18.0, *)
    func testThePressStartsARecordingWhenNoneRuns() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.recorder = recorder
        let state = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(state, true)
        XCTAssertEqual(recorder.starts, 1)
    }

    // S4: the audio before the press is closed and kept in full.
    func testStoppingKeepsTheAudioRecordedBeforeThePress() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: FakeActivity(), control: state())
        RecordingLaunch.shared.recorder = recorder
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .recording }
        let id = try XCTUnwrap(recorder.currentID)
        let pcm = Data(repeating: 1, count: 3200)
        mic.emit(pcm)
        RecordingLaunch.shared.recorder = nil
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .idle }
        let saved = try XCTUnwrap(queue.pending.first { $0.id == id })
        XCTAssertTrue(saved.stopped)
        XCTAssertEqual(saved.chunkCount, 1, "the partial last chunk is written on stop")
    }

    // S3
    func testStopInTheLiveActivityEndsTheRecordingAndALaterRunStartsANewOne() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let control = state()
        let recorder = MeetingRecorder(queue: queue, makeSource: { ScriptedMic() }, activity: FakeActivity(), control: control)
        RecordingLaunch.shared.recorder = recorder
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .recording }
        let first = recorder.currentID
        XCTAssertTrue(control.isRecording)
        _ = try await StopMeetingRecordingIntent().perform()
        try await wait { recorder.state == .idle }
        XCTAssertFalse(control.isRecording, "the shared state follows the Stop button")
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .recording }
        XCTAssertNotNil(recorder.currentID)
        XCTAssertNotEqual(recorder.currentID, first, "a new recording, not the old one")
        XCTAssertTrue(control.isRecording)
        recorder.stop()
        try await wait { recorder.state == .idle }
    }

    func testARecorderCreatedAfterACrashClearsTheStaleFlag() {
        let control = state()
        control.isRecording = true
        _ = MeetingRecorder(queue: MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings")), makeSource: { ScriptedMic() },
                            activity: FakeActivity(), control: control)
        XCTAssertFalse(control.isRecording)
    }

    // S4
    @available(iOS 18.0, *)
    func testTheControlSwitchStartsAndStopsTheRecording() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.recorder = recorder
        var on = SetRoomRecordingIntent()
        on.value = true
        _ = try await on.perform()
        _ = try await on.perform()
        XCTAssertEqual(recorder.starts, 1, "switching on while recording does not start a second one")
        var off = SetRoomRecordingIntent()
        off.value = false
        _ = try await off.perform()
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertTrue(SetRoomRecordingIntent() is any AudioRecordingIntent)
        XCTAssertTrue(SetRoomRecordingIntent() is any LiveActivityIntent, "iOS starts a Live Activity from the background only for a LiveActivityIntent (#1021)")
        XCTAssertFalse(SetRoomRecordingIntent.openAppWhenRun)
    }

    // S1, S3, S4: no tabs registered, the mode's fallback recorder runs the request.
    func testTheFallbackRecorderStartsAndStopsWithoutTabs() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.fallback = { recorder }
        let started = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(started, true)
        XCTAssertEqual(recorder.starts, 1)
        let stopped = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(stopped, false)
        XCTAssertEqual(recorder.stops, 1)
    }

    // S2: the Control Center path takes the fallback too.
    func testTheControlSetsTheStateThroughTheFallback() async throws {
        let recorder = FakeRecorder()
        RecordingLaunch.shared.fallback = { recorder }
        let on = await RecordingLaunch.shared.set(true)
        XCTAssertEqual(on, true)
        let off = await RecordingLaunch.shared.set(false)
        XCTAssertEqual(off, false)
    }

    // A recorder the tabs registered wins over the fallback.
    func testAColdFallbackYieldsToARecorderTheTabsRegistered() async throws {
        let tabs = FakeRecorder(), other = FakeRecorder()
        RecordingLaunch.shared.recorder = tabs
        RecordingLaunch.shared.fallback = { other }
        _ = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(tabs.starts, 1)
        XCTAssertEqual(other.starts, 0)
    }

    // S5: a refused microphone gives its own reason, and no recorder gives the generic text.
    func testAFailedStartNamesTheMicrophone() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { RefusedMic() }, activity: FakeActivity(), control: state())
        RecordingLaunch.shared.fallback = { recorder }
        let result = await RecordingLaunch.shared.toggle()
        XCTAssertNil(result)
        guard case .failed(let reason) = RecordingIntentError.current else { return XCTFail("expected a failure with a reason") }
        XCTAssertTrue(reason.contains("microphone"))
    }

    // S1, S6: the system ends the process of an AudioRecordingIntent that returns without a running Live Activity and recording.
    func testTheLiveActivityStartsBeforeTheMicrophoneAndTheRecordingRunsWhenTheIntentReturns() async throws {
        var order: [String] = []
        let activity = CountingActivity()
        activity.onStart = { order.append("activity") }
        let mic = ScriptedMic()
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { order.append("mic"); return mic }, activity: activity, control: state())
        RecordingLaunch.shared.fallback = { recorder }
        let result = await RecordingLaunch.shared.toggle()
        XCTAssertEqual(result, true)
        XCTAssertEqual(order, ["activity", "mic"])
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(activity.starts, 1)
    }

    // S1 (#1021)
    @available(iOS 18.0, *)
    func testTheToggleIntentIsALiveActivityIntentThatDoesNotOpenTheApp() {
        XCTAssertTrue(ToggleRoomRecordingIntent() is any AudioRecordingIntent)
        XCTAssertTrue(ToggleRoomRecordingIntent() is any LiveActivityIntent)
        XCTAssertFalse(ToggleRoomRecordingIntent.openAppWhenRun)
    }

    // S3 (#1021): a request iOS refuses names the reason and keeps the error, and the microphone never starts.
    func testARefusedLiveActivityNamesTheReasonAndTheRecordingDoesNotStart() async throws {
        for (error, expected) in [(ActivityAuthorizationError.visibility, "background"), (.targetMaximumExceeded, "most Live Activities")] {
            RecordingLaunch.shared.reset()
            var micStarted = false
            let activity = RecordingActivity(enabled: { true }, request: { _, _ in throw error })
            let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings-\(expected.count)"))
            let recorder = MeetingRecorder(queue: queue, makeSource: { micStarted = true; return ScriptedMic() }, activity: activity, control: state())
            RecordingLaunch.shared.fallback = { recorder }
            let result = await RecordingLaunch.shared.toggle()
            XCTAssertNil(result)
            XCTAssertFalse(micStarted)
            guard case .failed(let reason) = RecordingIntentError.current else { return XCTFail("expected a failure with a reason") }
            XCTAssertTrue(reason.contains("iOS refused the Live Activity"), reason)
            XCTAssertTrue(reason.contains(expected), reason)
            XCTAssertFalse(reason.contains("Settings"), "the setting is not the cause: \(reason)")
        }
    }

    func testTheIntentFailsAndNeverStartsTheMicrophoneWhenNoLiveActivityShows() async throws {
        let activity = CountingActivity()
        activity.shows = false
        var micStarted = false
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { micStarted = true; return ScriptedMic() }, activity: activity, control: state())
        RecordingLaunch.shared.fallback = { recorder }
        let result = await RecordingLaunch.shared.toggle()
        XCTAssertNil(result, "a success here would end the process in AppIntents")
        XCTAssertFalse(micStarted)
        XCTAssertFalse(recorder.isRecording)
        guard case .failed(let reason) = RecordingIntentError.current else { return XCTFail("expected a failure with a reason") }
        XCTAssertTrue(reason.contains("Live Activities"))
    }

    func testAStartThatDoesNotFinishInTimeIsStoppedAndReportedAsAFailure() async throws {
        RecordingLaunch.startTimeout = .milliseconds(100)
        defer { RecordingLaunch.startTimeout = .seconds(10) }
        let mic = HangingMic()
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: CountingActivity(), control: state())
        RecordingLaunch.shared.fallback = { recorder }
        let result = await RecordingLaunch.shared.toggle()
        XCTAssertNil(result, "reporting a start that is still pending as running ends the process in AppIntents")
        XCTAssertTrue(mic.stopped)
        guard case .failed = RecordingIntentError.current else { return XCTFail("expected a failure with a reason") }
    }

    func testNoRecorderAtAllGivesTheGenericError() async throws {
        RecordingLaunch.timeout = .milliseconds(20)
        let result = await RecordingLaunch.shared.toggle()
        XCTAssertNil(result)
        guard case .notReady = RecordingIntentError.current else { return XCTFail("expected notReady") }
    }

    // S3, S4: a paired phone with no tabs and no Mac answering records to the queue on disk and keeps the audio for later.
    func testAPairedPhoneWithNoTabsRecordsToTheQueueWithoutTheMac() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("paired"))
        let mic = ScriptedMic()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: FakeActivity(), control: state())
        RecordingLaunch.shared.fallback = { recorder }
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .recording }
        mic.emit(Data(repeating: 1, count: 3200))
        _ = await RecordingLaunch.shared.toggle()
        try await wait { recorder.state == .idle }
        XCTAssertEqual(queue.pending.count, 1, "the audio waits on the phone until the Mac is back")
        XCTAssertEqual(queue.pending.first?.stopped, true)
    }

    // The tabs and the launch path must share one recorder per queue.
    func testOneRecorderServesTheSameQueue() throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("shared"))
        XCTAssertTrue(MeetingRecorder.shared(for: queue) === MeetingRecorder.shared(for: queue))
    }
}
