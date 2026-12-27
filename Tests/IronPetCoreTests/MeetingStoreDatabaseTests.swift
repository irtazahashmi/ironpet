import XCTest
import IronPetKit
@testable import IronPetCore

/// Verifies `MeetingStore` + `MeetingLibrary` + `SpeakerRename` + `MeetingNotes` + `MeetingSuggestions`
/// when backed by `meetings` in `ironpet.db` (#1148 PR 4).
final class MeetingStoreDatabaseTests: XCTestCase {
    private var root: URL!
    private var meetingsDir: URL!
    private var db: Database!
    private var previousDB: Database?

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-meeting-db-\(UUID().uuidString)")
        meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        try? FileManager.default.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        db = Database.open(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        previousDB = MeetingStore.database
        MeetingStore.database = db
    }

    override func tearDown() {
        MeetingStore.database = previousDB
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    @MainActor
    func testWriteReadRenameNotesSuggestionsAndLibraryWorkInDatabaseWithoutTextFiles() async throws {
        let id = "2026-12-22-1000"
        let folder = meetingsDir.appendingPathComponent(id, isDirectory: true)
        let transcript = "# Meeting 2026-12-22 10:00 (Room)\n\n[10:00:05] Speaker 1: Hello team.\n[10:00:12] Speaker 2: Welcome!\n"
        let summary = "## Summary\nSpeaker 1 greeted everyone.\n"

        try MeetingStore.writeTranscript(transcript, in: folder, isRoom: true)
        try MeetingStore.writeSummary(summary, in: folder)
        try MeetingSuggestions.setTitle("Weekly Sync", in: folder)
        XCTAssertTrue(try MeetingNotes.save("Action: follow up with Speaker 1", in: folder))
        MeetingSuggestions(title: "Old Proposal", speakers: ["Speaker 1": "Alice"]).save(to: folder)

        // Zero text/JSON files written to disk
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        XCTAssertEqual(MeetingStore.readTranscript(folder), transcript)
        XCTAssertEqual(MeetingStore.readSummary(folder), summary)
        XCTAssertEqual(MeetingSuggestions.title(in: folder), "Weekly Sync")
        XCTAssertEqual(MeetingNotes.read(folder), "Action: follow up with Speaker 1")
        XCTAssertEqual(MeetingSuggestions.load(folder).speakers["Speaker 1"], "Alice")

        // Library lists DB-backed meeting even when no folder exists on disk
        let library = MeetingLibrary(root: meetingsDir)
        await library.reloaded()
        XCTAssertEqual(library.meetings.count, 1)
        XCTAssertEqual(library.meetings.first?.id, id)
        XCTAssertEqual(library.meetings.first?.title, "Weekly Sync")
        XCTAssertEqual(library.meetings.first?.hasTranscript, true)
        XCTAssertEqual(library.meetings.first?.hasSummary, true)
        XCTAssertEqual(library.meetings.first?.isRoom, true)

        // Speaker rename updates transcript labels and summary names in DB
        let outcome = await library.renameSpeaker(from: "Speaker 1", to: "Alice")
        XCTAssertEqual(outcome.meetings, 1)
        XCTAssertEqual(outcome.failed, 0)
        XCTAssertTrue(MeetingStore.readTranscript(folder)?.contains("[10:00:05] Alice: Hello team.") ?? false)
        XCTAssertTrue(MeetingStore.readSummary(folder)?.contains("Alice greeted everyone.") ?? false)

        // Delete removes row from DB
        try await library.delete(id)
        XCTAssertNil(MeetingStore.row(id: id, in: db))
        XCTAssertTrue(library.meetings.isEmpty)
    }
}
