import AVFoundation
@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetMacServer

private final class StepClock: CaptureClock, @unchecked Sendable {
    private(set) var now: TimeInterval = 0
    private var scheduled: [(id: Int, due: TimeInterval, work: @Sendable () -> Void)] = []
    private var nextID = 0

    func after(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void {
        nextID += 1
        let id = nextID
        scheduled.append((id, now + delay, work))
        return { [weak self] in self?.scheduled.removeAll { $0.id == id } }
    }
    func every(_ interval: TimeInterval, _ work: @escaping @Sendable () -> Void) -> () -> Void { {} }

    func advance(by seconds: TimeInterval) {
        let end = now + seconds
        while let next = scheduled.filter({ $0.due <= end }).min(by: { $0.due < $1.due }) {
            now = next.due
            scheduled.removeAll { $0.id == next.id }
            next.work()
        }
        now = end
    }
}

/// An engine whose hardware format changes with the device. Like the real one, it refuses to start with the graph
/// formats of the previous device until `reset()` ran (-10868, kAudioUnitErr_FormatNotSupported).
private final class FakeEngine: ConversationEngine, @unchecked Sendable {
    var notificationSource: AVAudioEngine? { nil }
    var hardwareRate: Double = 16_000
    private var graphRate: Double?
    private(set) var tapFormats: [Double] = []
    private(set) var resets = 0
    private(set) var voiceProcessingEnabled = false
    private(set) var outputPathConnections = 0
    private var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private(set) var running = false

    func enableVoiceProcessing() throws { voiceProcessingEnabled = true }
    func disableVoiceProcessing() { voiceProcessingEnabled = false }
    func connectOutputPath() throws { outputPathConnections += 1 }

    func installTap(_ handler: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        // A graph that was not reset keeps the old rate, as AVAudioEngine does.
        if graphRate == nil { graphRate = hardwareRate }
        let format = AVAudioFormat(standardFormatWithSampleRate: graphRate!, channels: 1)!
        tapFormats.append(graphRate!)
        self.handler = handler
        return format
    }

    func removeTap() { handler = nil }
    func reset() { resets += 1; graphRate = nil }

    func start() throws {
        if graphRate != hardwareRate {
            throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)
        }
        running = true
    }

    func stop() { running = false }

    func deliver(frames: Int = 4_800) {
        guard let rate = graphRate,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames { buffer.floatChannelData![0][index] = 0.3 * sinf(Float(index) * 0.2) }
        handler?(buffer)
    }
}

@MainActor
final class ConversationMicDeviceChangeTests: XCTestCase {
    private func makeMic(_ engine: FakeEngine, clock: StepClock, voiceProcessing: Bool = false) -> ConversationMic {
        ConversationMic(voiceProcessing: voiceProcessing, clock: clock, engine: engine)
    }

    private func peakLevel(_ mic: ConversationMic) -> Float {
        mic.levels.tick()
        return mic.levels.recent(1).bars.max() ?? 0
    }

    func testTheWakeMicRunsNoLevelTimerUntilSomethingReadsItsLevels() async throws {
        let mic = makeMic(FakeEngine(), clock: StepClock())
        try await mic.start()
        defer { mic.stop() }
        XCTAssertFalse(mic.levelTimerRunning)
        mic.levelsWanted = true
        XCTAssertTrue(mic.levelTimerRunning)
        mic.levelsWanted = false
        XCTAssertFalse(mic.levelTimerRunning)
    }

    func testVoiceModeKeepsItsLevelTimer() async throws {
        let mic = makeMic(FakeEngine(), clock: StepClock(), voiceProcessing: true)
        try await mic.start()
        XCTAssertTrue(mic.levelTimerRunning)
        mic.stop()
        XCTAssertFalse(mic.levelTimerRunning)
    }

    func testTheWakeMicStillFeedsTheCutterWithoutTheTimer() async throws {
        let engine = FakeEngine()
        let mic = makeMic(engine, clock: StepClock())
        var started = false
        mic.onEvent = { if case .speechStarted = $0 { started = true } }
        try await mic.start()
        defer { mic.stop() }
        for _ in 0..<10 { engine.deliver() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(started)
        XCTAssertFalse(mic.levelTimerRunning)
    }

    func testRestartsOnA48kHzDeviceAfterA16kHzOneWithoutFailing() async throws {
        let engine = FakeEngine()
        let clock = StepClock()
        let mic = makeMic(engine, clock: clock)
        var failed = false
        mic.onEvent = { if case .failed = $0 { failed = true } }
        engine.hardwareRate = 16_000
        try await mic.start()
        defer { mic.stop() }
        engine.hardwareRate = 48_000
        mic.defaultInputChanged()
        clock.advance(by: 5)
        XCTAssertEqual(engine.tapFormats, [16_000, 48_000])
        XCTAssertGreaterThanOrEqual(engine.resets, 1)
        XCTAssertTrue(engine.running)
        XCTAssertFalse(failed)
    }

    func testRestartsOnA16kHzDeviceAfterA48kHzOne() async throws {
        let engine = FakeEngine()
        let clock = StepClock()
        let mic = makeMic(engine, clock: clock)
        var failed = false
        mic.onEvent = { if case .failed = $0 { failed = true } }
        engine.hardwareRate = 48_000
        try await mic.start()
        defer { mic.stop() }
        engine.hardwareRate = 16_000
        mic.defaultInputChanged()
        clock.advance(by: 5)
        XCTAssertEqual(engine.tapFormats, [48_000, 16_000])
        XCTAssertTrue(engine.running)
        XCTAssertFalse(failed)
    }

    func testVoiceModeKeepsReceivingAudioOnTheNewDevice() async throws {
        let engine = FakeEngine()
        let clock = StepClock()
        let mic = makeMic(engine, clock: clock, voiceProcessing: true)
        var failed = false
        mic.onEvent = { if case .failed = $0 { failed = true } }
        try await mic.start()
        defer { mic.stop() }
        XCTAssertTrue(engine.voiceProcessingEnabled)
        engine.hardwareRate = 48_000
        mic.restart()
        clock.advance(by: 5)
        XCTAssertTrue(engine.running)
        XCTAssertTrue(engine.voiceProcessingEnabled)
        // The output path is connected again from the new hardware formats.
        XCTAssertEqual(engine.outputPathConnections, 2)
        engine.deliver()
        XCTAssertGreaterThan(peakLevel(mic), Float(0))
        XCTAssertFalse(failed)
    }

    func testTheConverterFollowsTheNewInputFormat() async throws {
        let engine = FakeEngine()
        let clock = StepClock()
        let mic = makeMic(engine, clock: clock)
        try await mic.start()
        defer { mic.stop() }
        engine.hardwareRate = 48_000
        mic.restart()
        clock.advance(by: 5)
        XCTAssertEqual(engine.tapFormats.last, 48_000)
        engine.deliver(frames: 4_800)
        XCTAssertGreaterThan(peakLevel(mic), Float(0))
    }

    func testAColdStartOnA48kHzDeviceDeliversNonSilentAudio() async throws {
        let engine = FakeEngine()
        engine.hardwareRate = 48_000
        let mic = makeMic(engine, clock: StepClock())
        try await mic.start()
        defer { mic.stop() }
        XCTAssertEqual(engine.tapFormats, [48_000])
        XCTAssertTrue(engine.running)
        engine.deliver(frames: 4_800)
        XCTAssertGreaterThan(peakLevel(mic), Float(0.3))
    }
}
