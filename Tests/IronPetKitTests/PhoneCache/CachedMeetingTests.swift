import XCTest
@testable import IronPetKit

/// What the phone keeps of its meetings: the audio limit, and the meetings other devices record, rename and delete.
final class CachedMeetingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("meetings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    /// #765: the phone deletes the compressed audio of a meeting older than the Keep recordings limit and keeps the meeting.
    func testThePhoneDeletesAudioOlderThanTheLimitAndKeepsTheMeeting() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        let audio = PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: database)
        let now = Date()
        func save(_ id: String, daysAgo: Double) throws -> String {
            store.save(CachedMeeting(id: id, startedAt: now.addingTimeInterval(-daysAgo * 86400), duration: 60,
                                    lines: [.init(start: 1, speakerID: 0, speaker: "Me", text: "Hello.")], speakers: []))
            let ref = try XCTUnwrap(store.ref(id: id))
            try FileManager.default.createDirectory(at: audio.url(ref: ref).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("m4a".utf8).write(to: audio.url(ref: ref))
            return ref
        }
        let old = try save("old", daysAgo: 31), fresh = try save("fresh", daysAgo: 2)

        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .forever, now: now), [], "Forever deletes nothing")
        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .month, now: now), [old])
        XCTAssertFalse(audio.hasAudio(ref: old))
        XCTAssertTrue(audio.wasRemoved(ref: old), "the meeting can say its recording was removed")
        XCTAssertTrue(audio.hasAudio(ref: fresh))
        XCTAssertFalse(audio.wasRemoved(ref: fresh))
        XCTAssertEqual(store.meetings().count, 2, "both meetings stay")
        XCTAssertTrue(audio.offered().map(\.ref) == [] || !audio.offered().map(\.ref).contains(old), "removed audio is not offered")

        audio.remove(ref: old)
        XCTAssertFalse(audio.wasRemoved(ref: old), "deleting the meeting clears the note")
    }

    func testThePhoneKeepsThirtyDaysUntilAChoiceIsMadeAndTheChoiceSurvivesAReopen() throws {
        let database = PhoneCacheDatabase(directory: directory)
        XCTAssertEqual(database.keepRecordings, .month)
        database.keepRecordings = .week
        XCTAssertEqual(PhoneCacheDatabase(directory: directory).keepRecordings, .week)
    }

    // MARK: Meetings from other devices (#762)

    private func otherDevice() throws -> (database: PhoneCacheDatabase, store: CachedMeetingStore) {
        let folder = directory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = PhoneCacheDatabase(directory: folder)
        return (database, CachedMeetingStore(database: database))
    }

    /// S4: a meeting that arrives by sync is stored as the server's text, and the phone makes no transcript for it.
    func testAMeetingFromAnotherDeviceIsStoredWithItsTranscriptAndSummary() throws {
        let (sender, senderStore) = try otherDevice()
        senderStore.save(CachedMeeting(id: "rec-9", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 90,
                                      lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Ship on Friday.")], speakers: [], summary: "Ship Friday."))
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)

        XCTAssertGreaterThan(try database.apply(try sender.changes()), 0)

        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.recorder, sender.nodeID)
        XCTAssertEqual(meeting.summary, "Ship Friday.")
        XCTAssertEqual(meeting.transcript, senderStore.meetings().first?.transcript)
        XCTAssertTrue(meeting.lines.isEmpty && meeting.speakers.isEmpty, "stored as text, with no lines to label")
        XCTAssertFalse(meeting.isWaiting)
    }

    /// Meetings sync both ways without echo: the phone's own meeting keeps its lines when another device renames it, and a delete on
    /// another device removes it.
    func testAnotherDeviceRenamesAndDeletesAMeetingThePhoneRecorded() throws {
        let (other, otherStore) = try otherDevice()
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        store.save(CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Hello.")], speakers: []))
        let own = try XCTUnwrap(store.meetings().first)
        try other.apply(try database.changes())
        XCTAssertEqual(otherStore.meetings().first?.id, own.ref, "another device keys it by the shared ref")

        otherStore.rename(id: try XCTUnwrap(own.ref), title: "Friday release")
        try database.apply(try other.changes())
        let renamed = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(renamed.title, "Friday release")
        XCTAssertEqual(renamed.lines.map(\.text), ["Hello."], "its own lines stay")
        XCTAssertEqual(renamed.recorder, database.nodeID)
        XCTAssertEqual(try database.changes().filter { $0.nodeID == database.nodeID && $0.field == "title" }.count, 1, "the title is not logged back")

        otherStore.delete(id: try XCTUnwrap(own.ref))
        try database.apply(try other.changes())
        XCTAssertEqual(store.meetings(), [])
    }

    func testRenamingAMeetingOnThePhoneLogsOnlyTheTitle() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let store = CachedMeetingStore(database: database)
        store.save(CachedMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Hello.")], speakers: []))
        let before = try database.changes().count
        store.rename(id: "rec-1", title: "  Planning  ")
        XCTAssertEqual(store.meetings().first?.title, "Planning")
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["title"])
        store.rename(id: "rec-1", title: "  ")
        XCTAssertNil(store.meetings().first?.title, "a blank title clears it")
    }
}

final class CachedChatStoreTests: XCTestCase {
    func testAConversationIsStillThereAfterTheStoreIsOpenedAgain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let conversation = StoredConversation(messages: [.init(role: .user, text: "What is on today?"), .init(role: .tool, text: "Reading the calendar"),
                                                         .init(role: .assistant, text: "A dentist visit at nine.")])
        CachedChatStore(database: PhoneCacheDatabase(directory: url)).save(conversation)
        let reopened = try XCTUnwrap(CachedChatStore(database: PhoneCacheDatabase(directory: url)).current())
        XCTAssertEqual(reopened.messages, conversation.messages)
        XCTAssertEqual(reopened.title, "What is on today?")
    }

    func testANewConversationKeepsTheOldOneAndAnEmptyOneIsNotSaved() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CachedChatStore(database: PhoneCacheDatabase(directory: url))
        let old = StoredConversation(messages: [.init(role: .user, text: "one")])
        store.save(old)
        store.save(StoredConversation(messages: []))
        store.save(StoredConversation(messages: [.init(role: .user, text: "two")]))
        XCTAssertEqual(store.conversations().count, 2)
        XCTAssertEqual(store.current()?.title, "two")
        store.delete(id: old.id)
        XCTAssertEqual(store.conversations().map(\.title), ["two"])
    }
}
