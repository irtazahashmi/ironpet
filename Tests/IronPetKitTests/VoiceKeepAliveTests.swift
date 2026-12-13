import XCTest
@testable import IronPetKit

private final class FakeWarmEngine: WarmAudioEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    var running: Bool { lock.withLock { log.last == "start" } }
    func start() async throws { lock.withLock { log.append("start") } }
    func stop(endSession: Bool) async { lock.withLock { log.append(endSession ? "stop+end" : "stop") } }
}

/// A sleep that returns when the test says the time has passed. It records how long it was asked to wait.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private(set) var requested: [Duration] = []

    func sleep(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { requested.append(duration); waiting.append(continuation) }
            }
        } onCancel: {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in defer { waiting = [] }; return waiting }
            all.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    func fire() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in defer { waiting = [] }; return waiting }
        all.forEach { $0.resume() }
    }
}

/// An engine whose `start` returns only when the test lets it, so a recording can begin while the engine starts.
private final class SlowStartEngine: WarmAudioEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var gate: CheckedContinuation<Void, Never>?
    var calls: [String] { lock.withLock { log } }
    func start() async throws {
        lock.withLock { log.append("start") }
        await withCheckedContinuation { continuation in lock.withLock { gate = continuation } }
    }
    func stop(endSession: Bool) async { lock.withLock { log.append(endSession ? "stop+end" : "stop") } }
    func finishStart() { lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { gate = nil }; return gate }?.resume() }
}

private actor Released {
    private(set) var count = 0
    func add() { count += 1 }
}

final class VoiceKeepAliveTests: XCTestCase {
    private func make() -> (VoiceKeepAlive, FakeWarmEngine, ManualClock, Released) {
        let engine = FakeWarmEngine(), clock = ManualClock(), released = Released()
        let keep = VoiceKeepAlive(engine: engine, release: { await released.add() }, sleep: { try await clock.sleep($0) })
        return (keep, engine, clock, released)
    }

    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<200 where await !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func testTheSettingOffersTheSixChoicesAndDefaultsToTenMinutes() {
        XCTAssertEqual(KeepVoiceReady.allCases.map(\.label), ["Off", "1 minute", "5 minutes", "10 minutes", "30 minutes", "1 hour"])
        XCTAssertEqual(PhoneVoiceSettings().keepVoiceReady, .tenMinutes)
        XCTAssertNil(KeepVoiceReady.off.duration)
        XCTAssertEqual(KeepVoiceReady.oneHour.duration, .seconds(3600))
    }

    func testTheSettingPersistsAndOlderSavedSettingsKeepTheirOtherChoices() throws {
        let defaults = UserDefaults(suiteName: "keep-\(UUID().uuidString)")!
        let store = PhoneVoiceSettingsStore(defaults: defaults)
        var settings = store.settings
        settings.keepVoiceReady = .thirtyMinutes
        store.settings = settings
        XCTAssertEqual(PhoneVoiceSettingsStore(defaults: defaults).settings.keepVoiceReady, .thirtyMinutes)
        // What an earlier version saved: the same settings without the new key.
        var earlier = PhoneVoiceSettings()
        earlier.spokenReplies = false
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(earlier)) as? [String: Any])
        json["keepVoiceReady"] = nil
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: PhoneVoiceSettingsStore.key)
        let old = PhoneVoiceSettingsStore(defaults: defaults).settings
        XCTAssertEqual(old.keepVoiceReady, .tenMinutes)
        XCTAssertFalse(old.spokenReplies, "a setting saved before this one still counts")
    }

    func testAnEngineRunsAfterAMessageAndTheModelStaysLoadedBeforeTheTimerFires() async {
        let (keep, engine, clock, released) = make()
        await keep.voiceActivityEnded(keep: .tenMinutes)
        await settle { clock.requested.count == 1 }
        XCTAssertEqual(clock.requested, [.seconds(600)])
        XCTAssertTrue(engine.running)
        let count = await released.count
        XCTAssertEqual(count, 0, "five minutes in, the model is still loaded")
    }

    func testWhenTheTimerFiresTheEngineStopsTheSessionEndsAndTheModelIsReleased() async {
        let (keep, engine, clock, released) = make()
        await keep.voiceActivityEnded(keep: .oneMinute)
        await settle { clock.requested.count == 1 }
        clock.fire()
        await settle { await released.count == 1 }
        let count = await released.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(engine.calls, ["start", "stop+end"])
    }

    func testOffKeepsNothingRunning() async {
        let (keep, engine, clock, released) = make()
        await keep.voiceActivityEnded(keep: .off)
        XCTAssertEqual(engine.calls, ["stop+end"])
        XCTAssertTrue(clock.requested.isEmpty)
        let count = await released.count
        XCTAssertEqual(count, 0)
    }

    func testANewRecordingStopsTheEngineAndCancelsTheTimer() async {
        let (keep, engine, clock, released) = make()
        await keep.voiceActivityEnded(keep: .fiveMinutes)
        await settle { clock.requested.count == 1 }
        await keep.voiceActivityStarted()
        clock.fire()
        try? await Task.sleep(for: .milliseconds(50))
        let count = await released.count
        XCTAssertEqual(count, 0, "a cancelled timer never releases the model")
        XCTAssertEqual(engine.calls, ["start", "stop"])
    }

    func testASecondMessageStartsTheTimerOver() async {
        let (keep, _, clock, released) = make()
        await keep.voiceActivityEnded(keep: .oneMinute)
        await settle { clock.requested.count == 1 }
        await keep.voiceActivityEnded(keep: .oneMinute)
        await settle { clock.requested.count == 2 }
        clock.fire()
        await settle { await released.count == 1 }
        let count = await released.count
        XCTAssertEqual(count, 1, "one release for two messages")
    }

    func testARecordingThatBeginsWhileTheEngineStartsLeavesTheEngineStopped() async {
        let engine = SlowStartEngine(), clock = ManualClock()
        let keep = VoiceKeepAlive(engine: engine, release: {}, sleep: { try await clock.sleep($0) })
        let ended = Task { await keep.voiceActivityEnded(keep: .fiveMinutes) }
        await settle { engine.calls == ["start"] }
        await keep.voiceActivityStarted()
        engine.finishStart()
        await ended.value
        XCTAssertEqual(engine.calls, ["start", "stop", "stop"], "the engine that finished starting is stopped again")
        XCTAssertTrue(clock.requested.isEmpty, "no timer runs during the recording")
    }
}
