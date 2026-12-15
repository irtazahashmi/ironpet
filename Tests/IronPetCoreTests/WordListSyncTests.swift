#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// The word list in the database (#978): it imports the old JSON file once, syncs between devices as sealed `word_term` records, the
/// newer write wins for the whole term, and Mac meeting transcription uses it.
@MainActor
final class WordListSyncTests: XCTestCase {
    private var directory: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("word-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    /// A device: a database whose change log seals under its own voice store key, and its word list.
    private struct Device {
        let database: Database
        let voices: SyncVoices
        let list: WordListStore
    }

    @MainActor
    private func device(legacy: URL? = nil) throws -> Device {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let key = SymmetricKey(size: .bits256)
        let store = VoiceStore(url: directory.appendingPathComponent("voices-\(UUID().uuidString).enc"), key: { key })
        let voices = SyncVoices(database: database, store: store)
        return Device(database: database, voices: voices, list: WordListStore(database: database, legacyURL: legacy))
    }

    private func exchange(_ a: Device, _ b: Device, now: Date? = nil) throws {
        let now = now ?? t0
        let fromA = try a.database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        let fromB = try b.database.read { try SyncExchange.page($0, since: [:], limit: 1000).changes }
        try a.database.write { try SyncLog.apply($0, fromB, now: now) }
        try b.database.write { try SyncLog.apply($0, fromA, now: now) }
        a.list.reload()
        b.list.reload()
    }

    private func spelled(_ device: Device) -> [String] { device.list.terms.map { "\($0.term)=\($0.misheard.joined(separator: "|"))" }.sorted() }

    // MARK: S1

    func testTheOldFileIsImportedOnceWithSourceHand() async throws {
        let file = directory.appendingPathComponent("word-list.json")
        try Data(#"[{"term":"Langfuse","misheard":["length fuse"]},{"term":"Kubernetes","misheard":[]}]"#.utf8).write(to: file)
        let database = try Database(path: nil, migrations: AppMigrations.all)

        let first = WordListStore(database: database, legacyURL: file)
        XCTAssertEqual(first.terms.map(\.term).sorted(), ["Kubernetes", "Langfuse"])
        XCTAssertEqual(Set(first.terms.map(\.source)), [.hand])
        XCTAssertEqual(first.terms.first { $0.term == "Langfuse" }?.misheard, ["length fuse"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + WordListStore.importedSuffix))

        // The user deletes a term, and a second start finds nothing to import, so it does not come back.
        first.remove(id: "kubernetes")
        let second = WordListStore(database: database, legacyURL: file)
        XCTAssertEqual(second.terms.map(\.term), ["Langfuse"])
    }

    func testAnUnreadableFileIsLeftWhereItIs() async throws {
        let file = directory.appendingPathComponent("word-list.json")
        try Data("not json".utf8).write(to: file)
        let list = WordListStore(database: try Database(path: nil, migrations: AppMigrations.all), legacyURL: file)
        XCTAssertTrue(list.terms.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: S2

    func testAnAddAnEditAndADeleteReachTheOtherDevice() async throws {
        let a = try device(), b = try device()
        a.list.add("Langfuse", misheard: ["length fuse"], source: .agent)
        try exchange(a, b)
        XCTAssertEqual(spelled(b), ["Langfuse=length fuse"])
        XCTAssertEqual(b.list.terms.first?.source, .agent)

        XCTAssertTrue(b.list.update(id: "langfuse", term: "Langfuse", misheard: ["length fuse", "lang few"]))
        try exchange(a, b, now: t0.addingTimeInterval(60))
        XCTAssertEqual(spelled(a), ["Langfuse=length fuse|lang few"])

        a.list.remove(id: "langfuse")
        try exchange(a, b, now: t0.addingTimeInterval(120))
        XCTAssertTrue(b.list.terms.isEmpty)
        XCTAssertTrue(a.list.terms.isEmpty)
    }

    func testATermDeletedOnOneDeviceCanBeAddedAgain() async throws {
        let a = try device(), b = try device()
        a.list.add("Langfuse")
        try exchange(a, b)
        b.list.remove(id: "langfuse")
        try exchange(a, b, now: t0.addingTimeInterval(60))
        XCTAssertTrue(a.list.terms.isEmpty)
        a.list.add("Langfuse", misheard: ["length fuse"])
        try exchange(a, b, now: t0.addingTimeInterval(120))
        XCTAssertEqual(spelled(b), ["Langfuse=length fuse"])
    }

    func testSyncingAgainChangesNothing() async throws {
        let a = try device(), b = try device()
        a.list.add("Langfuse", misheard: ["length fuse"])
        try exchange(a, b)
        let before = try [a, b].map { try $0.database.read { try SyncLog.changes($0).count } }
        try exchange(a, b)
        XCTAssertEqual(try [a, b].map { try $0.database.read { try SyncLog.changes($0).count } }, before)
    }

    // MARK: S3

    func testTheNewerWriteWinsForTheWholeTerm() async throws {
        let a = try device(), b = try device()
        let first = WordTerm(term: "Langfuse", misheard: ["length fuse"], updated: t0)
        try a.database.write { try WordTerms.put($0, first); try WordTerms.log($0, first, now: t0) }
        try exchange(a, b)

        // A adds a form at t1, and B renames and drops the form at t2. B is newer, so B's whole term stands on both devices.
        let older = WordTerm(term: "Langfuse", misheard: ["length fuse", "lang few"], updated: t0.addingTimeInterval(60))
        let newer = WordTerm(term: "LangFuse", misheard: ["lank use"], source: .agent, updated: t0.addingTimeInterval(120))
        try a.database.write { try WordTerms.put($0, older); try WordTerms.log($0, older, now: t0.addingTimeInterval(60)) }
        try b.database.write { try WordTerms.put($0, newer); try WordTerms.log($0, newer, now: t0.addingTimeInterval(120)) }
        try exchange(a, b, now: t0.addingTimeInterval(300))

        for device in [a, b] {
            XCTAssertEqual(device.list.terms, [newer])
        }
    }

    // MARK: S4

    func testTheLogHoldsTheTermAndItsFormsSealed() async throws {
        let a = try device(), b = try device()
        a.list.add("Langfuse", misheard: ["length fuse"])
        try exchange(a, b)
        for device in [a, b] {
            let stored = try device.database.read { db -> [String] in
                let rows = try db.rows("SELECT value FROM sync_changes WHERE record_type = ?", [SyncLog.wordTerm])
                    + db.rows("SELECT value FROM sync_versions WHERE record_type = ?", [SyncLog.wordTerm])
                return rows.compactMap { $0[0] as? String }
            }
            XCTAssertFalse(stored.isEmpty)
            for text in stored {
                XCTAssertTrue(text.contains("sealed1:"), "the log holds a word list value only sealed")
                XCTAssertFalse(text.localizedCaseInsensitiveContains("langfuse"))
                XCTAssertFalse(text.localizedCaseInsensitiveContains("length fuse"))
            }
        }
        // The change that goes to a peer carries the value the receiver seals again under its own key.
        let sent = try a.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.wordTerm }
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].value.contains("Langfuse"))
    }

    func testATermIsKeptButNotLoggedWhileTheKeyIsMissing() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let list = WordListStore(database: database)
        list.add("Langfuse")
        XCTAssertEqual(list.terms.map(\.term), ["Langfuse"], "the list works without the key")
        XCTAssertTrue(try database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.wordTerm }.isEmpty)
    }

    // MARK: S5

    func testMeetingTranscriptionSendsTheListAndCorrectsEachSegment() async throws {
        let list = WordListStore(database: nil)
        list.add("Langfuse", misheard: ["length fuse"])
        let vocabulary = VoiceVocabulary(wordList: list, entityNames: { [] })
        StubProtocol.requests = []
        StubProtocol.bodies = []
        StubProtocol.respond = { _ in (200, Data(#"{"text":"x","segments":[{"start":0,"end":3,"text":" We looked at length fuse today."}]}"#.utf8), nil) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let transcriber = Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
            .withVocabulary(vocabulary)
        let samples = (0..<(WAV.sampleRate * 3)).map { Int16(sin(Double($0) * 2 * .pi * 440 / Double(WAV.sampleRate)) * 6000) }
        let segments = try await transcriber.transcribeSegments(wav: WAV.encode(samples))
        XCTAssertEqual(segments.map(\.text), ["We looked at Langfuse today."])
        // The request body is not readable from the stub on Linux, so the test checks the prompt the transcriber holds and the body
        // the transcriber builds from it.
        XCTAssertEqual(transcriber.prompt, "Langfuse")
        let body = Transcriber.multipartBody(boundary: "b", wav: Data(), model: "m", prompt: transcriber.prompt)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"prompt\""))
        XCTAssertTrue(text.contains("Langfuse"))
    }

    // MARK: S6 and S7

    func testAnAgentEntryHasAMarkerAndCanBeEditedAndDeleted() async {
        let agent = WordTerm(term: "IronPet", misheard: ["iron pad"], source: .agent)
        let hand = WordTerm(term: "Langfuse")
        XCTAssertEqual(agent.marker, "Added by an agent")
        XCTAssertNil(hand.marker)
        for entry in [agent, hand] {
            XCTAssertTrue(entry.canEdit)
            XCTAssertTrue(entry.canDelete)
        }
        let list = WordListStore(database: nil)
        list.add("IronPet", misheard: ["iron pad"], source: .agent)
        XCTAssertTrue(list.update(id: "ironpet", term: "IronPet", misheard: ["iron pad", "iron pet"]))
        XCTAssertEqual(list.terms.first?.source, .agent, "an edit keeps the marker")
        list.remove(id: "ironpet")
        XCTAssertTrue(list.terms.isEmpty)
    }

    func testTheSettingsTextSaysTheListSyncs() async {
        XCTAssertFalse(WordTerm.settingsFooter.contains("stays on this Mac"))
        XCTAssertTrue(WordTerm.settingsFooter.contains("syncs to your paired devices"))
    }
}
