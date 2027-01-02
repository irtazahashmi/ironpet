import XCTest
@testable import IronPetKit

final class CachedStoresTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-stores-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testAnItemDeliveredToTheLocalInboxIsListedUntilDone() async throws {
        let remote = CachedInboxRemote(database: PhoneCacheDatabase(directory: directory))
        try await remote.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna", due: "2026-12-03"))
        let listed = try await remote.items().map(\.title)
        XCTAssertEqual(listed, ["Call Anna"])
        try await remote.markDone(id: "phone-1")
        let left = try await remote.items().count
        XCTAssertEqual(left, 0)
    }

    func testDeliveringTheSameIdTwiceAddsOneItem() async throws {
        let remote = CachedInboxRemote(database: PhoneCacheDatabase(directory: directory))
        let item = QueuedInboxItem(id: "phone-1", title: "Once")
        try await remote.deliver(item)
        try await remote.deliver(item)
        let v3 = try await remote.items().count
        XCTAssertEqual(v3, 1)
    }

    func testItemsSurviveANewStoreOnTheSameFile() async throws {
        try await CachedInboxRemote(database: PhoneCacheDatabase(directory: directory)).deliver(QueuedInboxItem(title: "Kept"))
        let v4 = try await CachedInboxRemote(database: PhoneCacheDatabase(directory: directory)).items().map(\.title)
        XCTAssertEqual(v4, ["Kept"])
    }

    func testMemoryIsWrittenSearchedAndReadOnThePhone() async throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let id = memory.write(title: "Anna", body: "Anna Berg leads the Oslo team.")
        let found = try await memory.search("who is anna")
        XCTAssertTrue(found.contains(id))
        let v5 = try await memory.page(id).contains("Oslo")
        XCTAssertTrue(v5)
        XCTAssertEqual(memory.write(title: "anna", body: "Anna now leads Bergen."), id, "the same title updates the page")
        let v6 = try await memory.page(id).contains("Bergen")
        XCTAssertTrue(v6)
    }

    func testAnUnmatchedSearchSaysSo() async throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let v7 = try await memory.search("zebra")
        XCTAssertEqual(v7, "Nothing in memory matches.")
    }

    /// S1 and S2 of #938: a fact the person forgets or pins with the Mac away changes on the phone at once, and each change waits in the
    /// sync log as the user's, so the next sync carries it to the Mac.
    func testForgettingAndPinningAFactChangeThePhoneAtOnceAndWaitInTheSyncLog() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: database)
        let id = memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        var claims = try memory.claims(of: id)
        XCTAssertEqual(claims.map(\.text), ["Leads the Oslo team.", "Likes tea."])
        XCTAssertEqual(claims.map(\.pinned), [false, false])

        let gone = claims[1].ref
        try memory.pin(claim: claims[0].ref, pinned: true)
        try memory.forget(claim: gone)
        claims = try memory.claims(of: id)
        XCTAssertEqual(claims.map(\.text), ["Leads the Oslo team."], "the forgotten fact is gone")
        XCTAssertEqual(claims.map(\.pinned), [true])
        XCTAssertEqual(try memory.pages().first?.facts, ["Leads the Oslo team."])

        let changes = try database.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.memoryClaim }
        let pin = try XCTUnwrap(changes.last { $0.field == "pinned" && $0.recordID == claims[0].ref })
        XCTAssertEqual(pin.value, "1")
        XCTAssertNil(pin.agentID, "the person made the change")
        let forget = try XCTUnwrap(changes.last { $0.op == .delete })
        XCTAssertEqual(forget.recordID, gone)
        XCTAssertNil(forget.agentID)

        XCTAssertThrowsError(try memory.forget(claim: "claim_missing"))
        XCTAssertThrowsError(try memory.pin(claim: claims[0].ref + "x", pinned: false))
    }

    // MARK: Notes the person writes

    private func claimChanges(_ database: PhoneCacheDatabase) throws -> [Change] {
        try database.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.memoryClaim }
    }

    func testANoteIsTheLastFactOfThePageAndKeepsTheOthers() throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let id = memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        let ref = try memory.add(note: "  Moves to Bergen in May.  ", toPage: id)
        let claims = try memory.claims(of: id)
        XCTAssertEqual(claims.map(\.text), ["Leads the Oslo team.", "Likes tea.", "Moves to Bergen in May."])
        XCTAssertEqual(claims.last?.ref, ref)
    }

    func testANoteAlreadyOnThePageIsRefusedIgnoringCaseAndEndSpaces() throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let id = memory.write(title: "Anna", body: "Likes tea.")
        XCTAssertThrowsError(try memory.add(note: "  likes TEA. ", toPage: id)) {
            XCTAssertEqual(($0 as? AgentError)?.message, "That note is already on this page.")
        }
        XCTAssertEqual(try memory.claims(of: id).count, 1)
    }

    func testANoteWithANewTitleMakesATopicPageAndOneWithAKnownTitleJoinsIt() throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let first = try memory.add(note: "Plays chess.", title: "Bruno")
        XCTAssertEqual(first.page, "topic:bruno")
        let second = try memory.add(note: "Has a cat.", title: " bruno ")
        XCTAssertEqual(second.page, first.page)
        XCTAssertEqual(try memory.pages().map(\.facts), [["Plays chess.", "Has a cat."]])
        XCTAssertThrowsError(try memory.add(note: "No page.", title: "   "))
        XCTAssertThrowsError(try memory.add(note: "Lost.", toPage: "topic:missing"))
    }

    func testAnEmptyNoteAndOneOverTheMacsLengthAreRefused() throws {
        let memory = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let id = memory.write(title: "Anna", body: "Likes tea.")
        XCTAssertThrowsError(try memory.add(note: " \n ", toPage: id))
        XCTAssertThrowsError(try memory.add(note: String(repeating: "a", count: CachedMemory.noteMaxLength + 1), toPage: id))
        XCTAssertNoThrow(try memory.add(note: String(repeating: "a", count: CachedMemory.noteMaxLength), toPage: id))
        XCTAssertEqual(try CachedMemory.cleanNote("- one\ntwo  <!-- x -->"), "one two x")
    }

    func testAddingANoteIsLoggedAsAnAppendByTheUser() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: database)
        let id = memory.write(title: "Anna", body: "Likes tea.")
        let ref = try memory.add(note: "Has a cat.", toPage: id)
        let appends = try database.database.read { try SyncLog.changes($0) }.filter { $0.op == .append && $0.entry == ref }
        XCTAssertEqual(appends.count, 1)
        XCTAssertEqual(appends.first?.recordID, id)
        XCTAssertNil(appends.first?.agentID, "the person made the change")
    }

    func testEditingAFactForgetsTheOldOneAndAddsTheNewOneAndKeepsItPinned() throws {
        let database = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: database)
        let id = memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        let old = try memory.claims(of: id)[0]
        try memory.pin(claim: old.ref, pinned: true)
        let new = try memory.edit(claim: old.ref, to: "Leads the Bergen team.")
        XCTAssertNotEqual(new, old.ref)
        let claims = try memory.claims(of: id)
        XCTAssertEqual(claims.map(\.text), ["Likes tea.", "Leads the Bergen team."])
        XCTAssertEqual(claims.last?.pinned, true)
        let changes = try claimChanges(database)
        let delete = try XCTUnwrap(changes.last { $0.op == .delete })
        XCTAssertEqual(delete.recordID, old.ref)
        XCTAssertNil(delete.agentID)
        let appends = try database.database.read { try SyncLog.changes($0) }.filter { $0.op == .append && $0.entry == new }
        XCTAssertEqual(appends.count, 1)
        XCTAssertEqual(try memory.edit(claim: new, to: "Leads the Bergen team."), new, "the same text changes nothing")
        XCTAssertThrowsError(try memory.edit(claim: new, to: " likes tea. "))
        XCTAssertThrowsError(try memory.edit(claim: old.ref, to: "Gone."), "the old fact is not valid any more")
    }

    func testNotesAddedAndEditedSurviveANewDatabaseOnTheSameFile() throws {
        let first = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        let added = try first.add(note: "Plays chess.", title: "Bruno")
        try first.edit(claim: added.claim, to: "Plays chess on Fridays.")
        let second = CachedMemory(database: PhoneCacheDatabase(directory: directory))
        XCTAssertEqual(try second.pages().map(\.facts), [["Plays chess on Fridays."]])
    }

    func testThePhoneCacheFilesStayFoundationOnly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/IronPetKit")
        for folder in ["PhoneCache", "DeviceTools"] {
            let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            XCTAssertGreaterThan(files.count, 1, folder)
            for file in files {
                let imports = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("import ") }
                XCTAssertTrue(imports.allSatisfy { $0 == "import Foundation" }, "\(file.lastPathComponent) imports \(imports)")
            }
        }
    }
}
