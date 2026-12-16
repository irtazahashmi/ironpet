import XCTest
@testable import IronPetRemote

private final class RecordingDriver: SessionDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    var events: [String] { lock.withLock { _events } }
    func activate(voiceProcessing: Bool) throws { lock.withLock { _events.append("activate") } }
    func deactivate() { lock.withLock { _events.append("deactivate") } }
}

/// A stop releases the audio session in the background. The next start, from the Action button, must not lose its session to that
/// late release (#964).
final class SessionOrderTests: XCTestCase {
    private var epoch = ActivationEpoch()

    private func makeSession() -> (SystemMicSession, RecordingDriver, DispatchQueue) {
        let driver = RecordingDriver()
        let queue = DispatchQueue(label: "test.audio-session")
        epoch = ActivationEpoch()
        return (SystemMicSession(driver: driver, queue: queue, epoch: epoch), driver, queue)
    }

    /// Waits until `count` activations were requested, so the test does not depend on how fast a task starts.
    private func waitForActivations(_ count: Int) async throws {
        for _ in 0..<500 where epoch.current < count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(epoch.current, count, "the activation was not requested")
    }

    func testAReleaseRequestedBeforeAStartDoesNotEndTheNewSession() async throws {
        let (session, driver, queue) = makeSession()
        // The queue is busy, as it is while the system answers an earlier call, so the release runs after the next activation.
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        session.release()
        async let started: Void = session.activate(voiceProcessing: true)
        try await waitForActivations(1)
        gate.signal()
        try await started
        queue.sync {}
        XCTAssertEqual(driver.events, ["activate"])
    }

    func testAReleaseAfterTheLastStartEndsTheSession() async throws {
        let (session, driver, queue) = makeSession()
        try await session.activate(voiceProcessing: false)
        session.release()
        queue.sync {}
        XCTAssertEqual(driver.events, ["activate", "deactivate"])
    }

    func testAnAwaitedDeactivateIsDroppedWhenAStartFollows() async throws {
        let (session, driver, queue) = makeSession()
        try await session.activate(voiceProcessing: false)
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let ending = Task { await session.deactivate() }
        try await Task.sleep(for: .milliseconds(50))
        async let started: Void = session.activate(voiceProcessing: false)
        try await waitForActivations(2)
        gate.signal()
        try await started
        await ending.value
        XCTAssertEqual(driver.events, ["activate", "activate"])
    }
}
