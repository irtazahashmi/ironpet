import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// The meeting list loads in the background, and the desktop app's poll of `GET /v1/meetings/details` answers from it.
@MainActor
final class MeetingOffMainTests: XCTestCase {
    private var root: URL!
    private var database: Database!
    private var previous: Database?

    override func setUp() async throws {
        TestMemory.isolate()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-meeting-offmain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = APITestSupport.memoryDatabase()
        previous = MeetingStore.database
        MeetingStore.database = database
    }

    override func tearDown() async throws {
        await BackgroundIO.waitForAll()
        MeetingStore.database = previous
        try? FileManager.default.removeItem(at: root)
    }

    private static func id(_ i: Int) -> String { String(format: "2026-12-%02d-1000", i + 1) }

    /// 30 meetings with long transcripts. Every third one is a room meeting with a proposed title and speaker name.
    private func seed(_ count: Int = 30) throws {
        for i in 0..<count {
            let folder = root.appendingPathComponent(Self.id(i))
            let room = i % 3 == 0
            let lines = (0..<400).map { "[10:\(String(format: "%02d", $0 % 60)):00] Speaker \($0 % 2 + 1): line \($0) of meeting \(i), about the plan." }
            let transcript = (room ? "# Meeting (Room)\n\n" : "# Meeting\n\n") + lines.joined(separator: "\n")
            try MeetingStore.writeTranscript(transcript, in: folder, isRoom: room)
            try MeetingStore.writeSummary("# Meeting \(i)\n\nThe group talked about plan \(i).\n\n- Item one", in: folder)
            if room { MeetingSuggestions(title: "Plan \(i)", speakers: ["Speaker 1": "Ana"]).save(to: folder) }
        }
    }

    private func library() -> MeetingLibrary { MeetingLibrary(root: root) }

    private func host(_ library: MeetingLibrary) -> RemoteDesktopHost {
        RemoteDesktopHost(api: APITestSupport.makeAPI(meetingLibrary: library), desktop: true, sameMachine: true)
    }

    // S1
    func testReloadOfThirtyMeetingsDoesNoDatabaseCallOnTheMainThread() async throws {
        try seed()
        let library = library()
        let calls = await MainThreadIOProbe.record {
            await library.reloaded()
            library.reload()
            await library.reloaded()
        }
        XCTAssertEqual(calls.map(\.description), [], "no database call on the main thread")
        XCTAssertEqual(library.meetings.count, 30)
        XCTAssertEqual(library.meetings.first?.id, Self.id(29), "newest first")
        XCTAssertEqual(library.meetings.last?.preview, "The group talked about plan 0.", "the preview is the first line of the summary")
        XCTAssertTrue(library.meetings.allSatisfy { $0.hasSummary && $0.hasTranscript })
        XCTAssertEqual(library.suggestions(for: Self.id(0)).title, "Plan 0")
        XCTAssertTrue(library.suggestions(for: Self.id(1)).isEmpty)
    }

    func testTheListQueryDoesNotCopyTheTexts() throws {
        try seed(3)
        let rows = MeetingStore.listRows()
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { ($0.head ?? "").count <= MeetingStore.previewLength })
        XCTAssertEqual(rows.last?.head, "# Meeting 0\n\nThe group talked about plan 0.\n\n- Item one")
        XCTAssertTrue(rows.allSatisfy { $0.hasSummary && $0.hasTranscript })
    }

    // S2
    func testThePollAnswersFromTheListWithNoDatabaseCallAndNoReload() async throws {
        try seed()
        let library = library()
        let api = APITestSupport.makeAPI(meetingLibrary: library)
        api.meetings.settingsDatabase = database
        api.meetings.records = RecordRefs(database: database)
        let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: true)
        await library.loaded()
        let calls = await MainThreadIOProbe.record {
            for _ in 0..<5 { _ = try? await host.meetingDetails() }
        }
        XCTAssertEqual(calls.map(\.description), [], "no database call on the main thread")
        let reply = try await host.meetingDetails()
        let rows = try XCTUnwrap(reply["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 30)
        XCTAssertTrue(rows.allSatisfy { ($0["ref"] as? String)?.hasPrefix("meeting_") == true }, "every meeting has its public id from the load")

        // A change in the database shows after the next load, not by a request.
        try MeetingStore.writeSummary("# New\n\nChanged by hand.", in: root.appendingPathComponent(Self.id(29)))
        let again = try await host.meetingDetails()
        XCTAssertEqual((again["meetings"] as? [[String: Any]])?.first?["preview"] as? String, "The group talked about plan 29.", "a request does not reload")
        await library.reloaded()
        let after = try await host.meetingDetails()
        XCTAssertEqual((after["meetings"] as? [[String: Any]])?.first?["preview"] as? String, "Changed by hand.")
    }

    // S2
    func testTheReplyHasTheSameShapeAndValuesAsBefore() async throws {
        try seed(4)
        let library = library()
        let reply = try await host(library).meetingDetails()
        let rows = try XCTUnwrap(reply["meetings"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["id"] as? String }, [Self.id(3), Self.id(2), Self.id(1), Self.id(0)])
        let room = try XCTUnwrap(rows.last)
        let folder = root.appendingPathComponent(Self.id(0))
        let formatter = ISO8601DateFormatter()
        let expectedDate = formatter.string(from: try XCTUnwrap(MeetingStore.row(id: Self.id(0))).date)
        let expected: [String: Any] = [
            "id": Self.id(0), "date": expectedDate, "preview": "The group talked about plan 0.", "room": true, "active": false,
            "has_summary": true, "has_transcript": true, "folder": folder.path, "can_ask": false, "can_delete": true,
            "audio": ["state": "none"], "suggestions": ["speakers": ["Speaker 1": "Ana"], "title": "Plan 0"],
        ]
        var actual = room
        actual["regenerate_blocked"] = nil
        actual["summary_blocked"] = nil
        XCTAssertEqual(NSDictionary(dictionary: actual), NSDictionary(dictionary: expected))
        XCTAssertNil(rows[1]["suggestions"], "a meeting with no room has none")
        XCTAssertEqual(reply["errors"] as? [String: String], [:])
        XCTAssertNotNil(reply["import_extensions"])
        XCTAssertNotNil(reply["import"] as? [String: Any])
    }

    // S3
    func testTheListIsLoadingNotEmptyBeforeTheFirstLoad() async throws {
        try seed(5)
        let library = library()
        let api = APITestSupport.makeAPI(meetingLibrary: library)
        XCTAssertTrue(api.meetings.isLoading)
        XCTAssertFalse(library.isLoaded)
        XCTAssertTrue(api.meetings.meetings.isEmpty, "nothing read yet")
        // A request that arrives first waits for the load and does not answer an empty list.
        let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: true)
        let reply = try await host.meetingDetails()
        XCTAssertEqual((reply["meetings"] as? [[String: Any]])?.count, 5)
        XCTAssertFalse(api.meetings.isLoading)
    }

    // S4
    func testARenameATitleAndADeleteInQuickSuccessionLeaveTheLastOne() async throws {
        try seed(3)
        let library = library()
        await library.reloaded()
        let id = Self.id(0)
        let folder = root.appendingPathComponent(id)
        async let renamed = library.renameSpeaker(from: "Speaker 2", to: "Bo")
        try library.acceptTitle(id, title: "First")
        try library.acceptTitle(id, title: "Second")
        _ = await renamed
        XCTAssertEqual(library.meetings.first { $0.id == id }?.title, "Second")
        try await library.delete(id)
        XCTAssertFalse(library.meetings.contains { $0.id == id }, "the list drops it at once")
        await library.reloaded()
        await BackgroundIO.waitForAll()
        XCTAssertNil(MeetingStore.row(id: id), "the database has the delete, not an older title")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(library.meetings.contains { $0.id == id }, "a load after the delete does not bring it back")
        // Another test's recorder that is still open may write a meeting of today into the shared store, so only the seeded ones count.
        XCTAssertEqual(library.meetings.map(\.id).filter { $0.hasPrefix("2026-12-0") }, [Self.id(2), Self.id(1)])
    }

    // S4
    func testSeveralTitlesInQuickSuccessionLeaveTheLastInTheDatabase() async throws {
        try seed(3)
        let library = library()
        await library.reloaded()
        for title in ["A", "B", "C", "D"] { try library.acceptTitle(Self.id(1), title: title) }
        await BackgroundIO.waitForAll()
        XCTAssertEqual(MeetingStore.row(id: Self.id(1))?.title, "D")
        await library.reloaded()
        XCTAssertEqual(library.meetings.first { $0.id == Self.id(1) }?.title, "D")
    }

    // S5
    func testARenameThenQuitIsThereWhenTheLibraryOpensAgain() async throws {
        try seed(3)
        let library = library()
        await library.reloaded()
        try library.acceptTitle(Self.id(2), title: "Kept")
        let outcome = await library.renameSpeaker(from: "Speaker 2", to: "Bo")
        XCTAssertEqual(outcome.failed, 0)
        library.dismissSuggestions(Self.id(0))
        await BackgroundIO.waitForAll()

        let reopened = MeetingLibrary(root: root)
        await reopened.reloaded()
        XCTAssertEqual(reopened.meetings.first { $0.id == Self.id(2) }?.title, "Kept")
        XCTAssertTrue(reopened.suggestions(for: Self.id(0)).isEmpty)
        XCTAssertTrue(try XCTUnwrap(MeetingStore.readTranscript(root.appendingPathComponent(Self.id(1)))).contains("Bo: line 1"))
    }
}
