import ActivityKit
import AppIntents
import AVFoundation
import IronPetKit
import XCTest
@testable import IronPetRemote

private final class FakeChannel: VoiceChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation
    /// True for a socket the system closed in the background: every send throws.
    let dead: Bool

    init(dead: Bool = false) {
        self.dead = dead
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    var starts: Int { lock.withLock { texts.compactMap(VoiceClientMessage.parse).filter { if case .start = $0 { true } else { false } }.count } }

    func send(text: String) async throws {
        if dead { throw URLError(.networkConnectionLost) }
        lock.withLock { texts.append(text) }
    }
    func send(binary: Data) async throws {}
    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }
    func close() { continuation.finish() }
}

private final class FakeMic: MicSource, @unchecked Sendable {
    var onFailure: (@Sendable (String) -> Void)?
    let error: Error?
    var onStart: () -> Void = {}
    /// A start that does not answer for this long, as with a permission prompt or a busy audio session.
    var delay: Duration?
    init(error: Error? = nil) { self.error = error }
    func start() async throws -> AsyncStream<Data> {
        onStart()
        if let delay { try await Task.sleep(for: delay) }
        if let error { throw error }
        return AsyncStream<Data>.makeStream().stream
    }
    func stop() {}
}

@MainActor
private final class SilentEngine: ClipEngine {
    var onFailure: (@MainActor (String) -> Void)?
    var onRouteChange: (@MainActor () -> Void)?
    func play(_ wav: Data, leadIn: TimeInterval, onFinish: @escaping @MainActor () -> Void) throws {}
    func stop() {}
}

private final class Idle: IdleTimerControl { var isIdleTimerDisabled = false }

@MainActor
private final class FakeActivity: VoiceActivityControlling {
    var starts = 0
    var ends = 0
    var contents: [VoiceListeningAttributes.ContentState] = []
    var lastEnd: VoiceListeningAttributes.ContentState?
    var onStart: () -> Void = {}
    var shows = true
    /// True from a start that showed until the end, as the real activity: a second start while it runs changes nothing.
    var live = false
    func start() -> LiveActivityStart {
        if live { return .shown }
        starts += 1; onStart(); live = shows
        return shows ? .shown : .disabled
    }
    func update(_ content: VoiceListeningAttributes.ContentState) { contents.append(content) }
    func end(_ content: VoiceListeningAttributes.ContentState) { ends += 1; lastEnd = content; live = false }
}

/// The Action button and lock screen entry to voice mode. What only a real phone can show (the button, the locked screen, the
/// microphone in the background) is checked by hand.
@MainActor
final class StartVoiceModeIntentTests: XCTestCase {
    private var activity = FakeActivity()
    private var channels: [FakeChannel] = []

    override func setUp() async throws {
        activity = FakeActivity()
        channels = []
        VoiceLaunch.shared.activity = activity
        pair()
    }

    override func tearDown() async throws {
        VoiceLaunch.shared.credentials = { nil }
        VoiceLaunch.shared.makeModel = VoiceLaunch.liveModel
    }

    private func pair(token: String = "token-\(UUID().uuidString)") {
        let device = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.2:47380")!, pin: String(repeating: "a", count: 64)), token: token, deviceID: "d")
        VoiceLaunch.shared.credentials = { device }
    }

    /// A model with no SwiftUI view anywhere. `sockets` are handed out in order, one per `openChannel` call.
    private func useModel(sockets: [FakeChannel], mic: FakeMic = FakeMic()) {
        var remaining = sockets
        VoiceLaunch.shared.makeModel = { _ in
            VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "launch-\(UUID().uuidString)")!,
                       openChannel: { let next = remaining.isEmpty ? sockets.last! : remaining.removeFirst(); self.channels.append(next); return next },
                       makeMic: { mic }, idleTimer: Idle())
        }
    }

    // S1
    func testARequestBuildsTheVoiceModelWithoutAnyViewAndListens() async {
        let socket = FakeChannel()
        useModel(sockets: [socket])
        let failure = await VoiceLaunch.shared.start()
        XCTAssertNil(failure)
        XCTAssertEqual(socket.starts, 1)
    }

    // S4 (#929)
    /// The Action button after a force close: the intent runs with no view and no model, and reads the pairing from the Keychain closure.
    @available(iOS 18.0, *)
    func testTheIntentOnAColdLaunchBuildsTheModelFromTheKeychainAndListens() async throws {
        let socket = FakeChannel()
        useModel(sockets: [socket])
        var reads = 0
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        VoiceLaunch.shared.credentials = { reads += 1; return device }
        _ = try await StartVoiceModeIntent().perform()
        XCTAssertEqual(reads, 1, "the pairing came from the Keychain at the time of the request")
        XCTAssertEqual(socket.starts, 1)
        XCTAssertEqual(activity.starts, 1)
    }

    // S1
    func testTheTabsAfterTheRequestShareTheModelTheRequestBuilt() async throws {
        useModel(sockets: [FakeChannel()])
        _ = await VoiceLaunch.shared.start()
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        let client = IronPetClient(endpoint: device.endpoint, token: device.token)
        let tabs = VoiceLaunch.shared.model(for: client)
        XCTAssertTrue(tabs.voiceModeOn, "the screen that shows up later must see the voice mode the request started")
    }

    // S2
    func testASocketTheSystemClosedIsReplacedAndTheRequestListens() async {
        let stale = FakeChannel(dead: true)
        let fresh = FakeChannel()
        useModel(sockets: [stale, fresh])
        let failure = await VoiceLaunch.shared.start()
        XCTAssertNil(failure)
        let deadline = Date().addingTimeInterval(5)
        while fresh.starts == 0, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(fresh.starts, 1, "the phone listens at once and the new socket gets the start when it replaces the closed one")
        await VoiceLaunch.shared.stop()
    }

    // S3
    func testAStartedRequestShowsTheLiveActivityAndEndsItWhenVoiceModeEnds() async {
        useModel(sockets: [FakeChannel()])
        _ = await VoiceLaunch.shared.start()
        XCTAssertEqual(activity.starts, 1)
        XCTAssertEqual(activity.ends, 0)
        await VoiceLaunch.shared.stop()
        XCTAssertEqual(activity.ends, 1)
    }

    // S1, S2
    func testTheLiveActivityStartsBeforeTheMicrophoneSession() async {
        var order: [String] = []
        activity.onStart = { order.append("activity") }
        let mic = FakeMic()
        mic.onStart = { order.append("mic") }
        useModel(sockets: [FakeChannel()], mic: mic)
        _ = await VoiceLaunch.shared.start()
        XCTAssertEqual(order, ["activity", "mic"], "iOS refuses a background recording session before the Live Activity shows")
    }

    // S5 (#1021): the Chat tab calls the model directly, with no VoiceLaunch.start, and still gets the activity.
    func testVoiceModeStartedFromTheChatTabShowsTheLiveActivityAndEndsItOnStop() async throws {
        useModel(sockets: [FakeChannel()])
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        XCTAssertEqual(activity.starts, 0)
        await model.voiceModeTapped()
        XCTAssertTrue(model.voiceModeOn)
        XCTAssertEqual(activity.starts, 1, "the activity shows once the microphone is open")
        await model.voiceModeTapped()
        XCTAssertEqual(activity.ends, 1)
        XCTAssertEqual(activity.lastEnd?.phase, .stopped)
    }

    // S6 (#1021): a start that fails never shows an activity, and a failure after the start ends it with the reason.
    func testNoActivityShowsWhenTheMicrophoneFailsToStart() async throws {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.denied))
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        await model.voiceModeTapped()
        XCTAssertFalse(model.voiceModeOn)
        XCTAssertEqual(activity.starts, 0, "it never claims to listen when the microphone is not open")
    }

    // S6 (#1021): the microphone dies after voice mode started listening. The activity ends and says why.
    func testTheActivityEndsWithTheReasonWhenTheMicrophoneDiesMidSession() async throws {
        let mic = FakeMic()
        useModel(sockets: [FakeChannel()], mic: mic)
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        await model.voiceModeTapped()
        XCTAssertTrue(model.voiceModeOn)
        XCTAssertEqual(activity.ends, 0)
        let reason = "The microphone was taken by a call."
        let died = try XCTUnwrap(mic.onFailure)
        died(reason)
        for _ in 0..<100 where activity.ends == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.voiceModeOn)
        XCTAssertEqual(activity.ends, 1, "it never claims to listen after the microphone is gone")
        XCTAssertEqual(activity.lastEnd?.phase, .failed)
        XCTAssertEqual(activity.lastEnd?.detail, reason)
    }

    // S1 (#1021)
    @available(iOS 18.0, *)
    func testTheIntentIsALiveActivityIntentThatDoesNotOpenTheApp() {
        XCTAssertTrue(StartVoiceModeIntent() is any AudioRecordingIntent)
        XCTAssertTrue(StartVoiceModeIntent() is any LiveActivityIntent)
        XCTAssertFalse(StartVoiceModeIntent.openAppWhenRun)
    }

    // S2 (#1021)
    func testTurnedOffLiveActivitiesSendThePersonToSettings() async {
        VoiceLaunch.shared.activity = VoiceListeningActivity(enabled: { false }, request: { _, _ in throw ActivityAuthorizationError.visibility })
        useModel(sockets: [FakeChannel()])
        let failure = await VoiceLaunch.shared.start(requireActivity: true)
        XCTAssertEqual(failure, .liveActivityUnavailable)
        XCTAssertTrue(String(localized: VoiceStartFailure.liveActivityUnavailable.localizedStringResource).contains("Settings > IronPet"))
    }

    // S3 (#1021)
    func testARefusedLiveActivityNamesTheReasonAndKeepsTheError() async throws {
        let cases: [(ActivityAuthorizationError, String)] = [(.visibility, "background"), (.targetMaximumExceeded, "most Live Activities"), (.globalMaximumExceeded, "phone already shows")]
        for (error, expected) in cases {
            VoiceLaunch.shared.activity = VoiceListeningActivity(enabled: { true }, request: { _, _ in throw error })
            useModel(sockets: [FakeChannel()])
            let failure = await VoiceLaunch.shared.start(requireActivity: true)
            guard case .liveActivityRefused(let reason)? = failure else { return XCTFail("expected a refusal, got \(String(describing: failure))") }
            XCTAssertTrue(reason.contains(expected), reason)
            let text = String(localized: VoiceStartFailure.liveActivityRefused(reason).localizedStringResource)
            XCTAssertTrue(text.contains("iOS refused the Live Activity"), text)
            XCTAssertFalse(text.contains("Settings"), text)
        }
        let refusal = LiveActivityRefusal(ActivityAuthorizationError.visibility)
        XCTAssertEqual(refusal.domain, (ActivityAuthorizationError.visibility as NSError).domain)
        XCTAssertEqual(refusal.code, (ActivityAuthorizationError.visibility as NSError).code)
        XCTAssertTrue(refusal.logText.contains(refusal.domain))
    }

    func testAnIntentFailsWithoutAMicrophoneStartWhenNoLiveActivityShows() async {
        activity.shows = false
        var micStarted = false
        let mic = FakeMic()
        mic.onStart = { micStarted = true }
        useModel(sockets: [FakeChannel()], mic: mic)
        let failure = await VoiceLaunch.shared.start(requireActivity: true)
        XCTAssertEqual(failure, .liveActivityUnavailable, "a success here would end the process in AppIntents")
        XCTAssertFalse(micStarted)
    }

    func testAnIntentFailsWhenTheMicrophoneStartIsStillPendingAtTheTimeoutAndTurnsTheLateStartOff() async throws {
        VoiceLaunch.startTimeout = .milliseconds(100)
        defer { VoiceLaunch.startTimeout = .seconds(10) }
        let mic = FakeMic()
        mic.delay = .milliseconds(400)
        useModel(sockets: [FakeChannel()], mic: mic)
        let failure = await VoiceLaunch.shared.start(requireActivity: true)
        XCTAssertNotNil(failure, "a success here, with the microphone still starting, would end the process in AppIntents")
        XCTAssertEqual(activity.ends, 1)
        // The start finishes after the request gave up, and voice mode goes off again.
        try await Task.sleep(for: .milliseconds(800))
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        XCTAssertFalse(VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token)).voiceModeOn)
    }

    func testATapOnThePetStillListensWithoutALiveActivity() async {
        activity.shows = false
        useModel(sockets: [FakeChannel()])
        let failure = await VoiceLaunch.shared.start()
        XCTAssertNil(failure)
    }

    func testTheSpeechModelsDoNotLoadWhileARequestStartsTheMicrophone() async {
        var loads = 0
        let model = VoiceModel(player: ReplyPlayer(engine: SilentEngine()), defaults: UserDefaults(suiteName: "gate-\(UUID().uuidString)")!,
                               openChannel: { FakeChannel() }, makeMic: { FakeMic() }, idleTimer: Idle())
        model.warmUp = { loads += 1 }
        LaunchGate.shared.enter()
        model.warmModels()
        XCTAssertEqual(loads, 0)
        LaunchGate.shared.leave()
        model.warmModels()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(loads, 1)
    }

    func testAFailedRequestEndsTheLiveActivity() async {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.denied))
        _ = await VoiceLaunch.shared.start()
        XCTAssertEqual(activity.starts, 1)
        XCTAssertEqual(activity.ends, 1)
    }

    // S3
    func testACallSaysTheMicrophoneIsBusyOnce() async {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.busy))
        let failure = await VoiceLaunch.shared.start()
        XCTAssertEqual(failure, .microphoneBusy)
        let text = String(localized: VoiceStartFailure.microphoneBusy.localizedStringResource)
        XCTAssertTrue(text.contains("another app"))
        XCTAssertEqual(text.components(separatedBy: "microphone is busy").count, 2)
    }

    // S4
    func testAnActivationErrorFromACallOrAnotherAppMapsToBusy() {
        for code in [AVAudioSession.ErrorCode.insufficientPriority, .cannotInterruptOthers, .isBusy] {
            let error = NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)
            guard case .busy = EngineMicSource.micError(forActivation: error) else { return XCTFail("\(code) is not reported as busy") }
        }
    }

    // S4
    func testTheHardwareErrorAfterAResetMapsToInterruptedWithoutTheCode() {
        let what = NSError(domain: NSOSStatusErrorDomain, code: 2_003_329_396)
        guard case .interrupted = EngineMicSource.micError(forActivation: what) else { return XCTFail("expected interrupted") }
        let text = EngineMicSource.micError(forActivation: what).errorDescription ?? ""
        XCTAssertFalse(text.contains("2003329396"), text)
    }

    // S4
    func testAnUnknownActivationErrorKeepsItsCodeOutOfTheNotice() {
        let other = NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.cannotStartRecording.rawValue)
        guard case .unavailable(let reason) = EngineMicSource.micError(forActivation: other) else { return XCTFail("expected unavailable") }
        XCTAssertFalse(reason.contains("\(other.code)"), reason)
    }

    // S4
    func testTheDeniedNoticeSaysWhereToAllowIt() {
        XCTAssertTrue(String(localized: VoiceStartFailure.microphoneDenied.localizedStringResource).contains("Settings > IronPet > Microphone"))
    }

    func testTheUnavailableNoticeStatesThePrefixOnce() async {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.unavailable("Session activation failed")))
        let failure = await VoiceLaunch.shared.start()
        let text = String(localized: (failure ?? .notPaired).localizedStringResource)
        XCTAssertEqual(text, "The microphone is not available: Session activation failed")
    }

    // S2
    func testAUsableInputFormatPassesTheCheckBeforeTheTap() throws {
        let usable = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        XCTAssertNoThrow(try EngineMicSource.requireUsable(usable))
    }

    // S4
    func testTheSessionIsMixableSoABackgroundIntentCanActivateIt() {
        XCTAssertTrue(EngineMicSource.sessionOptions.contains(.mixWithOthers), "without it iOS answers cannotInterruptOthers from the background")
    }

    // S2
    func testEveryMicrophoneFailureEndsWithTheFullReasonAndTheNoticePrefixOnce() async {
        let reasons = ["the microphone reports no input format", "Session activation failed (code 561145187)", "engine start failed"]
        for reason in reasons {
            pair() // a new token, because the launch keeps one model per pairing
            useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.unavailable(reason)))
            let failure = await VoiceLaunch.shared.start()
            let text = String(localized: (failure ?? .notPaired).localizedStringResource)
            XCTAssertTrue(text.hasSuffix(reason), text)
            XCTAssertEqual(text.components(separatedBy: "The microphone is not available:").count, 2, text)
        }
    }

    // S4
    func testNoPairingSaysTheAppIsNotPaired() async {
        VoiceLaunch.shared.credentials = { nil }
        let failure = await VoiceLaunch.shared.start()
        XCTAssertEqual(failure, .notPaired)
    }

    // S1 (#932)
    func testAMacThatDoesNotAnswerStillListensAndTheLiveActivityShowsConnecting() async {
        useModel(sockets: [FakeChannel(dead: true)])
        let failure = await VoiceLaunch.shared.start()
        XCTAssertNil(failure)
        XCTAssertTrue(activity.contents.contains { $0.phase == .connecting })
        XCTAssertEqual(activity.ends, 0)
        await VoiceLaunch.shared.stop()
    }

    // S4
    func testADeniedMicrophoneSaysSo() async {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.denied))
        let failure = await VoiceLaunch.shared.start()
        XCTAssertEqual(failure, .microphoneDenied)
    }

    // S4
    func testAMicrophoneThatCannotStartNamesTheReason() async {
        useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.unavailable("the session is busy")))
        let failure = await VoiceLaunch.shared.start()
        guard case .microphoneUnavailable(let reason) = failure else { return XCTFail("got \(String(describing: failure))") }
        XCTAssertTrue(reason.contains("the session is busy"))
    }

    // S4
    func testEachReasonHasItsOwnMessage() {
        let reasons: [VoiceStartFailure] = [.notPaired, .macUnreachable, .microphoneDenied, .microphoneBusy, .microphoneInterrupted, .microphoneUnavailable("x")]
        let texts = Set(reasons.map { String(localized: $0.localizedStringResource) })
        XCTAssertEqual(texts.count, reasons.count)
    }

    // S1
    @available(iOS 18.0, *)
    func testTheIntentStartsVoiceModeAndIsOfferedToShortcuts() async throws {
        let socket = FakeChannel()
        useModel(sockets: [socket])
        _ = try await StartVoiceModeIntent().perform()
        XCTAssertEqual(socket.starts, 1)
        XCTAssertFalse(StartVoiceModeIntent.openAppWhenRun, "the intent must not unlock the phone")
        XCTAssertTrue(StartVoiceModeIntent() is any AudioRecordingIntent, "the system lets it record from the background")
        XCTAssertEqual(IronPetShortcuts.appShortcuts.count, 2, "voice mode and the room recording")
    }

    // S5: the second run stops voice mode, the third starts it again.
    @available(iOS 18.0, *)
    func testRunningTheIntentAgainStopsVoiceModeAndAThirdRunStartsItAgain() async throws {
        useModel(sockets: [FakeChannel()])
        _ = try await StartVoiceModeIntent().perform()
        let device = try XCTUnwrap(VoiceLaunch.shared.credentials())
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        XCTAssertTrue(model.voiceModeOn)
        _ = try await StartVoiceModeIntent().perform()
        XCTAssertFalse(model.voiceModeOn)
        XCTAssertEqual(activity.ends, 1)
        _ = try await StartVoiceModeIntent().perform()
        XCTAssertTrue(model.voiceModeOn)
        XCTAssertEqual(activity.starts, 2)
    }

    @available(iOS 18.0, *)
    func testTheIntentThrowsTheReasonListeningCannotStart() async {
        VoiceLaunch.shared.credentials = { nil }
        do {
            _ = try await StartVoiceModeIntent().perform()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? VoiceStartFailure, .notPaired)
        }
    }

    /// App Store Connect rejects an upload whose intent titles, descriptions or phrases name an Apple product (ITMS-90626).
    /// This reads the metadata Xcode extracts into the app, which is what App Store Connect checks.
    func testTheIntentMetadataNamesNoAppleProduct() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents"))
        let metadata = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(metadata.contains("Starts listening"), "the metadata should hold the voice mode intent")
        for name in ["Mac", "iPhone", "iPad", "Siri", "Apple Watch"] {
            XCTAssertNil(metadata.range(of: "\\b\(name)\\b", options: [.regularExpression, .caseInsensitive]),
                         "the intent metadata names \(name), which App Store Connect rejects")
        }
    }

    // S3
    func testTheAppKeepsRecordingAndPlayingWithTheScreenLocked() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertEqual(modes, ["audio"])
    }

    // MARK: Tap on the pet (#582)

    // S1
    func testATapOnThePetStartsVoiceModeThroughTheSharedLaunch() async {
        let socket = FakeChannel()
        useModel(sockets: [socket])
        let failure = await VoiceLaunch.shared.toggle()
        XCTAssertNil(failure)
        XCTAssertEqual(socket.starts, 1)
        XCTAssertEqual(activity.starts, 1, "the Live Activity shows, as for the Action button")
        let device = VoiceLaunch.shared.credentials()!
        XCTAssertTrue(VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token)).voiceModeOn)
    }

    // S2
    func testASecondTapEndsVoiceModeAndTheListeningLabelGoesAway() async {
        useModel(sockets: [FakeChannel()])
        _ = await VoiceLaunch.shared.toggle()
        let device = VoiceLaunch.shared.credentials()!
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        XCTAssertEqual(PetStatusLabel.text(mood: "idle", voiceOn: model.voiceModeOn, recording: model.state == .recording, failure: nil), "Listening")
        let failure = await VoiceLaunch.shared.toggle()
        XCTAssertNil(failure)
        XCTAssertFalse(model.voiceModeOn)
        XCTAssertEqual(activity.ends, 1)
        XCTAssertNotEqual(PetStatusLabel.text(mood: "idle", voiceOn: model.voiceModeOn, recording: model.state == .recording, failure: nil), "Listening")
    }

    // S3
    func testATapThatCannotStartShowsTheReasonAndNeverListening() async {
        let cases: [(VoiceStartFailure, () -> Void)] = [
            (.microphoneDenied, { self.useModel(sockets: [FakeChannel()], mic: FakeMic(error: MicError.denied)) }),
            (.notPaired, { VoiceLaunch.shared.credentials = { nil } }),
        ]
        for (expected, arrange) in cases {
            pair()
            arrange()
            let failure = await VoiceLaunch.shared.toggle()
            XCTAssertEqual(failure, expected)
            let label = PetStatusLabel.text(mood: "listening", voiceOn: false, recording: false, failure: failure)
            XCTAssertEqual(label, String(localized: expected.localizedStringResource))
            XCTAssertNotEqual(label, "Listening")
        }
    }

    // S4
    func testVoiceModeStartedFromThePetEndsFromTheLiveActivityAndTheModel() async {
        useModel(sockets: [FakeChannel()])
        _ = await VoiceLaunch.shared.toggle()
        let device = VoiceLaunch.shared.credentials()!
        let model = VoiceLaunch.shared.model(for: IronPetClient(endpoint: device.endpoint, token: device.token))
        await VoiceLaunch.shared.stop()
        XCTAssertFalse(model.voiceModeOn, "one session: the Stop button of the Live Activity ends what the pet started")

        // Started by the Action button (VoiceLaunch.start), ended by a tap on the pet.
        _ = await VoiceLaunch.shared.start()
        XCTAssertTrue(model.voiceModeOn)
        _ = await VoiceLaunch.shared.toggle()
        XCTAssertFalse(model.voiceModeOn)

        // Started by the pet, ended by the composer button (the model's own toggle).
        _ = await VoiceLaunch.shared.toggle()
        XCTAssertTrue(model.voiceModeOn)
        await model.voiceModeTapped()
        XCTAssertFalse(model.voiceModeOn)
    }

    // S5
    func testTheMacListeningMoodIsNotShownAsListeningWithoutTheMicrophone() {
        XCTAssertNotEqual(PetStatusLabel.text(mood: "listening", voiceOn: false, recording: false, failure: nil), "Listening")
        XCTAssertEqual(PetStatusLabel.text(mood: "listening", voiceOn: true, recording: true, failure: nil), "Listening")
    }

    func testThePetLabelShowsTheMoodWhenVoiceModeIsOff() {
        XCTAssertEqual(PetStatusLabel.text(mood: "idle", voiceOn: false, recording: false, failure: nil), PetMoodLabel.text("idle"))
        XCTAssertNotEqual(PetStatusLabel.text(mood: "idle", voiceOn: true, recording: false, failure: nil), "Listening",
                          "voice mode on but the microphone closed (the reply plays) is not listening")
    }
}
