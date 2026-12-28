@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetMacServer

private final class Clock: CaptureClock, @unchecked Sendable {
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

private final class Counter: @unchecked Sendable {
    var starts = 0
    var failures = 0
    var attemptTimes: [TimeInterval] = []
}

@MainActor
final class ConversationMicRetryTests: XCTestCase {
    private func makeMic(failing: Int, clock: Clock, counter: Counter) -> ConversationMic {
        counter.failures = failing
        return ConversationMic(voiceProcessing: false, clock: clock, startEngine: {
            counter.starts += 1
            counter.attemptTimes.append(clock.now)
            if counter.failures > 0 {
                counter.failures -= 1
                throw VoiceError.noInput
            }
        })
    }

    func testRetriesWithBackoffAndRecoversWithoutAFailureEvent() async throws {
        let clock = Clock()
        let counter = Counter()
        let mic = makeMic(failing: 0, clock: clock, counter: counter)
        var failed = false
        mic.onEvent = { if case .failed = $0 { failed = true } }
        try await mic.start()
        defer { mic.stop() }
        counter.failures = 4
        counter.attemptTimes = []
        mic.restart()
        clock.advance(by: 10)
        XCTAssertEqual(counter.attemptTimes, [0, 0.25, 0.75, 1.75, 3.75])
        XCTAssertFalse(failed)
    }

    func testGivesUpAfterTheWindowWithTheExistingMessage() async throws {
        let clock = Clock()
        let counter = Counter()
        let mic = makeMic(failing: 0, clock: clock, counter: counter)
        var messages: [String] = []
        mic.onEvent = { if case .failed(let message) = $0 { messages.append(message) } }
        try await mic.start()
        defer { mic.stop() }
        counter.failures = 10_000
        mic.restart()
        clock.advance(by: 25)
        await Task.yield()
        XCTAssertTrue(messages.isEmpty)
        clock.advance(by: 10)
        for _ in 0..<20 where messages.isEmpty { await Task.yield() }
        XCTAssertEqual(messages, ["The microphone stopped and could not be restarted. Check the input device and try again."])
        let starts = counter.starts
        clock.advance(by: 100)
        XCTAssertEqual(counter.starts, starts)
    }

    func testSwitchingTheDefaultInputBothWaysRestartsAndRetries() async throws {
        let clock = Clock()
        let counter = Counter()
        let mic = makeMic(failing: 0, clock: clock, counter: counter)
        var failed = false
        mic.onEvent = { if case .failed = $0 { failed = true } }
        try await mic.start()
        defer { mic.stop() }
        // Headset to built-in microphone: the first two starts fail while the device settles.
        counter.failures = 2
        counter.attemptTimes = []
        mic.defaultInputChanged()
        clock.advance(by: 5)
        XCTAssertEqual(counter.attemptTimes, [0, 0.25, 0.75])
        // Built-in microphone back to the headset.
        counter.failures = 1
        counter.attemptTimes = []
        mic.defaultInputChanged()
        clock.advance(by: 5)
        XCTAssertEqual(counter.attemptTimes, [5, 5.25])
        XCTAssertFalse(failed)
    }

    func testStopCancelsPendingRetries() async throws {
        let clock = Clock()
        let counter = Counter()
        let mic = makeMic(failing: 0, clock: clock, counter: counter)
        try await mic.start()
        counter.failures = 10_000
        mic.restart()
        let starts = counter.starts
        mic.stop()
        clock.advance(by: 100)
        XCTAssertEqual(counter.starts, starts)
    }

    func testNewChangeReplacesTheRunningCycle() async throws {
        let clock = Clock()
        let counter = Counter()
        let mic = makeMic(failing: 0, clock: clock, counter: counter)
        try await mic.start()
        defer { mic.stop() }
        counter.failures = 10_000
        mic.restart()
        clock.advance(by: 1)
        counter.attemptTimes = []
        mic.restart()
        clock.advance(by: 3)
        // One cycle from the second change: now, +0.25, +0.75, +1.75. A second cycle would double the entries.
        XCTAssertEqual(counter.attemptTimes, [1, 1.25, 1.75, 2.75])
    }
}

final class RestartRetryTests: XCTestCase {
    func testScheduleIsFlatAfterTheFirstFourDelays() {
        let clock = Clock()
        let retry = RestartRetry(clock: clock)
        let counter = Counter()
        retry.run(attempt: { counter.attemptTimes.append(clock.now); throw VoiceError.noInput },
                  onFailure: { _, _ in }, onSuccess: { _ in }, onGiveUp: { _ in })
        clock.advance(by: 40)
        XCTAssertEqual(Array(counter.attemptTimes.prefix(7)), [0, 0.25, 0.75, 1.75, 3.75, 7.75, 11.75])
        XCTAssertLessThanOrEqual(counter.attemptTimes.last ?? 0, RestartRetry.window)
    }
}

@MainActor
final class WakeWordDeviceChangeTests: XCTestCase {
    private final class Mic: ConversationListening {
        var onEvent: ((ConversationMicEvent) -> Void)?
        let levels = LevelBuffer()
        var playback = false
        var fails: Bool
        init(fails: Bool) { self.fails = fails }
        func start() async throws { if fails { throw VoiceError.noInput } }
        func stop() {}
        func cutNow() {}
    }

    func testDeviceChangeAfterAFailureRestartsTheMicrophone() async throws {
        let controller = WakeWordController.shared
        let listener = controller.listener
        var failNext = true
        listener.microphoneAllowed = { true }
        listener.makeMic = { Mic(fails: failNext) }
        listener.setEnabled(true)
        try await waitFor { if case .unavailable = listener.status { return true } else { return false } }

        failNext = false
        controller.defaultInputChanged()
        try await waitFor { listener.status == .waiting }
        listener.setEnabled(false)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition())
    }
}
