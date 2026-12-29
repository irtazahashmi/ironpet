#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// A transcription server that hears one sentence in every chunk.
private final class OneSentenceStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"Ship on Friday.","segments":[{"start":0,"end":1,"text":"Ship on Friday."}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A transcription server that fails every request, so the regenerator reports a failure.
private final class FailingStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Sync step 7e (#766): every meeting is transcribed and summarised once, on the device the user chose. Two Macs and a standalone
/// phone exchange their change logs as the sync loops do. The audio is always "there" (synced by #764 in the app) and the transcriber and
/// summariser are fakes that count their runs.
@MainActor
final class MeetingProcessingTests: XCTestCase {
    private var dir: URL!
    private var previousStore: Database?

    private struct Mac {
        let database: Database
        let log: SyncFiles
        let root: URL
        var node: String { NodeIdentity.nodeID(in: database) ?? "" }
    }

    /// Counts what each device processed.
    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    override func setUp() async throws {
        previousStore = MeetingStore.database
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-processing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        MeetingStore.database = previousStore
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// `file` backs the Mac with a database file, as the app does. `MeetingStore` reads while a read of the same database runs, and an
    /// in-memory database has one queue for both.
    private func mac(_ name: String, file: Bool = false) throws -> Mac {
        let database = try Database(path: file ? dir.appendingPathComponent("\(name).db") : nil, migrations: AppMigrations.all)
        let root = dir.appendingPathComponent("\(name)/meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Mac(database: database, log: SyncFiles(database: database), root: root)
    }

    private func phone() -> StandaloneDatabase {
        let folder = dir.appendingPathComponent("phone", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return StandaloneDatabase(directory: folder)
    }

    /// A meeting recorded on `mac` with audio only: nothing is processed yet.
    @discardableResult
    private func record(on mac: Mac, folder name: String = "2026-12-01-1030") throws -> URL {
        let folder = mac.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WAV.encode([Int16](repeating: 1000, count: WAV.sampleRate * 10)).write(to: folder.appendingPathComponent("mic-001.wav"))
        mac.log.meeting(folder)
        return folder
    }

    private func waitingMeeting() -> LocalMeeting {
        LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 125, lines: [], speakers: [])
    }

    private nonisolated func finishedMeeting() -> LocalMeeting {
        LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 125,
                     lines: [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Ship it.")],
                     speakers: [.init(id: 1, seconds: 30, centroid: [0.5])], summary: "Ship on Friday.")
    }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    private func sync(_ from: Mac, to: Mac) throws {
        let batch = try changes(from.database)
        try to.database.write { try SyncLog.apply($0, batch) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func sync(_ from: Mac, to phone: StandaloneDatabase) throws { try phone.apply(try changes(from.database)) }

    private func sync(_ phone: StandaloneDatabase, to: Mac) throws {
        try to.database.write { try SyncLog.apply($0, try phone.changes()) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func host(on mac: Mac, runs: Runs, label: String) -> MeetingProcessingHost {
        MeetingProcessingHost(
            database: mac.database, node: { mac.node }, jobHost: { JobHost.hostNode(mac.database, thisNode: mac.node) },
            hasAudio: { _ in true },
            process: { ref in
                runs.add("\(label):\(ref)")
                return .init(transcript: "# Meeting\n[10:30:05] Me: Ship on Friday.\n", summary: "- Ship on Friday.\n")
            })
    }

    private func stubbedRegenerator() -> MeetingRegenerator {
        let regenerator = MeetingRegenerator()
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [OneSentenceStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.recogniseSpeakers = { false }
        regenerator.speakerModelsReady = { false }
        regenerator.meetingConfig = { Config.Meetings() }
        regenerator.summarize = { _, _, _, _ in "## Summary\nShip on Friday.\n" }
        return regenerator
    }

    private func makeHost(_ mac: Mac, among others: [Mac], phone: StandaloneDatabase? = nil) throws {
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        for other in others { try sync(mac, to: other) }
        if let phone { try sync(mac, to: phone) }
    }

    // MARK: S1, processing on the Mac

    func testAPhoneMeetingIsProcessedOnTheMacAndTheTextReachesThePhone() async throws {
        let mac = try mac("a")
        let phone = phone()
        try makeHost(mac, among: [], phone: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)

        let runs = Runs()
        let finished = await host(on: mac, runs: runs, label: "a").runPending()
        XCTAssertEqual(finished.count, 1)
        try sync(mac, to: phone)

        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.summary, "- Ship on Friday.\n")
        XCTAssertEqual(meeting.transcript, "# Meeting\n[10:30:05] Me: Ship on Friday.\n")
        XCTAssertFalse(meeting.isWaiting)
        XCTAssertEqual(meeting.recorder, phone.nodeID, "the phone is still the recording device")
        XCTAssertEqual(runs.all.count, 1)
    }

    /// S1 through the Mac's real adapter: the synced audio is decoded into chunks, the regenerator transcribes and summarises them, and the
    /// text goes back to the phone. The decoder and the transcription server are fakes.
    func testTheMacAdapterProcessesSyncedAudioAndTheTextReachesThePhone() async throws {
        let mac = try mac("a")
        let phone = phone()
        let macNode = mac.node
        try mac.database.write { try JobHost.record($0, node: macNode) }
        try sync(mac, to: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: try XCTUnwrap(store.meetings().first?.ref), root: mac.root))
        let ref = try XCTUnwrap(store.meetings().first?.ref)

        let regenerator = stubbedRegenerator()
        let processing = MeetingProcessingMac(root: mac.root, regenerator: regenerator, log: mac.log,
                                              decode: { _ in [Float](repeating: 0.3, count: 16_000 * 65) })
        let host = processing.host(database: mac.database, node: { macNode }, jobHost: { macNode })

        let beforeAudio = await host.runPending()
        XCTAssertEqual(beforeAudio, [], "no audio on this Mac yet")
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let done = await host.runPending()
        XCTAssertEqual(done, [ref])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("room-001.wav").path), "the decoded chunks are removed")
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8).contains("Ship on Friday."))

        try sync(mac, to: phone)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertTrue(meeting.transcript.contains("Ship on Friday."))
        XCTAssertEqual(meeting.summary, "## Summary\nShip on Friday.\n")
        let again = await host.runPending()
        XCTAssertEqual(again, [], "it is not processed a second time")
    }

    /// #1285: the audio is decoded and the chunks are written and removed off the main thread, after success and after a failed run.
    func testTheChunksAreDecodedAndRemovedOffTheMainThread() async throws {
        for fails in [false, true] {
            let mac = try mac(fails ? "fails" : "works")
            let phone = phone()
            let macNode = mac.node
            try mac.database.write { try JobHost.record($0, node: macNode) }
            try sync(mac, to: phone)
            let store = LocalMeetingStore(database: phone)
            store.save(waitingMeeting())
            try sync(phone, to: mac)
            let ref = try XCTUnwrap(store.meetings().first?.ref)
            let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
            try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))

            let regenerator = stubbedRegenerator()
            if fails {
                regenerator.makeTranscriber = {
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.protocolClasses = [FailingStub.self]
                    return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
                }
            }
            let threads = Runs()
            let processing = MeetingProcessingMac(root: mac.root, regenerator: regenerator, log: mac.log, decode: { _ in
                threads.add(Thread.isMainThread ? "main" : "background")
                return [Float](repeating: 0.3, count: 16_000 * 65)
            })
            do {
                _ = try await processing.process(ref: ref)
                XCTAssertFalse(fails)
            } catch {
                XCTAssertTrue(fails, "\(error)")
            }
            XCTAssertEqual(threads.all, ["background"])
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("room-") }
            XCTAssertEqual(left, [], "no chunk is left after \(fails ? "a failed" : "a successful") run")
        }
    }

    /// A Mac that recorded a meeting while it was not the host keeps the recording only. When it becomes the host it processes the meeting
    /// from its own WAV chunks, once, and the other Mac gets the text.
    func testAMacThatBecomesTheHostProcessesTheMeetingItRecordedBefore() async throws {
        let a = try mac("a"), b = try mac("b")
        try makeHost(b, among: [a])
        let folder = try record(on: a)
        try sync(a, to: b)
        let aNode = a.node
        let processing = MeetingProcessingMac(root: a.root, regenerator: stubbedRegenerator(), log: a.log, decode: { _ in [] })
        let current = Runs()
        current.add(b.node)
        let aHost = processing.host(database: a.database, node: { aNode }, jobHost: { current.all.last })
        let whileNotHost = await aHost.runPending()
        XCTAssertEqual(whileNotHost, [], "a is not the host")
        // The user makes a the host.
        try a.database.write { try JobHost.record($0, node: aNode) }
        current.add(aNode)
        let done = await aHost.runPending()
        XCTAssertEqual(done.count, 1)
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8).contains("Ship on Friday."))
        let again = await aHost.runPending()
        XCTAssertEqual(again, [])
        try sync(a, to: b)
        let bDone = await host(on: b, runs: Runs(), label: "b").runPending()
        XCTAssertEqual(bDone, [], "b sees the claim and the text")
    }

    /// A meeting with its own WAV chunks that also has an `audio.m4a` (made for a device that asked) is read from the chunks only.
    func testAMeetingWithItsOwnChunksIgnoresTheCompressedFile() async throws {
        let a = try mac("a")
        let folder = try record(on: a)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let aNode = a.node
        let decoded = Runs()
        let processing = MeetingProcessingMac(root: a.root, regenerator: stubbedRegenerator(), log: a.log,
                                              decode: { _ in decoded.add("decode"); return [Float](repeating: 0.3, count: 16_000 * 65) })
        try a.database.write { try JobHost.record($0, node: aNode) }
        let host = processing.host(database: a.database, node: { aNode }, jobHost: { aNode })
        let done = await host.runPending()
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(decoded.all, [], "the compressed file is not decoded next to the chunks")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("room-001.wav").path))
    }

    // MARK: S2, processing on the phone

    func testAMeetingThePhoneProcessedItselfIsNotProcessedByTheMac() async throws {
        let mac = try mac("a")
        let phone = phone()
        try makeHost(mac, among: [], phone: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(finishedMeeting())
        try sync(phone, to: mac)

        let runs = Runs()
        let macDone = await host(on: mac, runs: runs, label: "a").runPending()
        XCTAssertEqual(macDone, [], "the finished meeting carries the marker and its text")
        try sync(mac, to: phone)
        let again = await host(on: mac, runs: runs, label: "a").runPending()
        XCTAssertEqual(again, [])
        XCTAssertEqual(runs.all, [])
        XCTAssertEqual(try XCTUnwrap(store.meetings().first).summary, "Ship on Friday.")
        XCTAssertEqual(try changes(mac.database).first { $0.recordType == SyncLog.meeting && $0.field == "processed_by" }?.value,
                       SyncLog.json(phone.nodeID ?? ""))
    }

    // MARK: S3 and S4, the setting and the waiting notice

    func testProcessingOnThePhoneIsOfferedOnlyWithEveryModel() {
        let ready = MeetingProcessingSetting.Models(speechToText: true, diarizer: true, speakerEmbedding: true, summariser: true)
        XCTAssertTrue(MeetingProcessingSetting(chosen: .thisPhone, models: ready, hostName: "Studio").phoneOffered)

        var missing = ready
        missing.diarizer = false
        missing.summariser = false
        let setting = MeetingProcessingSetting(chosen: .thisPhone, models: missing, hostName: "Studio")
        XCTAssertFalse(setting.phoneOffered)
        XCTAssertEqual(setting.models.missing, ["Speaker labels", "a summary model"])
        XCTAssertEqual(setting.phoneDetail, "Not available. Missing: Speaker labels, a summary model.")
        XCTAssertEqual(setting.effective, .jobHost, "meetings go to the Mac")
        XCTAssertEqual(setting.hostLabel, "On Studio")
    }

    func testAPhoneWithNoMacProcessesOnItself() {
        let models = MeetingProcessingSetting.Models(speechToText: false, diarizer: false, speakerEmbedding: false, summariser: false)
        let setting = MeetingProcessingSetting(chosen: .jobHost, models: models, hostName: nil, hostKnown: false)
        XCTAssertEqual(setting.effective, .thisPhone, "a recording must not wait for a host that does not exist")
    }

    func testAMeetingWaitsForTheMacByName() {
        XCTAssertEqual(MeetingProcessingSetting.waitingNotice(hostName: "Studio", reachable: false), "Waiting for Studio to make the transcript.")
        XCTAssertEqual(MeetingProcessingSetting.waitingNotice(hostName: "Studio", reachable: true), "Studio is making the transcript.")
        XCTAssertEqual(MeetingProcessing.need(processedBy: nil, jobHost: "node_a", node: "node_phone"), .waiting(forNode: "node_a"))
    }

    // MARK: S5, once across devices

    func testAMeetingIsProcessedOnceWhateverTheDevicesSync() async throws {
        let a = try mac("a"), b = try mac("b")
        let phone = phone()
        try makeHost(a, among: [b], phone: phone)
        try sync(b, to: a)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        let runs = Runs()
        let hostA = host(on: a, runs: runs, label: "a"), hostB = host(on: b, runs: runs, label: "b")
        for _ in 0..<3 {
            try sync(phone, to: a); try sync(phone, to: b)
            _ = await hostB.runPending()
            _ = await hostA.runPending()
            try sync(a, to: b); try sync(b, to: a); try sync(a, to: phone); try sync(b, to: phone)
            try sync(phone, to: a); try sync(phone, to: b)
        }
        XCTAssertEqual(runs.all.count, 1)
        XCTAssertTrue(runs.all[0].hasPrefix("a:"), "the host ran it")
        XCTAssertFalse(try XCTUnwrap(store.meetings().first).isWaiting)
    }

    func testTwoDevicesThatClaimAtTheSameTimeLeaveOneResult() async throws {
        let a = try mac("a"), b = try mac("b")
        let phone = phone()
        try makeHost(a, among: [b], phone: phone)
        LocalMeetingStore(database: phone).save(waitingMeeting())
        try sync(phone, to: a); try sync(phone, to: b)
        // A stale host record on b makes both Macs think they host, so both claim before either sees the other.
        let bNode = b.node
        try b.database.write { try JobHost.record($0, node: bNode) }
        let runs = Runs()
        _ = await host(on: a, runs: runs, label: "a").runPending()
        _ = await host(on: b, runs: runs, label: "b").runPending()
        try sync(a, to: b); try sync(b, to: a)
        let ref = try XCTUnwrap(LocalMeetingStore(database: phone).meetings().first?.ref)
        let claimA = try a.database.read { try MeetingProcessing.fields($0, ref: ref)?.processedBy }
        let claimB = try b.database.read { try MeetingProcessing.fields($0, ref: ref)?.processedBy }
        XCTAssertEqual(claimA, claimB, "both Macs agree on the one that holds it")
    }

    // MARK: S6, a Mac meeting that is not on the host

    func testAMeetingRecordedOnAMacIsProcessedOnlyByTheJobHost() async throws {
        let a = try mac("a"), b = try mac("b")
        try makeHost(b, among: [a])
        let folder = try record(on: a)
        try sync(a, to: b)

        let runs = Runs()
        let aDone = await host(on: a, runs: runs, label: "a").runPending()
        XCTAssertEqual(aDone, [], "a is not the job host")
        let bDone = await host(on: b, runs: runs, label: "b").runPending()
        XCTAssertEqual(bDone.count, 1)
        try sync(b, to: a)
        _ = await host(on: a, runs: runs, label: "a").runPending()
        XCTAssertEqual(runs.all.count, 1)
        XCTAssertTrue(runs.all[0].hasPrefix("b:"))
        // The recording Mac shows what the host made.
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8), "- Ship on Friday.\n")
    }

    // MARK: Failure

    func testAFailedRunGivesTheClaimUpSoTheNextPassTriesAgain() async throws {
        let mac = try mac("a")
        let phone = phone()
        try makeHost(mac, among: [], phone: phone)
        LocalMeetingStore(database: phone).save(waitingMeeting())
        try sync(phone, to: mac)
        struct Boom: Error {}
        let failing = MeetingProcessingHost(database: mac.database, node: { mac.node }, jobHost: { mac.node }, hasAudio: { _ in true },
                                            process: { _ in throw Boom() })
        let failed = await failing.runPending()
        XCTAssertEqual(failed, [])
        let runs = Runs()
        let retried = await host(on: mac, runs: runs, label: "a").runPending()
        XCTAssertEqual(retried.count, 1)
    }

    func testAClaimCutShortByAQuitIsTakenUpAgain() async throws {
        let mac = try mac("a")
        let phone = phone()
        try makeHost(mac, among: [], phone: phone)
        LocalMeetingStore(database: phone).save(waitingMeeting())
        try sync(phone, to: mac)
        let node = mac.node
        let ref = try mac.database.read { try MeetingProcessing.pending($0, node: node, jobHost: node, hasAudio: { _ in true }) }.first ?? ""
        XCTAssertTrue(try mac.database.write { try MeetingProcessing.claim($0, ref: ref, node: node) }, "the app quit after this claim")
        let runs = Runs()
        let resumed = await host(on: mac, runs: runs, label: "a").runPending()
        XCTAssertEqual(resumed, [ref])
        XCTAssertEqual(runs.all.count, 1)
    }

    // MARK: #1360, a meeting with saved text is never processed again

    /// Counts the runs of the stubbed transcriber, summariser and decoder of one adapter.
    private final class Work: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (transcribed: 0, summarised: 0, decoded: 0)
        func transcribed() { lock.lock(); counts.transcribed += 1; lock.unlock() }
        func summarised() { lock.lock(); counts.summarised += 1; lock.unlock() }
        func decoded() { lock.lock(); counts.decoded += 1; lock.unlock() }
        var total: Int { lock.lock(); defer { lock.unlock() }; return counts.transcribed + counts.summarised + counts.decoded }
    }

    private func countingRegenerator(_ work: Work) -> MeetingRegenerator {
        let regenerator = stubbedRegenerator()
        let make = regenerator.makeTranscriber
        regenerator.makeTranscriber = { work.transcribed(); return make() }
        regenerator.summarize = { _, _, _, _ in work.summarised(); return "## Summary\nShip on Friday.\n" }
        return regenerator
    }

    private func adapter(_ mac: Mac, work: Work) -> MeetingProcessingMac {
        MeetingProcessingMac(root: mac.root, regenerator: countingRegenerator(work), log: mac.log,
                             decode: { _ in work.decoded(); return [Float](repeating: 0.3, count: 16_000 * 65) })
    }

    private static let savedTranscript = "# Meeting 2026-12-01 10:30 (Room)\n[10:30:05] Speaker 1: Saved text.\n"
    private static let savedSummary = "## Summary\nSaved summary.\n"

    /// A meeting this Mac recorded whose text is only in the `meetings` row, with the audio left as `audio.m4a`, and a log damaged by the
    /// bug: this Mac holds the claim and the transcript and summary are `null`.
    private func damagedOwnMeeting(on mac: Mac) throws -> (folder: URL, ref: String) {
        MeetingStore.database = mac.database
        let folder = mac.root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let ref = try XCTUnwrap(MeetingIdentity.ref(folder: folder, records: RecordRefs(database: mac.database)))
        try MeetingStore.writeTranscript(Self.savedTranscript, in: folder)
        try MeetingStore.writeSummary(Self.savedSummary, in: folder)
        let node = mac.node
        let started = try XCTUnwrap(MeetingLibrary.date(folderName: folder.lastPathComponent)).timeIntervalSince1970
        try mac.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [
                ("recorder", node), ("started_at", started), ("title", nil), ("transcript", nil), ("summary", nil),
                (MeetingProcessing.processedByField, node)]), agent: .default)
        }
        return (folder, ref)
    }

    /// The `v2` stamp the version before this fix kept for a folder with no text files.
    private func oldStamp(_ mac: Mac, folder: URL, ref: String) throws {
        try mac.database.write {
            try $0.execute("""
                INSERT INTO sync_files(path, record_type, record_id, stamp) VALUES(?, ?, ?, 'v2|-|-|-')
                ON CONFLICT(path) DO UPDATE SET stamp = excluded.stamp
                """, [SyncFiles.key(folder), SyncLog.meeting, ref])
        }
    }

    func testAMeetingWithSavedTextIsNotProcessedAgainWhateverTheLogSays() async throws {
        let mac = try mac("a", file: true)
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        let (folder, ref) = try damagedOwnMeeting(on: mac)
        try MeetingStore.writeTranscriptPrev("old transcript", in: folder)
        try MeetingStore.writeSummaryPrev("old summary", in: folder)
        let before = try XCTUnwrap(MeetingStore.row(id: folder.lastPathComponent))
        let work = Work()
        let host = adapter(mac, work: work).host(database: mac.database, node: { node }, jobHost: { node })

        let done = await host.runPending()

        XCTAssertEqual(done, [])
        XCTAssertEqual(work.total, 0, "nothing is transcribed, summarised or decoded")
        XCTAssertFalse(MeetingProcessingMac.hasAudio(ref: ref, root: mac.root))
        let after = try XCTUnwrap(MeetingStore.row(id: folder.lastPathComponent))
        XCTAssertEqual(after.transcript, Self.savedTranscript)
        XCTAssertEqual(after.summary, Self.savedSummary)
        XCTAssertEqual(after.transcriptPrev, "old transcript")
        XCTAssertEqual(after.summaryPrev, "old summary")
        XCTAssertEqual(after.updatedAt, before.updatedAt, "the row was not written")
    }

    func testAPhoneMeetingTheMacProcessedKeepsItsTextInTheLogThroughTheAdapter() async throws {
        let mac = try mac("a", file: true)
        let phone = phone()
        MeetingStore.database = mac.database
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        try sync(mac, to: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let work = Work()
        let host = adapter(mac, work: work).host(database: mac.database, node: { node }, jobHost: { node })

        let done = await host.runPending()

        XCTAssertEqual(done, [ref])
        let merged = try XCTUnwrap(mac.log.merged(SyncLog.meeting, ref))
        let transcript = try XCTUnwrap(merged.value("transcript") as? String)
        let summary = try XCTUnwrap(merged.value("summary") as? String)
        XCTAssertTrue(transcript.contains("Ship on Friday."), "the log has the transcript, not an empty text: \(transcript)")
        XCTAssertEqual(summary, "## Summary\nShip on Friday.\n")
        let row = try XCTUnwrap(MeetingStore.row(id: folder.lastPathComponent))
        XCTAssertEqual(row.transcript, transcript)
        XCTAssertEqual(row.summary, summary)
        let again = await host.runPending()
        XCTAssertEqual(again, [])
        mac.log.catchUpMeetings(mac.root)
        let afterCatchUp = try XCTUnwrap(mac.log.merged(SyncLog.meeting, ref))
        XCTAssertEqual(afterCatchUp.value("transcript") as? String, transcript, "the catch-up keeps the text")
        try sync(mac, to: phone)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.transcript, transcript)
        XCTAssertEqual(meeting.summary, summary)
    }

    func testAMeetingTheMacRecordedIsProcessedOnceFromItsChunksAndTheLogHasTheText() async throws {
        let a = try mac("a", file: true)
        let phone = phone()
        MeetingStore.database = a.database
        let folder = try record(on: a)
        let aNode = a.node
        try a.database.write { try JobHost.record($0, node: aNode) }
        let work = Work()
        let host = adapter(a, work: work).host(database: a.database, node: { aNode }, jobHost: { aNode })

        let done = await host.runPending()

        let ref = try XCTUnwrap(MeetingIdentity.storedRef(folder: folder))
        XCTAssertEqual(done, [ref])
        let merged = try XCTUnwrap(a.log.merged(SyncLog.meeting, ref))
        let transcript = try XCTUnwrap(merged.value("transcript") as? String)
        XCTAssertTrue(transcript.contains("Ship on Friday."), "the log has the transcript: \(transcript)")
        XCTAssertEqual(merged.value("summary") as? String, "## Summary\nShip on Friday.\n")
        let row = try XCTUnwrap(MeetingStore.row(id: folder.lastPathComponent))
        XCTAssertEqual(row.transcript, transcript)
        XCTAssertEqual(row.summary, "## Summary\nShip on Friday.\n")
        let again = await host.runPending()
        XCTAssertEqual(again, [])
        let runs = work.total
        a.log.catchUpMeetings(a.root)
        let afterRestart = await host.runPending()
        XCTAssertEqual(afterRestart, [])
        XCTAssertEqual(work.total, runs)
        try sync(a, to: phone)
        let store = LocalMeetingStore(database: phone)
        XCTAssertEqual(store.meetings().first?.transcript, transcript)
        XCTAssertEqual(store.meetings().first?.summary, "## Summary\nShip on Friday.\n")
    }

    func testADatabaseLeftByTheBugForAMeetingTheMacRecordedIsRepairedWithoutTranscribing() async throws {
        let mac = try mac("a", file: true)
        let phone = phone()
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        let (folder, ref) = try damagedOwnMeeting(on: mac)
        try oldStamp(mac, folder: folder, ref: ref)
        let work = Work()
        let host = adapter(mac, work: work).host(database: mac.database, node: { node }, jobHost: { node })

        mac.log.catchUpMeetings(mac.root)
        let done = await host.runPending()

        XCTAssertEqual(done, [])
        XCTAssertEqual(work.total, 0)
        let merged = try XCTUnwrap(mac.log.merged(SyncLog.meeting, ref))
        XCTAssertEqual(merged.value("transcript") as? String, Self.savedTranscript)
        XCTAssertEqual(merged.value("summary") as? String, Self.savedSummary)
        try sync(mac, to: phone)
        let meeting = try XCTUnwrap(LocalMeetingStore(database: phone).meetings().first)
        XCTAssertEqual(meeting.transcript, Self.savedTranscript)
        XCTAssertEqual(meeting.summary, Self.savedSummary)
        let logged = try changes(mac.database).count
        mac.log.catchUpMeetings(mac.root)
        XCTAssertEqual(try changes(mac.database).count, logged, "a second catch-up logs nothing")
    }

    func testADatabaseLeftByTheBugForAPhoneMeetingIsRepairedWithoutTranscribing() async throws {
        let mac = try mac("a", file: true)
        let phone = phone()
        MeetingStore.database = mac.database
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        try sync(mac, to: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        try MeetingStore.writeTranscript(Self.savedTranscript, in: folder)
        try MeetingStore.writeSummary(Self.savedSummary, in: folder)
        // What the bug logged: the claim and an empty transcript.
        try mac.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [
                ("transcript", ""), ("summary", nil), (MeetingProcessing.processedByField, node)]), agent: nil)
        }
        try oldStamp(mac, folder: folder, ref: ref)
        let work = Work()
        let host = adapter(mac, work: work).host(database: mac.database, node: { node }, jobHost: { node })

        mac.log.catchUpMeetings(mac.root)
        let done = await host.runPending()

        XCTAssertEqual(done, [])
        XCTAssertEqual(work.total, 0)
        let merged = try XCTUnwrap(mac.log.merged(SyncLog.meeting, ref))
        XCTAssertEqual(merged.value("transcript") as? String, Self.savedTranscript)
        XCTAssertEqual(merged.value("summary") as? String, Self.savedSummary)
        try sync(mac, to: phone)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.transcript, Self.savedTranscript)
        XCTAssertEqual(meeting.summary, Self.savedSummary)
        XCTAssertEqual(meeting.recorder, phone.nodeID, "the phone is still the recording device")
        let logged = try changes(mac.database).count
        mac.log.catchUpMeetings(mac.root)
        XCTAssertEqual(try changes(mac.database).count, logged, "a second catch-up logs nothing")
    }

    /// A run cut short leaves the claim and no text anywhere, so the next start processes the meeting once.
    func testAClaimCutShortIsProcessedOnceWithTheDatabaseBehindTheAdapter() async throws {
        let mac = try mac("a", file: true)
        let phone = phone()
        MeetingStore.database = mac.database
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        try sync(mac, to: phone)
        let store = LocalMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        XCTAssertTrue(try mac.database.write { try MeetingProcessing.claim($0, ref: ref, node: node) }, "the app quit after this claim")
        XCTAssertTrue(MeetingProcessingMac.hasAudio(ref: ref, root: mac.root), "no saved transcript, audio here")
        let work = Work()
        let host = adapter(mac, work: work).host(database: mac.database, node: { node }, jobHost: { node })

        let resumed = await host.runPending()
        XCTAssertEqual(resumed, [ref])
        let again = await host.runPending()
        XCTAssertEqual(again, [])
    }
}
