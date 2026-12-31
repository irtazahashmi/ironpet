import Foundation
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// #1391: a running host logs voiceprints and word terms sealed, and a page of its log opens them, so a phone's pull gets past them.
@MainActor
final class HostVoiceSyncTests: XCTestCase {
    private var host: HostApp?
    private var addedTerms: [String] = []
    /// `Paths.root` is fixed for the process, so every host here opens the same database. One secret store keeps the voice key the same,
    /// or a log sealed by an earlier test's host could not be opened by the next. Every host test in this process that logs a voice or a word term uses this store: the log keeps them sealed under its key, and a
    /// host with another key could not open them.
    static let secrets = InMemorySecretStore()

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-voice-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        // The voices and terms sit in the database every host of this process shares, sealed under this class's key. Another test's host
        // has a key of its own and could not open them, so they go before the host does.
        host?.api.meetings.regenerator.voiceStore.forgetAll()
        for term in addedTerms { VoiceVocabulary.shared.wordList.remove(id: term) }
        addedTerms = []
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    /// Drops the sealed rows an earlier test class's host logged under its own key. The data folder is one per process, and a row this
    /// host cannot open fails every page. Call it right after the host starts, before it pairs.
    static func dropRowsSealedByOtherHosts(_ app: HostApp) throws {
        try app.database.write { db in
            for table in ["sync_changes", "sync_versions"] {
                try db.execute("DELETE FROM \(table) WHERE record_type IN (?, ?)", [SyncLog.voice, SyncLog.wordTerm])
            }
        }
    }

    private func poll(_ timeout: TimeInterval = 15, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition() {
            if Date() >= deadline { XCTFail("The condition did not hold within \(timeout) s."); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func page(_ app: HostApp) throws -> [Change] {
        try app.database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
    }

    // S1
    func testAPageOpensTheCentroidOfAVoiceTheHostEnrolled() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Voice sync host", autoAllowPairing: true), secrets: Self.secrets)
        try await app.start()
        host = app
        try Self.dropRowsSealedByOtherHosts(app)
        let store = try XCTUnwrap(app.api.meetings.regenerator.voiceStore)
        try await poll { store.keyReady() }
        XCTAssertTrue(store.keyReady())
        XCTAssertNotNil(store.enroll(name: "Ana", embedding: (0..<192).map { Float($0 % 7) / 7 + 0.1 }, seconds: 20))

        let changes = try page(app)
        let centroid = try XCTUnwrap(changes.first { $0.recordType == SyncLog.voice && $0.field == SyncLog.voiceCentroid })
        XCTAssertFalse(centroid.value.isEmpty)
        XCTAssertNotEqual(centroid.value, "null")
    }

    // S2
    func testAWordTermAddedOnTheHostIsLoggedAndCarriedByAPage() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Voice sync host", autoAllowPairing: true), secrets: Self.secrets)
        try await app.start()
        host = app
        try Self.dropRowsSealedByOtherHosts(app)
        let store = try XCTUnwrap(app.api.meetings.regenerator.voiceStore)
        try await poll { store.keyReady() }
        let term = "Ironpet\(UUID().uuidString.prefix(8))".lowercased()
        VoiceVocabulary.shared.wordList.add(term, misheard: ["iron pet"])
        addedTerms.append(term)
        try await poll { ((try? self.page(app)) ?? []).contains { $0.recordType == SyncLog.wordTerm } }
        let changes = try page(app)
        XCTAssertTrue(changes.contains { $0.recordType == SyncLog.wordTerm && $0.recordID == term }, "\(changes.map(\.recordType))")
    }

    // S3
    func testASealedVoiceRowStoredBeforeTheHostStartsIsServedOnceTheKeyLoads() async throws {
        let first = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Voice sync host", autoAllowPairing: true), secrets: Self.secrets)
        try await first.start()
        host = first
        let firstStore = try XCTUnwrap(first.api.meetings.regenerator.voiceStore)
        try await poll { firstStore.keyReady() }
        let voice = try XCTUnwrap(firstStore.enroll(name: "Bo", embedding: (0..<192).map { Float($0 % 5) / 5 + 0.2 }, seconds: 20))
        // Only the stored voice stays: the log forgets it, so the second host has to log it again once its key loads.
        try Self.dropRowsSealedByOtherHosts(first)
        await first.stop()
        host = nil
        AgentRegistry.live = nil

        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Voice sync host", autoAllowPairing: true), secrets: Self.secrets)
        try await app.start()
        host = app
        let store = try XCTUnwrap(app.api.meetings.regenerator.voiceStore)
        try await poll { store.keyReady() }
        try await poll { ((try? self.page(app)) ?? []).contains { $0.recordID == voice.id } }
        let changes = try page(app)
        XCTAssertTrue(changes.contains { $0.recordType == SyncLog.voice && $0.recordID == voice.id && $0.field == SyncLog.voiceCentroid }, "\(changes.count) changes")
    }
}
