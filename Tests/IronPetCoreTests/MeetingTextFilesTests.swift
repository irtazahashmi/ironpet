import XCTest
import IronPetKit
@testable import IronPetCore

final class MeetingTextFilesTests: XCTestCase {
    private var root: URL!
    private var previousDatabase: Database?

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-textfiles-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        previousDatabase = MeetingStore.database
    }

    override func tearDown() {
        MeetingStore.database = previousDatabase
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private var attachments: URL { root.appendingPathComponent("attachments") }

    private func meetingFolder() throws -> URL {
        let folder = root.appendingPathComponent("meetings/2026-12-22-1000")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testWithoutADatabaseTheFolderFilesComeBackAsTheyAre() throws {
        MeetingStore.database = nil
        let folder = try meetingFolder()
        try "T".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try "S".write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)

        let files = MeetingTextFiles.files(for: folder, kinds: [.transcript, .summary], into: attachments)

        XCTAssertEqual(files, [folder.appendingPathComponent("transcript.md"), folder.appendingPathComponent("summary.md")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachments.path))
    }

    func testWithoutADatabaseAMissingFileGivesNone() throws {
        MeetingStore.database = nil
        let folder = try meetingFolder()
        try "T".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)

        XCTAssertEqual(MeetingTextFiles.files(for: folder, kinds: [.transcript, .summary], into: attachments).map(\.lastPathComponent), ["transcript.md"])
        XCTAssertEqual(MeetingTextFiles.files(for: folder, kinds: [.summary], into: attachments), [])
    }

    func testDatabaseTextsAreCopiedIntoOneFolderAndTheMeetingFolderStaysEmpty() throws {
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
        let folder = try meetingFolder()
        try MeetingStore.writeTranscript("Transcript text", in: folder)
        try MeetingStore.writeSummary("Summary text", in: folder)

        let files = MeetingTextFiles.files(for: folder, kinds: [.transcript, .summary], into: attachments)

        XCTAssertEqual(files.map(\.lastPathComponent), ["transcript.md", "summary.md"])
        XCTAssertEqual(Set(files.map { $0.deletingLastPathComponent() }).count, 1)
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), "Transcript text")
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "Summary text")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testDatabaseMeetingWithNoTextGivesNoFilesAndWritesNothing() throws {
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
        let folder = try meetingFolder()

        XCTAssertEqual(MeetingTextFiles.files(for: folder, kinds: [.transcript, .summary], into: attachments), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: attachments.path))
    }

    func testOnlyTheTextsThatExistAreCopied() throws {
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
        let folder = try meetingFolder()
        try MeetingStore.writeTranscript("Transcript text", in: folder)

        let files = MeetingTextFiles.files(for: folder, kinds: [.transcript, .summary], into: attachments)

        XCTAssertEqual(files.map(\.lastPathComponent), ["transcript.md"])
    }

    func testARowWithNoTextFallsBackToALegacyFileInTheFolder() throws {
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
        let folder = try meetingFolder()
        try "Legacy transcript".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)

        let files = MeetingTextFiles.files(for: folder, kinds: [.transcript], into: attachments)

        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), "Legacy transcript")
        XCTAssertNotEqual(files[0].deletingLastPathComponent(), folder)
    }
}
