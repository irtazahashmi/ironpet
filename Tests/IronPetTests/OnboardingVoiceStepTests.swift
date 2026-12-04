@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The Voice step's model: picking on-device starts both downloads, the user can leave while they run, and the ready screen
/// follows them. Models and settings are fakes, so nothing downloads and no config file is written.
@MainActor
final class OnboardingVoiceStepTests: XCTestCase {
    /// A latch: `wait` returns at once when `open` already ran, so a test cannot lose the signal and hang.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if isOpen { lock.unlock(); continuation.resume() } else { waiters.append(continuation); lock.unlock() }
            }
        }
        func open() {
            lock.lock()
            isOpen = true
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private var savedLive: SettingsAPI!
    private var directory: URL!

    override func setUp() {
        savedLive = SettingsAPI.live
        SettingsAPI.live = SettingsAPI(store: ConfigStore(memory: Config()))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-onboarding-voice-\(UUID().uuidString)")
    }

    override func tearDown() {
        SettingsAPI.live = savedLive
        try? FileManager.default.removeItem(at: directory)
    }

    private func models(gate: Gate? = nil) -> OnDeviceVoiceModels {
        let suite = "ironpet.test.onboardingvoice." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        final class Files: @unchecked Sendable { var present: Set<OnDeviceVoiceModels.Kind> = [] }
        let files = Files()
        return OnDeviceVoiceModels(
            defaults: defaults, engine: nil,
            download: { kind, progress in
                progress(0.5)
                if kind == .transcription { await gate?.wait() }
                files.present.insert(kind)
            },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { files.present.remove($0) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    private func model(_ models: OnDeviceVoiceModels, preview: @escaping (String) async throws -> Void = { _ in }) -> OnboardingModel {
        var flow = OnboardingFlow(steps: [.welcome, .voice, .ready])
        flow.next()
        let store = OnboardingStore(file: directory.appendingPathComponent("onboarding.json"))
        let pet = PetStepModel(creation: PetCreation(creator: NeverCreator()) { _ in "" }, entries: [])
        return OnboardingModel(flow: flow, store: store, agent: OnboardingAgentModel(), pet: pet, composio: ComposioAPI(store: .unsupported, transport: { _ in (Data(), 404) }), openSettings: { _ in }, voiceModels: models, previewVoice: preview)
    }

    // MARK: S1

    func testPickingOnDeviceStartsBothDownloadsAndTryMyVoiceWaitsForTheModels() async throws {
        try XCTSkipUnless(OnDeviceVoiceModels.isSupported, "needs Apple silicon")
        let gate = Gate()
        let models = models(gate: gate)
        let model = model(models)
        model.voiceSelection = .onDevice
        model.confirmVoice()

        XCTAssertEqual(model.flow.current, .voice, "the step stays open so the progress rows show")
        XCTAssertEqual(model.voiceConfirmed, .onDevice)
        XCTAssertEqual(SettingsAPI.live.config.voice.provider, .onDevice)
        XCTAssertTrue(models.isDownloading)
        for kind in OnDeviceVoiceModels.Kind.allCases {
            XCTAssertEqual(models.state(kind), .downloading(fraction: 0))
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(models.isReady, "Try my voice stays off while a download runs")

        gate.open()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady, "Try my voice turns on")
    }

    func testTryMyVoicePlaysTheSampleOnce() async throws {
        var spoken: [String] = []
        let model = model(models()) { spoken.append($0) }
        model.tryVoice(name: "Ghost")
        model.tryVoice(name: "Ghost")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(spoken.count, 1)
        XCTAssertTrue(spoken[0].contains("Ghost"))
        XCTAssertFalse(model.tryingVoice)
    }

    func testAPlaybackErrorShowsUnderTheButton() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "no engine" } }
        let model = model(models()) { _ in throw Boom() }
        model.tryVoice(name: "Ghost")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.tryError, "no engine")
    }

    // MARK: S2

    func testContinuingDuringTheDownloadLeavesItRunningAndTheReadyScreenShowsItsState() async throws {
        try XCTSkipUnless(OnDeviceVoiceModels.isSupported, "needs Apple silicon")
        let gate = Gate()
        let models = models(gate: gate)
        let model = model(models)
        model.voiceSelection = .onDevice
        model.confirmVoice()
        model.next()

        XCTAssertEqual(model.flow.current, .ready)
        XCTAssertTrue(models.isDownloading, "leaving the step does not cancel the download")
        let row = try XCTUnwrap(model.flow.summary.first { $0.step == .voice })
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: try XCTUnwrap(row.detail), status: models.onboardingStatus).hasPrefix("On this Mac · downloading"), true)

        gate.open()
        await models.waitForDownloads()
        XCTAssertEqual(OnboardingVoice.readyDetail(answer: try XCTUnwrap(row.detail), status: models.onboardingStatus), "On this Mac · ready")
    }

    func testAnswerSurvivesARestartSoTheStepReopensOnTheProgressRows() throws {
        try XCTSkipUnless(OnDeviceVoiceModels.isSupported, "needs Apple silicon")
        let first = model(models())
        first.voiceSelection = .onDevice
        first.confirmVoice()
        let store = OnboardingStore(file: directory.appendingPathComponent("onboarding.json"))
        let flow = OnboardingFlow(progress: try XCTUnwrap(store.load()))
        XCTAssertEqual(OnboardingModel.confirmedVoice(flow), .onDevice)
    }

    func testNotNowStopsTheDownloadPutsTheSettingsBackAndSkipsTheStep() async throws {
        try XCTSkipUnless(OnDeviceVoiceModels.isSupported, "needs Apple silicon")
        let gate = Gate()
        let models = models(gate: gate)
        let model = model(models)
        model.voiceSelection = .onDevice
        model.confirmVoice()
        model.declineOnDeviceVoice()
        gate.open()
        await models.waitForDownloads()

        XCTAssertEqual(SettingsAPI.live.config.voice, Config.Voice())
        XCTAssertEqual(model.flow.current, .ready)
        XCTAssertTrue(model.flow.progress.skipped.contains(.voice))
        XCTAssertFalse(models.isReady)
    }

    // MARK: S3 the API card

    func testAFailingAPIShowsTheErrorInTheCardAndStoresNothing() async throws {
        let model = model(models())
        model.voiceCheck = VoiceAPICheck(session: FailingAPI.session, timeout: 5)
        model.voiceSelection = .api
        model.apiURL = "https://api.example.com/v1"
        model.apiKey = "sk-wrong"
        model.confirmVoice()
        XCTAssertTrue(model.apiChecking)
        try await waitUntil { !model.apiChecking }

        XCTAssertTrue(model.apiError?.contains("401") == true, "\(String(describing: model.apiError))")
        XCTAssertEqual(model.flow.current, .voice, "a failed check keeps the user on the step")
        XCTAssertNil(model.flow.answer(for: .voice))
        XCTAssertEqual(SettingsAPI.live.config.voice, Config.Voice(), "settings stay as they were")
        XCTAssertEqual(model.apiKey, "sk-wrong", "the user can correct the key")
    }

    func testSkippingWhileTheAPICheckRunsSavesNothingAndDoesNotMove() async throws {
        let model = model(models())
        model.voiceCheck = VoiceAPICheck(session: AcceptingAPI.session, timeout: 5)
        model.voiceSelection = .api
        model.apiURL = "https://api.example.com/v1"
        model.apiKey = "sk-ok"
        model.confirmVoice()
        model.skip()
        XCTAssertEqual(model.flow.current, .ready)
        try await waitUntil { !model.apiChecking }

        XCTAssertEqual(model.flow.current, .ready, "a late check result must not move the flow")
        XCTAssertNil(model.flow.answer(for: .voice))
        XCTAssertEqual(SettingsAPI.live.config.voice, Config.Voice(), "settings stay as they were")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 50_000_000) }
    }
}

/// The pet step is not under test, so its creator never runs.
@MainActor private final class NeverCreator: PetCreator {
    func create(description: String) async throws -> URL { throw CancellationError() }
}

/// An API that answers 401 to everything.
private final class FailingAPI: URLProtocol, @unchecked Sendable {
    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingAPI.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":{"message":"Incorrect API key"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// An API that accepts every clip.
private final class AcceptingAPI: URLProtocol, @unchecked Sendable {
    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AcceptingAPI.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"text":""}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
