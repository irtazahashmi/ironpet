import AVFoundation
import XCTest
@testable import IronPetRemote

private final class FakeSession: MicAudioSession, @unchecked Sendable {
    private let lock = NSLock()
    private var _activations = 0
    private var _mainThread = false
    private var _failures: [Error] = []
    var activations: Int { lock.withLock { _activations } }
    var ranOnMain: Bool { lock.withLock { _mainThread } }
    /// The next activations throw these, in order.
    func failNext(_ errors: [Error]) { lock.withLock { _failures = errors } }

    private var _deactivations = 0
    var deactivations: Int { lock.withLock { _deactivations } }
    func deactivate() async { lock.withLock { _deactivations += 1 } }

    func activate(voiceProcessing: Bool) async throws {
        let failure: Error? = lock.withLock {
            _activations += 1
            if Thread.isMainThread { _mainThread = true }
            return _failures.isEmpty ? nil : _failures.removeFirst()
        }
        if let failure { throw failure }
    }
}

private final class FakeEngine: MicEngine, @unchecked Sendable {
    var format: AVAudioFormat
    var startError: Error?
    private let lock = NSLock()
    private var _starts = 0
    private var _stops = 0
    private var _onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var starts: Int { lock.withLock { _starts } }
    var stops: Int { lock.withLock { _stops } }
    var configurationChangeSource: AnyObject? { self }

    init() { format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)! }

    func prepareInput(voiceProcessing: Bool) throws -> AVAudioFormat { format }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        if let startError { throw startError }
        lock.withLock { _starts += 1; _onBuffer = onBuffer }
    }

    func stop() { lock.withLock { _stops += 1; _onBuffer = nil } }

    func hear() {
        let handler = lock.withLock { _onBuffer }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = 4800
        handler?(buffer)
    }
}

/// An engine whose input reports 0 Hz, which is what a session without an input route hands out.
private final class SilentInputEngine: MicEngine, @unchecked Sendable {
    private(set) var started = false
    var configurationChangeSource: AnyObject? { self }
    func prepareInput(voiceProcessing: Bool) throws -> AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 0, channels: 0, interleaved: false) ?? AVAudioFormat(standardFormatWithSampleRate: 0, channels: 0)!
    }
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws { started = true }
    func stop() {}
}

private final class Notices: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [String] = []
    func add(_ text: String) { lock.withLock { _all.append(text) } }
    var all: [String] { lock.withLock { _all } }
    var first: String? { all.first }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    func next() -> Int { lock.withLock { _value += 1; return _value } }
    func add() { _ = next() }
    var value: Int { lock.withLock { _value } }
}

private final class Engines: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [FakeEngine] = []
    func make() -> FakeEngine {
        let engine = FakeEngine()
        lock.withLock { made.append(engine) }
        return engine
    }
    var all: [FakeEngine] { lock.withLock { made } }
}

final class MicRecoveryTests: XCTestCase {
    private var center = NotificationCenter()

    override func setUp() { center = NotificationCenter() }

    private func source(_ session: FakeSession, _ engines: Engines, delay: Duration = .milliseconds(10), silence: Duration = .seconds(60)) -> EngineMicSource {
        EngineMicSource(voiceProcessing: true, session: session, makeEngine: { engines.make() }, requestPermission: { true }, center: center,
                        rebuildDelay: delay, silenceTimeout: silence)
    }

    private func interruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = true) {
        var info: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: type.rawValue]
        if type == .ended, shouldResume { info[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: info)
    }

    private func until(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    // S1
    func testAnInterruptionStopsTheEngineAndTheEndRebuildsSoTheMicHearsAgain() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let failures = Notices()
        mic.onFailure = { failures.add($0) }
        let stream = try await mic.start()
        let heard = Counter()
        let reader = Task { for await _ in stream { heard.add() } }
        engines.all[0].hear()

        interruption(.began)
        await until("the engine to stop") { engines.all[0].stops >= 1 }
        XCTAssertEqual(engines.all.count, 1, "nothing rebuilds while the interruption lasts")

        interruption(.ended)
        await until("a second engine") { engines.all.count == 2 && engines.all[1].starts == 1 }
        XCTAssertEqual(session.activations, 2, "one activation for the start and one for the rebuild")
        engines.all[1].hear()
        await until("audio from the new engine") { heard.value == 2 }
        XCTAssertTrue(failures.all.isEmpty, "no notice: \(failures.all)")
        mic.stop()
        reader.cancel()
    }

    // S1
    func testAConfigurationChangeDuringAnInterruptionRebuildsOnlyWhenItEnds() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        interruption(.began)
        await until("the engine to stop") { engines.all[0].stops >= 1 }
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(session.activations, 1, "the session is not activated under a call")
        interruption(.ended)
        await until("a second engine") { engines.all.count == 2 && engines.all[1].starts == 1 }
        XCTAssertEqual(session.activations, 2)
        mic.stop()
    }

    // S1
    func testAnInterruptionThatEndsWithoutShouldResumeEndsTheMicWithANotice() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let failures = Notices()
        mic.onFailure = { failures.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        interruption(.began)
        await until("the engine to stop") { engines.all[0].stops >= 1 }
        interruption(.ended, shouldResume: false)
        await until("a notice") { failures.first != nil }
        XCTAssertEqual(engines.all.count, 1, "no rebuild without shouldResume")
        await until("the session to be released") { session.deactivations >= 1 }
    }

    // S2
    func testStoppingTheMicDeactivatesTheSessionSoTheNextStartIsNotBusy() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        _ = try await mic.start()
        mic.stop()
        await until("the session to be released") { session.deactivations >= 1 }
    }

    // S2
    func testAFailedEngineStartReleasesTheSession() async {
        let session = FakeSession(), engines = Engines()
        let mic = EngineMicSource(voiceProcessing: true, session: session, makeEngine: { let e = engines.make(); e.startError = MicError.busy; return e },
                                  requestPermission: { true }, center: center)
        _ = try? await mic.start()
        await until("the session to be released") { session.deactivations >= 1 }
    }

    // S4
    func testARouteChangeThatRemovesTheInputRebuildsOnTheNewRoute() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        center.post(name: AVAudioSession.routeChangeNotification, object: nil,
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        await until("a second engine") { engines.all.count == 2 && engines.all[1].starts == 1 }
        mic.stop()
    }

    // S2
    func testABurstOfConfigurationChangesRebuildsOnce() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, delay: .milliseconds(100))
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        for _ in 0..<5 { center.post(name: .AVAudioEngineConfigurationChange, object: nil) }
        await until("the rebuild") { engines.all.count == 2 && engines.all[1].starts == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(engines.all.count, 2)
        XCTAssertEqual(session.activations, 2)
        XCTAssertGreaterThanOrEqual(engines.all[0].stops, 1, "the old engine is torn down")
        mic.stop()
    }

    // S2
    func testAMediaServicesResetRebuildsTheSessionAndTheEngine() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        await until("the rebuild") { engines.all.count == 2 && engines.all[1].starts == 1 }
        XCTAssertEqual(session.activations, 2)
        mic.stop()
    }

    // S2
    func testNoEngineStartsOnAZeroHertzInput() async {
        let session = FakeSession()
        let silent = SilentInputEngine()
        let mic = EngineMicSource(session: session, makeEngine: { silent }, requestPermission: { true }, center: center)
        do {
            let stream = try await mic.start()
            defer { withExtendedLifetime(stream) {} }
            XCTFail("a 0 Hz input must not start")
        } catch {
            XCTAssertTrue(error is MicError)
        }
        XCTAssertFalse(silent.started)
    }

    // S2
    func testARebuildThatFindsNoInputEndsWithANoticeInsteadOfStartingTheEngine() async throws {
        let session = FakeSession()
        let first = FakeEngine()
        let silent = SilentInputEngine()
        let made = Counter()
        let mic = EngineMicSource(session: session, makeEngine: { () -> MicEngine in made.next() == 1 ? first : silent },
                                  requestPermission: { true }, center: center, rebuildDelay: .milliseconds(10))
        let notices = Notices()
        mic.onFailure = { notices.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)
        await until("the notice") { notices.first != nil }
        XCTAssertFalse(silent.started)
        XCTAssertFalse(notices.first?.contains("200332") ?? true, "the raw code stays out of the notice")
    }

    // S2
    func testRebuildsThatKeepFailingStopInsteadOfLooping() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, delay: .zero)
        let notices = Notices()
        mic.onFailure = { notices.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        for round in 1...(EngineMicSource.maxRebuilds + 1) where notices.first == nil {
            center.post(name: .AVAudioEngineConfigurationChange, object: nil)
            await until("round \(round)") { notices.first != nil || engines.all.count == round + 1 }
        }
        XCTAssertNotNil(notices.first)
        XCTAssertLessThanOrEqual(engines.all.count, EngineMicSource.maxRebuilds + 1)
        XCTAssertFalse(notices.first?.contains("Siri") ?? true, "no interruption happened, so the limit does not blame a call or Siri")
    }

    // S6 (#1080)
    func testARebuildThatFailsAfterAnInterruptionNamesACallOrSiri() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let notices = Notices()
        mic.onFailure = { notices.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        interruption(.began)
        await until("the engine to stop") { engines.all[0].stops >= 1 }
        session.failNext([NSError(domain: NSOSStatusErrorDomain, code: EngineMicSource.hardwareUnspecified)])
        interruption(.ended)
        await until("the notice") { notices.first != nil }
        XCTAssertTrue(notices.first?.contains("call or Siri") ?? false, "got \(notices.all)")
    }

    // S6 (#1080)
    func testARebuildThatFailsWithNoInterruptionDoesNotNameACallOrSiri() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let notices = Notices()
        mic.onFailure = { notices.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        session.failNext([NSError(domain: NSOSStatusErrorDomain, code: EngineMicSource.hardwareUnspecified)])
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)
        await until("the notice") { notices.first != nil }
        XCTAssertFalse(notices.first?.contains("Siri") ?? true, "got \(notices.all)")
        XCTAssertFalse(notices.first?.contains("call") ?? true, "got \(notices.all)")
    }

    // S6 (#1080)
    func testAnInterruptionBeforeTheLastStartDoesNotBlameTheNextOne() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        _ = try await mic.start()
        interruption(.began)
        await until("the engine to stop") { engines.all[0].stops >= 1 }
        mic.stop()
        session.failNext([NSError(domain: NSOSStatusErrorDomain, code: EngineMicSource.hardwareUnspecified)])
        do {
            _ = try await mic.start()
            XCTFail("activation failed")
        } catch let error as MicError {
            guard case .unavailable = error else { return XCTFail("got \(error)") }
        }
    }

    // S2
    func testAnEngineThatStopsDeliveringBuffersIsRebuilt() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, silence: .milliseconds(200))
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        engines.all[0].hear()
        await until("the watchdog rebuild") { engines.all.count == 2 && engines.all[1].starts == 1 }
        XCTAssertGreaterThanOrEqual(engines.all[0].stops, 1)
        XCTAssertEqual(session.activations, 2)
        mic.stop()
    }

    // S2
    func testAnEngineThatKeepsDeliveringBuffersIsLeftAlone() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, silence: .milliseconds(400))
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        for _ in 0..<10 {
            engines.all[0].hear()
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(engines.all.count, 1)
        mic.stop()
    }

    // S2
    func testASilentEngineThatKeepsFailingEndsWithANoticeAtTheRebuildCap() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, delay: .zero, silence: .milliseconds(100))
        let notices = Notices()
        mic.onFailure = { notices.add($0) }
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        await until("the notice") { notices.first != nil }
        XCTAssertLessThanOrEqual(engines.all.count, EngineMicSource.maxRebuilds + 1)
    }

    // S2
    func testAnInterruptionIsNotMistakenForSilence() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines, silence: .milliseconds(100))
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        interruption(.began)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(engines.all.count, 1, "nothing rebuilds while a call holds the session")
        mic.stop()
    }

    // S3
    func testTheSessionIsActivatedOnceAndOffTheMainThreadPerStart() async throws {
        let session = FakeSession(), engines = Engines()
        let mic = source(session, engines)
        let stream = try await mic.start()
        defer { withExtendedLifetime(stream) {} }
        XCTAssertEqual(session.activations, 1)
        XCTAssertFalse(session.ranOnMain)
        mic.stop()
    }

    // S4
    func testAFailedActivationThrowsAPlainNoticeWithoutTheCode() async {
        let session = FakeSession(), engines = Engines()
        session.failNext([NSError(domain: NSOSStatusErrorDomain, code: 2_003_329_396)])
        let mic = source(session, engines)
        do {
            let stream = try await mic.start()
            defer { withExtendedLifetime(stream) {} }
            XCTFail("activation failed")
        } catch let error as MicError {
            guard case .unavailable = error else { return XCTFail("got \(error)") }
            XCTAssertFalse(error.localizedDescription.contains("2003329396"))
            XCTAssertFalse(error.localizedDescription.contains("Siri"), "no interruption happened, so no call or Siri is named")
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertTrue(engines.all.isEmpty, "no engine is built for a session that did not activate")
    }

    // S4
    func testAnEngineStartErrorMapsToThePlainNotice() async {
        let session = FakeSession()
        let engine = FakeEngine()
        engine.startError = NSError(domain: NSOSStatusErrorDomain, code: 2_003_329_396)
        let mic = EngineMicSource(session: session, makeEngine: { engine }, requestPermission: { true }, center: center)
        do {
            let stream = try await mic.start()
            defer { withExtendedLifetime(stream) {} }
            XCTFail("the engine did not start")
        } catch let error as MicError {
            guard case .unavailable = error else { return XCTFail("got \(error)") }
            XCTAssertFalse(error.localizedDescription.contains("Siri"))
        } catch {
            XCTFail("\(error)")
        }
    }

    // S4
    func testADeniedPermissionThrowsDeniedBeforeTouchingTheSession() async {
        let session = FakeSession(), engines = Engines()
        let mic = EngineMicSource(session: session, makeEngine: { engines.make() }, requestPermission: { false }, center: center)
        do {
            let stream = try await mic.start()
            defer { withExtendedLifetime(stream) {} }
            XCTFail("permission was denied")
        } catch {
            guard case MicError.denied = error else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(session.activations, 0)
    }

    // S3
    func testOnlyTheSessionQueueCallsSetActive() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("IronPetRemote")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" && url.lastPathComponent != "MicSession.swift" {
            if try String(contentsOf: url, encoding: .utf8).contains("setActive(") { offenders.append(url.lastPathComponent) }
        }
        XCTAssertEqual(offenders, [], "setActive on the main thread is an AVAudioSession Hang Risk, so it runs only in MicSession.swift")
    }

    // S5
    func testTheLogUsesTheIronpetSubsystem() {
        XCTAssertEqual(MicLog.subsystem, "ironpet")
    }
}
