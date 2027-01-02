import XCTest
import IronPetKit
@testable import IronPetCore

/// Sync step 7a (#762): meeting records, transcripts and summaries reach every device with the device that recorded them, and the audio
/// follows in its own pass (`MeetingAudioSyncTests`). Two Macs and a standalone phone exchange their change logs the way the sync loops do, and each writes
/// what it receives into its own store.
@MainActor
final class SyncMeetingsTests: XCTestCase {
    private var dir: URL!
    private var previousStore: Database?

    /// A Mac in the test: its database, the log the stores write to, and its meetings folder.
    private struct Mac {
        let name: String
        let database: Database
        let log: SyncFiles
        let root: URL
        var node: String { NodeIdentity.nodeID(in: database) ?? "" }
    }

    override func setUp() async throws {
        previousStore = MeetingStore.database
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-meetings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        MeetingStore.database = previousStore
        SyncFiles.shared = nil
        ChatDevices.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    /// `file` backs the Mac with a database file, as the app does. `MeetingStore` reads while a read of the same database runs, and an
    /// in-memory database has one queue for both.
    private func mac(_ name: String, file: Bool = false) throws -> Mac {
        let database = try Database(path: file ? dir.appendingPathComponent("\(name).db") : nil, migrations: AppMigrations.all)
        let root = dir.appendingPathComponent("\(name)/meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Mac(name: name, database: database, log: SyncFiles(database: database), root: root)
    }

    private func phone(_ name: String = "phone") -> PhoneCacheDatabase {
        let folder = dir.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return PhoneCacheDatabase(directory: folder)
    }

    private static let transcript = "# Meeting 2026-12-01 10:30 (Zoom)\n[10:30:05] Me: Shall we ship on Friday?\n[10:31:40] Them: Yes.\n"

    /// A meeting recorded on `mac`, with its audio chunks, logged as the app logs it. Returns its folder.
    @discardableResult
    private func record(on mac: Mac, folder name: String = "2026-12-01-1030", title: String? = nil, summary: String? = "- Ship on Friday.\n",
                        audioSeconds: Int = 10) throws -> URL {
        let folder = mac.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.transcript.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        if let summary { try summary.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8) }
        if let title { try MeetingSuggestions.setTitle(title, in: folder) }
        try WAV.encode([Int16](repeating: 1000, count: WAV.sampleRate * audioSeconds)).write(to: folder.appendingPathComponent("mic-001.wav"))
        mac.log.meeting(folder)
        return folder
    }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    /// What `from` holds goes to `to` and into its meetings folder, as a push or a pull does. The delete removes the folder outright, so a
    /// test leaves nothing in the real Trash.
    private func sync(_ from: Mac, to: Mac) throws {
        let batch = try changes(from.database)
        try to.database.write { try SyncLog.apply($0, batch) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func sync(_ phone: PhoneCacheDatabase, to: Mac) throws {
        let batch = try phone.changes()
        try to.database.write { try SyncLog.apply($0, batch) }
        SyncedMeetings.apply(root: to.root, log: to.log, discard: { try? FileManager.default.removeItem(at: $0) })
    }

    private func ref(_ folder: URL) throws -> String { try XCTUnwrap(MeetingIdentity.storedRef(folder: folder)) }

    private func files(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func folders(_ mac: Mac) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: mac.root, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
    }

    private func phoneMeeting(id: String = "rec-1", title: String? = nil) -> CachedMeeting {
        CachedMeeting(id: id, startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 125,
                     lines: [.init(start: 0, speakerID: 1, speaker: "Speaker 1", text: "Ship it on Friday.")],
                     speakers: [.init(id: 1, seconds: 30, centroid: [0.5])], summary: "Ship on Friday.", title: title)
    }

    // MARK: S1, a Mac meeting on the phone

    func testAMacMeetingShowsOnThePhoneWithItsTextAndTheMacAsRecordingDevice() async throws {
        let a = try mac("a")
        let folder = try record(on: a, title: "Friday release")
        let phone = phone()
        try phone.apply(try changes(a.database))

        let meeting = try XCTUnwrap(CachedMeetingStore(database: phone).meetings().first)
        XCTAssertEqual(meeting.id, try ref(folder))
        XCTAssertEqual(meeting.title, "Friday release")
        XCTAssertEqual(meeting.summary, "- Ship on Friday.\n")
        XCTAssertEqual(meeting.transcript, Self.transcript)
        XCTAssertEqual(meeting.recorder, a.node, "the Mac is the recording device")
        XCTAssertEqual(meeting.startedAt, MeetingLibrary.date(folderName: "2026-12-01-1030"))
        XCTAssertEqual(meeting.duration, 10, "the length of the audio on the Mac")
        XCTAssertEqual(try changes(a.database).filter { $0.recordType == SyncLog.meeting && $0.field == "recorder" }.map(\.value), [SyncLog.json(a.node)])
        XCTAssertEqual(try phone.changes().filter { $0.nodeID == phone.nodeID }, [], "the phone logs nothing it applied")
    }

    func testASummaryFromAnotherDeviceIsReportedOnceForTheJobHostsScan() async throws {
        let a = try mac("a")
        let phone = phone()
        CachedMeetingStore(database: phone).save(phoneMeeting())
        let batch = try phone.changes()
        try a.database.write { try SyncLog.apply($0, batch) }

        let first = SyncedMeetings.apply(root: a.root, log: a.log, discard: { try? FileManager.default.removeItem(at: $0) })
        XCTAssertEqual(first.summaries.map(\.text), ["Ship on Friday."])

        try a.database.write { try SyncLog.apply($0, batch) }
        let second = SyncedMeetings.apply(root: a.root, log: a.log, discard: { try? FileManager.default.removeItem(at: $0) })
        XCTAssertEqual(second.summaries, [], "the same summary is not scanned again")
    }

    // MARK: S2, a phone meeting on the Mac

    func testAPhoneMeetingShowsOnTheMacWithItsTextAndNoAudio() async throws {
        let a = try mac("a")
        let phone = phone()
        let store = CachedMeetingStore(database: phone)
        store.save(phoneMeeting())
        let saved = try XCTUnwrap(store.meetings().first)

        try sync(phone, to: a)

        let folder = try XCTUnwrap(folders(a).first)
        XCTAssertEqual(try ref(folder), saved.ref)
        XCTAssertEqual(MeetingLibrary.date(folderName: folder.lastPathComponent).map { Int($0.timeIntervalSince1970) / 60 },
                       Int(saved.startedAt.timeIntervalSince1970) / 60)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8), saved.transcript)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8), "Ship on Friday.")
        XCTAssertFalse(files(folder).contains { MeetingFolderScan.chunkName($0) != nil || $0.hasSuffix(".wav") }, "no audio is copied: \(files(folder))")
        XCTAssertEqual(a.log.meetingRecorders()[try ref(folder)], try phone.nodeID.map { $0 })

        let library = MeetingLibrary(root: a.root)
        await library.reloaded()
        let record = try XCTUnwrap(library.meetings.first)
        XCTAssertTrue(record.hasTranscript && record.hasSummary)
        XCTAssertFalse(record.hasAudio)

        // The Mac never logs the meeting back as its own.
        a.log.catchUpMeetings(a.root)
        XCTAssertEqual(try changes(a.database).filter { $0.nodeID == a.node && $0.recordType == SyncLog.meeting }, [])
    }

    // MARK: S3, a rename and a delete

    func testADeleteOnOneDeviceBeatsAnEarlierRenameOnAnother() async throws {
        let a = try mac("a"), b = try mac("b")
        let phone = phone()
        let folderA = try record(on: a)
        try sync(a, to: b)
        try phone.apply(try changes(a.database))
        let folderB = try XCTUnwrap(folders(b).first)
        let id = try ref(folderA)

        // B renames it, then the phone deletes it.
        try MeetingSuggestions.setTitle("Renamed on B", in: folderB)
        b.log.meeting(folderB)
        let store = CachedMeetingStore(database: phone)
        store.delete(id: id)

        try sync(b, to: a)
        XCTAssertEqual(MeetingSuggestions.title(in: folderA), "Renamed on B", "the rename reaches the recording Mac")
        try sync(phone, to: a)
        try sync(phone, to: b)
        try phone.apply(try changes(a.database))
        try phone.apply(try changes(b.database))

        XCTAssertEqual(folders(a), [], "A ends without the meeting")
        XCTAssertEqual(folders(b), [], "B ends without it")
        XCTAssertEqual(store.meetings(), [], "the phone ends without it, and the rename did not bring it back")
    }

    func testARenameThatArrivesAfterTheDeleteDoesNotBringTheMeetingBack() async throws {
        let a = try mac("a")
        let phone = phone()
        let folder = try record(on: a)
        try phone.apply(try changes(a.database))
        let id = try ref(folder)

        let store = CachedMeetingStore(database: phone)
        store.rename(id: id, title: "Renamed on the phone")
        store.delete(id: id)
        let start = try changes(a.database).count
        // The Mac gets the delete before the rename: the changes arrive in the other order.
        let fromPhone = try phone.changes().filter { $0.nodeID == phone.nodeID }
        try a.database.write { try SyncLog.apply($0, fromPhone.reversed().filter { $0.op == .delete }) }
        try a.database.write { try SyncLog.apply($0, fromPhone.filter { $0.op != .delete }) }
        SyncedMeetings.apply(root: a.root, log: a.log, discard: { try? FileManager.default.removeItem(at: $0) })

        XCTAssertEqual(folders(a), [])
        XCTAssertGreaterThan(try changes(a.database).count, start)
    }

    // MARK: S4, nothing is processed

    func testAMeetingFromSyncIsNeverTranscribedOrSummarisedOnTheMac() async throws {
        let a = try mac("a"), b = try mac("b")
        try record(on: a)
        try sync(a, to: b)

        let folder = try XCTUnwrap(folders(b).first)
        XCTAssertEqual(files(folder).sorted(), ["meeting.id", "summary.md", "transcript.md"], "only the text arrived: no audio to process")
        let library = MeetingLibrary(root: b.root)
        await library.reloaded()
        let record = try XCTUnwrap(library.meetings.first)
        XCTAssertFalse(record.hasAudio)
        XCTAssertNil(library.regenerator.activeID, "no regeneration started")
        XCTAssertNotNil(library.regenerator.unavailableReason(for: record, activeFolder: nil, requiresAudio: true), "a full rebuild needs audio, which is not here")
    }

    // MARK: S5, two Macs

    func testAMeetingRecordedOnOneMacShowsOnTheOtherWithTheFirstMacAsRecordingDevice() async throws {
        let a = try mac("a"), b = try mac("b")
        // Each Mac logs its own name, as `ChatDevices` does, so the other can name it.
        _ = ChatDevices(database: a.database, clients: nil, thisName: { "Studio Mac" })
        let devicesB = ChatDevices(database: b.database, clients: nil, thisName: { "MacBook Pro" })
        let folderA = try record(on: a, title: "Friday release")
        try sync(a, to: b)
        ChatDevices.shared = devicesB
        SyncFiles.shared = b.log

        let library = MeetingLibrary(root: b.root)
        await library.reloaded()
        let meeting = try XCTUnwrap(library.meetings.first)
        XCTAssertEqual(meeting.title, "Friday release")
        XCTAssertEqual(meeting.device?.name, "Studio Mac")
        XCTAssertEqual(try ref(try XCTUnwrap(folders(b).first)), try ref(folderA))
        XCTAssertEqual(b.log.meetingRecorders()[try ref(folderA)], a.node)
        XCTAssertEqual(try changes(b.database).filter { $0.nodeID == b.node && $0.recordType == SyncLog.meeting }, [], "B logs nothing for it")

        // The meeting B recorded itself shows B's own name.
        let own = try record(on: b, folder: "2026-12-02-0900")
        await library.reloaded()
        XCTAssertEqual(library.meetings.first { $0.folder.lastPathComponent == own.lastPathComponent }?.device?.name, "MacBook Pro")
    }

    // MARK: Assumptions

    /// A meeting logged before this version has none of the new fields. The first catch-up logs the recording device, the start and the
    /// length, as this Mac's.
    func testAMeetingLoggedBeforeThisVersionGetsThisMacAsRecorderOnTheNextCatchUp() async throws {
        let a = try mac("a")
        let folder = a.root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.transcript.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        a.log.catchUpMeetings(a.root)
        // Put back the stamp an older version kept: no version prefix.
        let old = SyncFiles.meetingStamp(folder).replacingOccurrences(of: "v3|", with: "")
        try a.database.write { try $0.execute("UPDATE sync_files SET stamp = ? WHERE record_type = ?", [old, SyncLog.meeting]) }
        try a.database.write { try $0.execute("DELETE FROM sync_changes WHERE record_type = ? AND field IN ('recorder', 'started_at', 'duration')", [SyncLog.meeting]) }
        try a.database.write { try $0.execute("DELETE FROM sync_versions WHERE record_type = ? AND field IN ('recorder', 'started_at', 'duration')", [SyncLog.meeting]) }

        a.log.catchUpMeetings(a.root)
        let fields = try changes(a.database).filter { $0.recordType == SyncLog.meeting }.map(\.field)
        XCTAssertTrue(fields.contains("recorder") && fields.contains("started_at"))
        XCTAssertEqual(a.log.meetingRecorders().values.first, a.node)
    }

    func testTheLengthOfAMeetingWithNoAudioComesFromItsTranscript() async {
        XCTAssertEqual(MeetingDuration.fromTranscript(Self.transcript), 100)
        XCTAssertNil(MeetingDuration.fromTranscript("no header\n"))
    }

    // MARK: #1360, a null never removes saved text

    func testANullTranscriptAndSummaryKeepTheSavedTextButANullTitleClearsTheTitle() async throws {
        let a = try mac("a", file: true)
        let other = try mac("b")
        let phone = phone()
        MeetingStore.database = a.database
        let store = CachedMeetingStore(database: phone)
        store.save(phoneMeeting(title: "Planning"))
        let ref = try XCTUnwrap(store.meetings().first?.ref)
        try sync(phone, to: a)
        let folder = try XCTUnwrap(folders(a).first)
        try MeetingStore.writeTranscript("# Meeting\nSaved transcript.\n", in: folder)
        try MeetingStore.writeSummary("Saved summary.", in: folder)
        XCTAssertEqual(MeetingSuggestions.title(in: folder), "Planning")

        try other.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [
                ("transcript", nil), ("summary", nil), ("title", nil)]), agent: nil)
        }
        try sync(other, to: a)

        let row = try XCTUnwrap(MeetingStore.row(id: folder.lastPathComponent))
        XCTAssertEqual(row.transcript, "# Meeting\nSaved transcript.\n")
        XCTAssertEqual(row.summary, "Saved summary.")
        XCTAssertNil(MeetingSuggestions.title(in: folder), "a null title still clears the title")
    }

    // MARK: #1363 and #1362, meeting texts in the database

    /// A meeting of `mac` whose texts live in its `meetings` table, logged once. `MeetingStore.database` is set to the Mac's database.
    @discardableResult
    private func recordInDatabase(on mac: Mac, name: String = "2026-12-01-1030") throws -> URL {
        MeetingStore.database = mac.database
        let folder = mac.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try MeetingStore.writeTranscript(Self.transcript, in: folder)
        try MeetingStore.writeSummary("- Ship on Friday.\n", in: folder)
        mac.log.meeting(folder)
        return folder
    }

    private func notesChanges(_ mac: Mac) throws -> [Change] {
        try changes(mac.database).filter { $0.recordType == SyncLog.meeting && $0.field == MeetingNotes.field }
    }

    func testNotesTypedInADatabaseMeetingAreLoggedAndReachTheOtherDevice() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let folder = try recordInDatabase(on: a)
        XCTAssertEqual(try notesChanges(a), [])

        try MeetingNotes.save("[10:31:00] Ask about Friday\n", in: folder)
        a.log.logUnloggedNotes(folder)

        let logged = try notesChanges(a)
        XCTAssertEqual(logged.map(\.value), [SyncLog.json("[10:31:00] Ask about Friday\n")])
        XCTAssertEqual(logged.map(\.nodeID), [a.node])
        let batch = try changes(a.database)
        try b.database.write { try SyncLog.apply($0, batch) }
        let merged = try XCTUnwrap(b.log.merged(SyncLog.meeting, try ref(folder)))
        XCTAssertEqual(merged.value(MeetingNotes.field) as? String, "[10:31:00] Ask about Friday\n")
    }

    func testNotesThatArrivedFromAnotherDeviceAreNotLoggedAsThisMacsButALaterEditIs() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let folder = try recordInDatabase(on: a)
        let meetingRef = try ref(folder)
        try b.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: meetingRef, fields: [(MeetingNotes.field, "From the phone\n")]), agent: nil)
        }
        try sync(b, to: a)
        XCTAssertEqual(MeetingStore.readNotes(folder), "From the phone\n")

        a.log.logUnloggedNotes(folder)
        a.log.catchUpMeetings(a.root)
        XCTAssertEqual(try notesChanges(a).filter { $0.nodeID == a.node }, [], "the notes of another device are not this Mac's change")

        try MeetingNotes.save("From the phone\nAnd a line here\n", in: folder)
        a.log.logUnloggedNotes(folder)
        XCTAssertEqual(try notesChanges(a).filter { $0.nodeID == a.node }.map(\.value), [SyncLog.json("From the phone\nAnd a line here\n")])
    }

    func testNotesInAFileAreLoggedWhenThereIsNoDatabase() async throws {
        let a = try mac("a")
        MeetingStore.database = nil
        let folder = try record(on: a)
        try MeetingNotes.save("A file note\n", in: folder)
        a.log.logUnloggedNotes(folder)
        XCTAssertEqual(try notesChanges(a).map(\.value), [SyncLog.json("A file note\n")])
    }

    func testMovingTheTextsOfASyncedMeetingIntoTheDatabaseLogsNoDeleteAndKeepsTheFolder() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let phone = phone()
        MeetingStore.database = nil
        CachedMeetingStore(database: phone).save(phoneMeeting(title: "Planning"))
        try sync(phone, to: a)
        let folder = try XCTUnwrap(folders(a).first)
        let meetingRef = try ref(folder)
        a.log.catchUpMeetings(a.root)
        try sync(a, to: b)
        XCTAssertEqual(folders(b).count, 1)

        let report = StorageMigration.run(root: a.root.deletingLastPathComponent(), appSupport: nil, defaults: nil, database: a.database,
                                          chatState: ChatStateStore(database: a.database), writingStyle: WritingStyleStore(database: a.database))
        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.migratedMeetings, 1)
        MeetingStore.database = a.database
        a.log.catchUpMeetings(a.root)

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the emptied folder stays")
        XCTAssertEqual(try changes(a.database).filter { $0.recordType == SyncLog.meeting && $0.recordID == meetingRef && $0.op == .delete }, [])
        try sync(a, to: b)
        XCTAssertEqual(b.log.merged(SyncLog.meeting, meetingRef)?.deleted, false)
        XCTAssertEqual(folders(b).count, 1)
    }

    /// What `MeetingDisk.delete` does, without the real Trash: the row, then the folder, under the removal lock, then the delete in the log.
    private func deleteHere(_ mac: Mac, _ folder: URL) throws {
        mac.log.removing {
            MeetingStore.delete(id: folder.lastPathComponent)
            try? FileManager.default.removeItem(at: folder)
        }
        mac.log.removed(folder)
    }

    private func deletes(_ mac: Mac, _ ref: String) throws -> [Change] {
        try changes(mac.database).filter { $0.recordType == SyncLog.meeting && $0.recordID == ref && $0.op == .delete }
    }

    func testAMeetingDeletedOnThisMacIsLoggedAndTheOtherMacDropsIt() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let folder = try recordInDatabase(on: a)
        let meetingRef = try ref(folder)
        MeetingStore.database = nil
        try sync(a, to: b)
        XCTAssertEqual(folders(b).count, 1)
        MeetingStore.database = a.database

        try deleteHere(a, folder)
        a.log.catchUpMeetings(a.root)

        XCTAssertEqual(try deletes(a, meetingRef).map(\.nodeID), [a.node])
        XCTAssertNil(MeetingStore.row(id: folder.lastPathComponent))
        MeetingStore.database = nil
        try sync(a, to: b)
        XCTAssertEqual(folders(b), [], "the other Mac drops the meeting")
    }

    func testADeleteFromAnotherMacRemovesTheFolderAndTheRowOnADatabaseMac() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let folder = try recordInDatabase(on: a)
        let meetingRef = try ref(folder)
        try b.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: meetingRef, fields: [("title", "Planning")]), agent: nil)
            try SyncLog.logDelete($0, SyncLog.meeting, meetingRef, agent: nil, now: Date().addingTimeInterval(60))
        }
        try sync(b, to: a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertNil(MeetingStore.row(id: folder.lastPathComponent), "the meeting is no longer listed")

        // The folder was already gone, as after the migration of an earlier version: the row still goes.
        let second = try recordInDatabase(on: a, name: "2026-12-02-0900")
        let secondRef = try ref(second)
        try FileManager.default.removeItem(at: second)
        try b.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: secondRef, fields: [("title", "Later")]), agent: nil)
            try SyncLog.logDelete($0, SyncLog.meeting, secondRef, agent: nil, now: Date().addingTimeInterval(60))
        }
        try sync(b, to: a)
        XCTAssertNil(MeetingStore.row(id: second.lastPathComponent))
    }

    /// The state the bug left: a meeting with a row, no folder, and this Mac's tombstone.
    private func droppedMeeting(on a: Mac, recorder: String? = nil) throws -> (folder: URL, oldRef: String) {
        let folder = try recordInDatabase(on: a)
        try MeetingStore.setTitle("Friday release", in: folder)
        try MeetingNotes.save("A note\n", in: folder)
        a.log.meeting(folder)
        let oldRef = try ref(folder)
        try FileManager.default.removeItem(at: folder)
        try a.database.write { try SyncLog.logDelete($0, SyncLog.meeting, oldRef, agent: .default) }
        XCTAssertNotNil(MeetingStore.row(id: folder.lastPathComponent))
        return (folder, oldRef)
    }

    func testAMeetingDroppedByAnEarlierVersionGetsANewRefAndComesBackOnTheOtherMac() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let (folder, oldRef) = try droppedMeeting(on: a)
        let old = try XCTUnwrap(a.log.merged(SyncLog.meeting, oldRef))

        a.log.catchUpMeetings(a.root)

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        let newRef = try ref(folder)
        XCTAssertNotEqual(newRef, oldRef)
        let merged = try XCTUnwrap(a.log.merged(SyncLog.meeting, newRef))
        XCTAssertFalse(merged.deleted)
        XCTAssertEqual(merged.value("recorder") as? String, old.value("recorder") as? String)
        XCTAssertEqual(merged.value("started_at") as? NSNumber, old.value("started_at") as? NSNumber)
        XCTAssertEqual(merged.value("processed_by") as? String, old.value("processed_by") as? String)
        XCTAssertEqual(merged.value("title") as? String, "Friday release")
        XCTAssertEqual(merged.value("transcript") as? String, Self.transcript)
        XCTAssertEqual(merged.value("summary") as? String, "- Ship on Friday.\n")
        XCTAssertEqual(merged.value(MeetingNotes.field) as? String, "A note\n")

        let before = try changes(a.database).count
        a.log.catchUpMeetings(a.root)
        XCTAssertEqual(try changes(a.database).count, before, "a second catch-up logs nothing")

        let batch = try changes(a.database)
        try b.database.write { try SyncLog.apply($0, batch) }
        XCTAssertEqual(b.log.merged(SyncLog.meeting, newRef)?.value("title") as? String, "Friday release")
        XCTAssertEqual(b.log.merged(SyncLog.meeting, newRef)?.deleted, false)
    }

    func testAMeetingAnotherMacDeletedKeepsItsRowAndGetsNoFolderAndNothingIsLogged() async throws {
        let a = try mac("a", file: true)
        let b = try mac("b")
        let folder = try recordInDatabase(on: a)
        let meetingRef = try ref(folder)
        try FileManager.default.removeItem(at: folder)
        try b.database.write {
            try SyncLog.log($0, SyncLog.Snapshot(type: SyncLog.meeting, id: meetingRef, fields: [("title", "Planning")]), agent: nil)
            try SyncLog.logDelete($0, SyncLog.meeting, meetingRef, agent: nil, now: Date().addingTimeInterval(60))
        }
        let batch = try changes(b.database)
        try a.database.write { try SyncLog.apply($0, batch) }
        let before = try changes(a.database).map(\.id)

        a.log.catchUpMeetings(a.root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try changes(a.database).filter { !before.contains($0.id) }, [])
        XCTAssertNotNil(MeetingStore.row(id: folder.lastPathComponent), "the row stays")
    }

    func testAMeetingDeletedOnThisMacDoesNotComeBack() async throws {
        let a = try mac("a", file: true)
        let folder = try recordInDatabase(on: a)
        try deleteHere(a, folder)
        let before = try changes(a.database).count
        a.log.catchUpMeetings(a.root)
        a.log.catchUpMeetings(a.root)
        XCTAssertEqual(folders(a), [])
        XCTAssertEqual(try changes(a.database).count, before)
    }
}
