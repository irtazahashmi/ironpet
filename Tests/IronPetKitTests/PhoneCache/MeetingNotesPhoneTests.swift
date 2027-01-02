import XCTest
@testable import IronPetKit

/// #919: the notes of a recording on the phone.
///
/// A recording the app died in keeps its notes next to its chunks and goes out when the server answers.
final class MeetingNotesPhoneTests: XCTestCase {
    private var directory: URL!
    private let notes = "- budget is 40k\n- Ana owns the launch"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private var queue: MeetingRecordingQueue { MeetingRecordingQueue(folder: directory.appendingPathComponent("queue")) }

    /// S2 and S8: the app dies while it records. A new queue closes the recording, keeps the notes, and sends the chunk once the server answers.
    func testNotesSurviveTheAppBeingKilled() async throws {
        final class Server: MeetingRecordingTransport, @unchecked Sendable {
            private(set) var chunks: [Int] = []
            private(set) var completed: [Int] = []
            func sendRecordingChunk(id: String, index: Int, data: Data) async throws { chunks.append(index) }
            func completeRecording(id: String, count: Int, startedAt: Date) async throws { completed.append(count) }
        }
        let first = queue
        let id = try first.begin().id
        _ = try first.append(id, wav: AudioFixture.wav(seconds: 30))
        first.setNotes(id, notes)

        let relaunched = queue
        relaunched.closeInterrupted()
        XCTAssertEqual(relaunched.notes(id), notes)
        let server = Server()
        let completed = await relaunched.drain(using: server)
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(server.chunks, [0])
        XCTAssertEqual(server.completed, [1])
    }

    /// The server's endpoint needs audio and carries no notes, so a notes-only recording sent there is dropped, not sent as 0 chunks.
    func testANotesOnlyRecordingIsNotSentToTheServer() async throws {
        struct Server: MeetingRecordingTransport {
            func sendRecordingChunk(id: String, index: Int, data: Data) async throws {}
            func completeRecording(id: String, count: Int, startedAt: Date) async throws { XCTFail("sent \(count) chunks") }
        }
        let queue = queue
        let id = try queue.begin().id
        queue.setNotes(id, notes)
        queue.stop(id)
        let completed = await queue.drain(using: Server())
        XCTAssertEqual(completed, 0)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    /// S7: the notes of a saved meeting can be edited, and only they are logged.
    func testEditingTheNotesOfASavedMeetingLogsOnlyTheNotes() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        store.save(CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 30, lines: [], speakers: []))
        let before = try database.changes().count
        store.setNotes(id: "rec-1", notes)
        XCTAssertEqual(store.meetings().first?.notes, notes)
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["notes"])
        store.rename(id: "rec-1", title: "Planning")
        XCTAssertEqual(store.meetings().first?.notes, notes)
    }
}
