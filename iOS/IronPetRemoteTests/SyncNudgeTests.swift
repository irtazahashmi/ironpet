import IronPetKit
import XCTest
@testable import IronPetRemote

/// #927: the event socket is only a nudge. The socket opening or resyncing, and a Mac's change event, ask its sync loop to run now, once
/// for a burst, and an event about something that is not synced asks nothing.
@MainActor
final class SyncNudgeTests: XCTestCase {
    private final class ManualEvents: EventSignalSource, @unchecked Sendable {
        private let stream: AsyncStream<EventSignal>
        private let continuation: AsyncStream<EventSignal>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func signals() -> AsyncStream<EventSignal> { stream }
        func emit(_ kind: String, seq: Int) { continuation.yield(.event(RemoteEvent(seq: seq, kind: kind, id: nil))) }
        func send(_ signal: EventSignal) { continuation.yield(signal) }
    }

    private func waitUntil(_ timeout: Double = 5, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testABurstOfChangeEventsAsksForOneSync() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(50), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.emit(RemoteEvent.suggestionsChanged, seq: 1)
        events.emit(RemoteEvent.suggestionsChanged, seq: 2)
        events.emit(RemoteEvent.dashboardsChanged, seq: 3)
        try await waitUntil { syncs > 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(syncs, 1, "the burst leads to one sync")

        events.emit(RemoteEvent.meetingsChanged, seq: 4)
        try await waitUntil { syncs == 2 }

        // A coding session that changed is synced data too (#939).
        events.emit(RemoteEvent.agentsChanged, seq: 5)
        try await waitUntil { syncs == 3 }

        // An alert that opened or closed is synced data too (#940).
        events.emit(RemoteEvent.alertsChanged, seq: 6)
        try await waitUntil { syncs == 4 }
    }

    func testAnEventAboutSomethingThatIsNotSyncedAsksNothing() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(20), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.emit("usage.changed", seq: 1)
        events.emit(RemoteEvent.chatItem, seq: 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(syncs, 0)
    }

    func testTheSocketOpeningAsksForOneSync() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(20), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.send(.connected)
        try await waitUntil { syncs > 0 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(syncs, 1)
    }

    func testAResyncAsksForOneSync() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(20), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.send(.resync)
        try await waitUntil { syncs > 0 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(syncs, 1)
    }

    func testAResumedSocketADropAndAnUnauthorizedReplyAskNothing() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(20), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.send(.resumed(replayed: 3))
        events.send(.disconnected)
        events.send(.unauthorized)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(syncs, 0)
    }

    func testTheSocketOpeningAndAnEventInOneBurstAskForOneSync() async throws {
        let events = ManualEvents()
        var syncs = 0
        let nudge = SyncNudge(events: events, debounce: .milliseconds(50), nudge: { syncs += 1 })
        nudge.start()
        defer { nudge.stop() }
        events.send(.connected)
        events.emit(RemoteEvent.settingsChanged, seq: 1)
        try await waitUntil { syncs > 0 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(syncs, 1)
    }

    /// The nudge asks `StandaloneSync` for a run, and a phone with no server ignores it.
    func testSyncNowIgnoresAPhoneWithNoServer() {
        let name = "nudge-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let sync = StandaloneSync(model: AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults), database: agent.database, directory: directory)
        sync.syncNow()
        XCTAssertEqual(sync.revision, 0)
        try? FileManager.default.removeItem(at: directory)
    }
}
