#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// #919: the notes typed about a meeting, in the summary prompt, in the meeting's folder and across paired devices. The prompts the
/// two Mac callers send are in `MeetingNotesPromptTests` (IronPetTests).
@MainActor
final class MeetingNotesTests: XCTestCase {
    private var dir: URL!

    private struct Mac {
        let database: Database
        let log: SyncFiles
        let root: URL
        var node: String { NodeIdentity.nodeID(in: database) ?? "" }
    }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private let notes = "- budget: 40k, not 60k\n- Ana owns the launch\n"

    // MARK: S4 and S5, the prompt

    func testThePromptHoldsTheFullNotesAfterTheTranscriptAndAsksForEveryPoint() async throws {
        let long = String(repeating: "- a point to keep {transcript}\n", count: 3000) + "- the last point"
        let prompt = MeetingSummary.prompt(transcript: "TRANSCRIPT", notes: long)
        XCTAssertTrue(prompt.contains("TRANSCRIPT\n\n"))
        XCTAssertTrue(prompt.hasSuffix("--- notes.md ---\n" + long), "the notes are whole and as typed")
        XCTAssertTrue(prompt.contains("cover the point of every note"))
        XCTAssertTrue(prompt.contains("keep the notes' order and wording where you can"))
    }

    func testTheNotesSurviveTheCutOfALongTranscriptAndComeBeforeTheSuggestions() async {
        let limit = ConfigStore.shared.config.meetings.transcriptCharacters
        let prompt = MeetingSummary.prompt(transcript: String(repeating: "x", count: limit + 10), notes: notes, suggest: true)
        XCTAssertTrue(prompt.contains("was cut here"))
        XCTAssertTrue(prompt.contains("--- notes.md ---\n" + notes))
        XCTAssertTrue(prompt.hasSuffix(Prompts.text("meeting-suggestions")))
    }

    func testBlankOrMissingNotesLeaveThePromptAsItWas() async throws {
        let golden = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/prompts/meeting-summary.txt")
        let expected = try String(contentsOf: golden, encoding: .utf8)
        for blank: String? in [nil, "", " \n\t\n"] {
            XCTAssertEqual(MeetingSummary.prompt(transcript: "TRANSCRIPT", notes: blank), expected)
        }
        XCTAssertEqual(MeetingSummary.prompt(transcript: "TRANSCRIPT", notes: MeetingNotes.read(dir)), expected, "no notes.md")
    }

    // MARK: S3, the meeting's page

    func testTheAPIReadsAndSavesTheNotesOfAFinishedMeeting() async throws {
        let folder = dir.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = MeetingLibrary(root: dir)
        let api = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: library)
        await api.reloaded()
        XCTAssertEqual(api.notes(folder.lastPathComponent), "")

        try api.saveNotes(folder.lastPathComponent, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.md").path), "nothing typed, no file")
        let before = api.notesRevision
        try api.saveNotes(folder.lastPathComponent, notes)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("notes.md"), encoding: .utf8), notes)
        XCTAssertEqual(api.notes(folder.lastPathComponent), notes)
        XCTAssertGreaterThan(api.notesRevision, before, "an open editor reads them again")
        try api.saveNotes(folder.lastPathComponent, "")
        XCTAssertEqual(api.notes(folder.lastPathComponent), "", "cleared notes stay cleared")
        XCTAssertThrowsError(try api.saveNotes("2026-01-01-0000", "x"))
    }

    // MARK: S8, the exchange

    private func mac(_ name: String) throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let root = dir.appendingPathComponent("\(name)/meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Mac(database: database, log: SyncFiles(database: database), root: root)
    }

    private func phone() throws -> PhoneCacheDatabase {
        let folder = dir.appendingPathComponent("phone", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return PhoneCacheDatabase(directory: folder)
    }

    private func apply(_ batch: [Change], to mac: Mac) throws {
        try mac.database.write { try SyncLog.apply($0, batch) }
        SyncedMeetings.apply(root: mac.root, log: mac.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func sync(_ from: Mac, to: Mac) throws { try apply(try from.database.read { try SyncLog.changes($0) }, to: to) }
    private func sync(_ phone: PhoneCacheDatabase, to mac: Mac) throws { try apply(try phone.changes(), to: mac) }
    private func sync(_ mac: Mac, to phone: PhoneCacheDatabase) throws { try phone.apply(try mac.database.read { try SyncLog.changes($0) }) }

    private func waitingMeeting() -> CachedMeeting {
        CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 30, lines: [], speakers: [], notes: notes)
    }

    /// The host has the notes before it starts, and its summary prompt is built from them.
    func testTheHostHasThePhonesNotesBeforeItProcessesTheMeeting() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        try sync(mac, to: phone)
        let store = CachedMeetingStore(database: phone)
        store.save(waitingMeeting())
        // One batch holds the meeting and its notes, so a host that can claim it has them.
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        XCTAssertEqual(MeetingNotes.read(folder), notes)

        // Even with the file not written yet, the notes come from the log before the run.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("notes.md"))
        try Data([1]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let regenerator = MeetingRegenerator()
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [NotesStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.recogniseSpeakers = { false }
        regenerator.meetingConfig = { Config.Meetings() }
        var seen = ""
        regenerator.summarize = { _, _, folder, _ in
            seen = MeetingNotes.read(folder)
            return "## Summary\nDone.\n"
        }
        let processing = MeetingProcessingMac(root: mac.root, regenerator: regenerator, log: mac.log,
                                              decode: { _ in [Float](repeating: 0.3, count: 16_000 * 5) })
        let done = await processing.host(database: mac.database, node: { node }, jobHost: { node }).runPending()
        XCTAssertEqual(done, [ref])
        XCTAssertEqual(seen, notes)
        try sync(mac, to: phone)
        XCTAssertEqual(store.meetings().first?.notes, notes)
    }

    func testTheLaterEditWinsBetweenThePhoneAndTheMac() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let store = CachedMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: try XCTUnwrap(store.meetings().first?.ref), root: mac.root))

        // The Mac edits a meeting the phone recorded.
        try MeetingNotes.save("from the Mac", in: folder)
        mac.log.meeting(folder)
        try sync(mac, to: phone)
        XCTAssertEqual(store.meetings().first?.notes, "from the Mac")

        store.setNotes(id: "rec-1", "")
        try sync(phone, to: mac)
        XCTAssertEqual(MeetingNotes.read(folder), "", "clearing syncs")
    }

    /// A Mac's own meeting takes another device's notes, and a change to something else does not put back older notes over ones
    /// still being typed.
    func testAMacMeetingTakesThePhonesNotesAndKeepsItsOwnUnloggedOnes() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let folder = mac.root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeetingNotes.save("typed on the Mac", in: folder)
        mac.log.meeting(folder)
        try sync(mac, to: phone)
        let store = CachedMeetingStore(database: phone)
        let id = try XCTUnwrap(store.meetings().first?.id)
        XCTAssertEqual(store.meetings().first?.notes, "typed on the Mac")

        try MeetingNotes.save("typed on the Mac, and more", in: folder)
        store.rename(id: id, title: "Planning")
        try sync(phone, to: mac)
        XCTAssertEqual(MeetingNotes.read(folder), "typed on the Mac, and more")

        mac.log.meeting(folder)
        try sync(mac, to: phone)
        store.setNotes(id: id, "typed on the phone")
        try sync(phone, to: mac)
        XCTAssertEqual(MeetingNotes.read(folder), "typed on the phone")
    }

    /// Text typed on the Mac and not logged yet is not overwritten by a change that arrives from the phone. It is logged first, so it
    /// is the later edit and the phone gets it.
    func testNotesTypedOnTheMacAndNotLoggedYetSurviveAChangeFromThePhone() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let store = CachedMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: try XCTUnwrap(store.meetings().first?.ref), root: mac.root))
        XCTAssertEqual(MeetingNotes.read(folder), notes)

        // Typed a moment ago: the file has it, the log does not.
        try MeetingNotes.save(notes + "- typed on the Mac, not logged yet\n", in: folder)
        store.setNotes(id: "rec-1", "from the phone")
        try sync(phone, to: mac)
        XCTAssertEqual(MeetingNotes.read(folder), notes + "- typed on the Mac, not logged yet\n")

        try sync(mac, to: phone)
        XCTAssertEqual(store.meetings().first?.notes, notes + "- typed on the Mac, not logged yet\n")
    }

    /// The same for the host that starts a summary: the notes in its prompt are the ones just typed there.
    func testTheHostKeepsNotesTypedThereThatAreNotLoggedYet() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let node = mac.node
        try mac.database.write { try JobHost.record($0, node: node) }
        try sync(mac, to: phone)
        let store = CachedMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        let typed = notes + "- typed on the host, not logged yet\n"
        try MeetingNotes.save(typed, in: folder)
        // The phone's edit reaches the log, and the processing run starts before the folder pass has written it.
        store.setNotes(id: "rec-1", "from the phone")
        let batch = try phone.changes()
        try mac.database.write { try SyncLog.apply($0, batch) }

        try Data([1]).write(to: folder.appendingPathComponent(MeetingProcessingMac.audioName))
        let regenerator = MeetingRegenerator()
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [NotesStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.recogniseSpeakers = { false }
        regenerator.meetingConfig = { Config.Meetings() }
        var seen = ""
        regenerator.summarize = { _, _, folder, _ in
            seen = MeetingNotes.read(folder)
            return "## Summary\nDone.\n"
        }
        let processing = MeetingProcessingMac(root: mac.root, regenerator: regenerator, log: mac.log,
                                              decode: { _ in [Float](repeating: 0.3, count: 16_000 * 5) })
        let done = await processing.host(database: mac.database, node: { node }, jobHost: { node }).runPending()
        XCTAssertEqual(done, [ref])
        XCTAssertEqual(seen, typed)
    }

    /// Notes the log wrote into the folder are not logged again as typed here: a second edit from the phone still wins.
    func testNotesWrittenFromTheLogAreNotMistakenForTypedOnes() async throws {
        let mac = try mac("a")
        let phone = try phone()
        let store = CachedMeetingStore(database: phone)
        store.save(waitingMeeting())
        try sync(phone, to: mac)
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        let folder = try XCTUnwrap(MeetingProcessingMac.folder(ref: ref, root: mac.root))
        for text in ["second", "third, and longer"] {
            store.setNotes(id: "rec-1", text)
            let batch = try phone.changes()
            try mac.database.write { try SyncLog.apply($0, batch) }
            SyncedMeetings.writeNotes(id: ref, in: folder, log: mac.log)
            XCTAssertEqual(MeetingNotes.read(folder), text)
        }
    }

    /// Typing during a recording logs the notes alone: a meeting the log does not have yet is left for the end of the recording, and one
    /// it has gets the notes, not the half-written transcript.
    func testNotesTypedWhileRecordingLogNothingElseOfTheMeeting() async throws {
        let mac = try mac("a")
        let folder = mac.root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "# Meeting\n[10:30:05] Me: half".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try MeetingNotes.save("first note", in: folder)
        mac.log.scheduleMeeting(folder)
        mac.log.wait()
        XCTAssertTrue(try mac.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.meeting }.isEmpty,
                      "a meeting the log does not have yet is not logged by typing")

        mac.log.meeting(folder)
        try "# Meeting\n[10:30:05] Me: half a sentence".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try MeetingNotes.save("first note, and a second", in: folder)
        mac.log.scheduleMeeting(folder)
        mac.log.wait()
        let changes = try mac.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.meeting }
        XCTAssertEqual(changes.filter { $0.field == "notes" }.count, 2)
        XCTAssertEqual(changes.filter { $0.field == "transcript" }.count, 1, "the transcript is not logged again")
    }

    /// A meeting with no notes logs no notes field, so its catch-up cannot clear another device's.
    func testAMeetingWithoutNotesLogsNone() async throws {
        let mac = try mac("a")
        let folder = mac.root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        mac.log.meeting(folder)
        let fields = try mac.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.meeting }.map(\.field)
        XCTAssertTrue(fields.contains("title"))
        XCTAssertFalse(fields.contains("notes"))
    }
}

/// A transcription server that hears one sentence in every chunk.
private final class NotesStub: URLProtocol, @unchecked Sendable {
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
