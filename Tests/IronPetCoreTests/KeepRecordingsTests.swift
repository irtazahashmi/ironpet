import XCTest
import IronPetKit
@testable import IronPetCore

/// Sync step 7d (#765): each device deletes the audio of meetings older than the Keep recordings limit and keeps the meeting.
@MainActor
final class KeepRecordingsTests: XCTestCase {
    private var root: URL!
    private let now = Date()
    private let oldRef = "meeting_aaaaaaaaaaaa", freshRef = "meeting_bbbbbbbbbbbb", waitingRef = "meeting_cccccccccccc"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("keep-recordings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A meeting folder that started `days` ago, with WAV chunks, the compressed file, and a transcript and summary when `processed`.
    @discardableResult
    private func meeting(_ ref: String, daysAgo days: Double, processed: Bool = true, compressed: Bool = true) throws -> URL {
        let started = now.addingTimeInterval(-days * 86400)
        let name = MeetingTranscript.folderName(started)
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\(ref)\n".write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
        for track in ["mic", "them"] { try WAV.encode([Int16](repeating: 400, count: 1600)).write(to: folder.appendingPathComponent("\(track)-001.wav")) }
        if compressed { try Data("m4a".utf8).write(to: folder.appendingPathComponent("audio.m4a")) }
        if processed {
            try "# Meeting\n\nMe: hello".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
            try "# Summary\n\nHello.".write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        return folder
    }

    private func has(_ folder: URL, _ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }

    func testTheAudioOfAMeetingOlderThanTheLimitGoesAndTheMeetingStays() async throws {
        let old = try meeting(oldRef, daysAgo: 31)
        let fresh = try meeting(freshRef, daysAgo: 5)
        let audio = MacMeetingAudio(root: root, log: nil)
        let removed = MeetingAudioCleanup.run(audio, keep: .month, now: now)
        XCTAssertEqual(removed, [oldRef])
        for name in ["audio.m4a", "mic-001.wav", "them-001.wav"] { XCTAssertFalse(has(old, name), "\(name) is deleted") }
        XCTAssertTrue(has(old, "transcript.md") && has(old, "summary.md"), "the transcript and summary stay")
        XCTAssertTrue(has(old, MacMeetingAudio.removedName))
        XCTAssertTrue(has(fresh, "audio.m4a") && has(fresh, "mic-001.wav"), "a meeting inside the limit keeps its audio")
        let record = try XCTUnwrap(MeetingLibrary.record(old))
        XCTAssertTrue(record.audioRemoved && !record.hasAudio && !record.hasCompressedAudio, "the meeting says its recording was removed")
        XCTAssertFalse(try XCTUnwrap(MeetingLibrary.record(fresh)).audioRemoved)
        XCTAssertTrue(audio.offered().map(\.ref) == [freshRef], "removed audio is no longer offered to other devices")
    }

    func testForeverDeletesNothing() async throws {
        let old = try meeting(oldRef, daysAgo: 400)
        XCTAssertEqual(MeetingAudioCleanup.run(MacMeetingAudio(root: root, log: nil), keep: .forever, now: now), [])
        XCTAssertTrue(has(old, "audio.m4a") && has(old, "mic-001.wav"))
    }

    func testEachChoiceUsesItsOwnAge() async throws {
        let folder = try meeting(oldRef, daysAgo: 40)
        let audio = MacMeetingAudio(root: root, log: nil)
        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .quarter, now: now), [], "40 days is inside 90")
        XCTAssertTrue(has(folder, "audio.m4a"))
        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .week, now: now), [oldRef], "40 days is outside 7")
    }

    func testAMeetingThatIsNotProcessedYetKeepsItsAudioWhateverItsAge() async throws {
        let folder = try meeting(oldRef, daysAgo: 200, processed: false)
        XCTAssertEqual(MeetingAudioCleanup.run(MacMeetingAudio(root: root, log: nil), keep: .week, now: now), [])
        XCTAssertTrue(has(folder, "mic-001.wav") && has(folder, "audio.m4a"), "the chunks are what the transcript is made from")
    }

    func testMeetingsRecordedBeforeTheSettingExistedAreCleanedToo() async throws {
        // No `audio.removed`, no setting in any log: only the age counts.
        let folder = try meeting(oldRef, daysAgo: 120, compressed: false)
        XCTAssertFalse(has(folder, MacMeetingAudio.removedName))
        XCTAssertEqual(MeetingAudioCleanup.run(MacMeetingAudio(root: root, log: nil), keep: KeepRecordings.default, now: now), [oldRef])
        XCTAssertFalse(has(folder, "mic-001.wav"))
    }

    func testTheMeetingBeingRecordedIsLeftAlone() async throws {
        let folder = try meeting(oldRef, daysAgo: 60)
        let audio = MacMeetingAudio(root: root, log: nil)
        audio.activeFolder = folder
        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .week, now: now), [])
    }

    func testAMeetingWhoseAudioReturnsIsNoLongerMarkedRemoved() async throws {
        let folder = try meeting(oldRef, daysAgo: 31)
        MeetingAudioCleanup.run(MacMeetingAudio(root: root, log: nil), keep: .month, now: now)
        try Data("m4a".utf8).write(to: folder.appendingPathComponent("audio.m4a"))
        XCTAssertFalse(try XCTUnwrap(MeetingLibrary.record(folder)).audioRemoved)
    }

    // MARK: The setting

    func testTheDefaultIs30DaysAndTheChoicesAreTheFourTheSettingNames() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        XCTAssertEqual(KeepRecordings.current(in: database), .month)
        XCTAssertEqual(KeepRecordings.allCases.map(\.label), ["7 days", "30 days", "90 days", "Forever"])
        XCTAssertNil(KeepRecordings.forever.maxAge)
        XCTAssertEqual(KeepRecordings.week.maxAge, 7 * 86400)
    }

    func testTheChoiceIsLoggedOnceAndReadBack() async throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        KeepRecordings.set(.quarter, in: database)
        KeepRecordings.set(.quarter, in: database)
        XCTAssertEqual(KeepRecordings.current(in: database), .quarter)
        let logged = try database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.settings }
        XCTAssertEqual(logged.count, 1, "the same choice is not logged twice")
        KeepRecordings.set(.forever, in: database)
        XCTAssertEqual(KeepRecordings.current(in: database), .forever)
    }
}
