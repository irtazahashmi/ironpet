import XCTest
@testable import IronPetKit

/// A task whose title or description changed on two devices while apart keeps the text that lost, as a last paragraph of the
/// description, and both devices end with the same task (#1315).
final class EditConflictTraceTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func database(name: String, kind: SyncedDevice.Kind) throws -> PhoneCacheDatabase {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("edit-conflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let database = PhoneCacheDatabase(directory: directory)
        try database.database.write { try SyncLog.logDevice($0, name: name, kind: kind) }
        return database
    }

    private func item(_ database: PhoneCacheDatabase, _ id: String) throws -> (title: String, notes: String, done: Bool)? {
        try database.database.read { db in
            try db.rows("SELECT title, notes, done FROM standalone_inbox WHERE id = ?", [id]).first.map {
                ($0[0] as? String ?? "", $0[1] as? String ?? "", ($0[2] as? Int64 ?? 0) != 0)
            }
        }
    }

    private func pause() { Thread.sleep(forTimeInterval: 0.02) }

    /// Sends everything `from` has that `to` lacks.
    private func sync(_ from: PhoneCacheDatabase, to: PhoneCacheDatabase) throws {
        try to.apply(try from.changes())
    }

    /// A phone and a server that both hold the task "Call Anna" with the description "about Oslo".
    private func pair() async throws -> (phone: PhoneCacheDatabase, server: PhoneCacheDatabase, id: String) {
        let phone = try database(name: "Test phone", kind: .phone), server = try database(name: "Test server", kind: .mac)
        let entry = try await CachedInboxRemote(database: phone).addByHand(InboxForm(title: "Call Anna", notes: "about Oslo", due: nil, labels: []))
        try sync(phone, to: server)
        try sync(server, to: phone)
        return (phone, server, entry.id)
    }

    private func edit(_ database: PhoneCacheDatabase, _ id: String, title: String, notes: String) async throws {
        _ = try await CachedInboxRemote(database: database).edit(id: id, InboxForm(title: title, notes: notes, due: nil, labels: []))
    }

    private func settle(_ a: PhoneCacheDatabase, _ b: PhoneCacheDatabase) throws {
        for _ in 0..<2 {
            try sync(a, to: b)
            try sync(b, to: a)
        }
    }

    // MARK: S1, S2

    func testALaterTitleWinsAndTheTitleThatLostStaysInTheDescription() async throws {
        let (phone, server, id) = try await pair()
        try await edit(phone, id, title: "A", notes: "about Oslo")
        pause()
        try await edit(server, id, title: "B", notes: "about Oslo")
        try settle(phone, server)
        for side in [phone, server] {
            let task = try XCTUnwrap(try item(side, id))
            XCTAssertEqual(task.title, "B")
            XCTAssertEqual(task.notes, "about Oslo\n\nChanged on Test phone while apart: A")
        }
    }

    func testAnEditOfThePhoneAfterTheServersAlsoKeepsTheServersText() async throws {
        let (phone, server, id) = try await pair()
        try await edit(server, id, title: "B", notes: "about Oslo")
        pause()
        try await edit(phone, id, title: "A", notes: "about Oslo")
        try settle(phone, server)
        for side in [phone, server] {
            let task = try XCTUnwrap(try item(side, id))
            XCTAssertEqual(task.title, "A")
            XCTAssertEqual(task.notes, "about Oslo\n\nChanged on Test server while apart: B")
        }
    }

    func testALaterDescriptionWinsAndTheDescriptionThatLostStaysBelowIt() async throws {
        let (phone, server, id) = try await pair()
        try await edit(phone, id, title: "Call Anna", notes: "phone notes")
        pause()
        try await edit(server, id, title: "Call Anna", notes: "server notes")
        try settle(phone, server)
        for side in [phone, server] {
            let task = try XCTUnwrap(try item(side, id))
            XCTAssertEqual(task.title, "Call Anna")
            XCTAssertEqual(task.notes, "server notes\n\nChanged on Test phone while apart: phone notes")
        }
    }

    func testSeveralEditsOfTheLosingSideLeaveOneParagraphWithItsLastText() async throws {
        let (phone, server, id) = try await pair()
        try await edit(phone, id, title: "A1", notes: "about Oslo")
        pause()
        try await edit(phone, id, title: "A2", notes: "about Oslo")
        pause()
        try await edit(server, id, title: "B", notes: "about Oslo")
        try settle(phone, server)
        for side in [phone, server] {
            let task = try XCTUnwrap(try item(side, id))
            XCTAssertEqual(task.title, "B")
            XCTAssertEqual(task.notes, "about Oslo\n\nChanged on Test phone while apart: A2")
        }
    }

    // MARK: S3

    func testTheParagraphIsWrittenOnceWhicheverOrderTheDevicesSyncInAndHoweverOften() async throws {
        for pushFirst in [true, false] {
            let (phone, server, id) = try await pair()
            try await edit(phone, id, title: "A", notes: "about Oslo")
            pause()
            try await edit(server, id, title: "B", notes: "about Oslo")
            for _ in 0..<3 {
                if pushFirst {
                    try sync(phone, to: server)
                    try sync(server, to: phone)
                } else {
                    try sync(server, to: phone)
                    try sync(phone, to: server)
                }
            }
            for side in [phone, server] {
                let task = try XCTUnwrap(try item(side, id))
                XCTAssertEqual(task.title, "B")
                XCTAssertEqual(task.notes, "about Oslo\n\nChanged on Test phone while apart: A", "pushFirst \(pushFirst)")
            }
        }
    }

    // MARK: S4, S5

    func testChangesToDifferentFieldsKeepBothAndAddNoParagraph() async throws {
        let (phone, server, id) = try await pair()
        _ = try await CachedInboxRemote(database: phone).edit(id: id, InboxForm(title: "Call Anna", notes: "about Oslo", due: "2026-12-30", labels: ["home"]))
        pause()
        try await edit(server, id, title: "Call Anna now", notes: "about Oslo")
        try settle(phone, server)
        for side in [phone, server] {
            let task = try XCTUnwrap(try item(side, id))
            XCTAssertEqual(task.title, "Call Anna now")
            XCTAssertEqual(task.notes, "about Oslo")
            let entry = try await CachedInboxRemote(database: side).items().first { $0.id == id }
            XCTAssertEqual(entry?.due, "2026-12-30", "the phone's due date stays")
            XCTAssertEqual(entry?.labels, ["home"])
        }
    }

    func testTheSameTextOnBothSidesAddsNoParagraph() async throws {
        let (phone, server, id) = try await pair()
        try await edit(phone, id, title: "Same", notes: "about Oslo")
        pause()
        try await edit(server, id, title: "Same", notes: "about Oslo")
        try settle(phone, server)
        for side in [phone, server] {
            XCTAssertEqual(try item(side, id)?.notes, "about Oslo")
            XCTAssertEqual(try item(side, id)?.title, "Same")
        }
    }

    // MARK: S6

    func testADeviceWithoutTheRuleStillSyncsAndBothEndWithTheSameTitle() async throws {
        let (phone, server, id) = try await pair()
        try await edit(phone, id, title: "A", notes: "about Oslo")
        pause()
        try await edit(server, id, title: "B", notes: "about Oslo")
        // The phone runs the plain merge, as an older version does.
        let outcome = try server.database.write { db in try XCTUnwrap(try SyncLog.merge(db, try SyncLog.changes(db))) }
        XCTAssertTrue(outcome.lost.isEmpty)
        _ = try phone.database.write { db in try SyncLog.merge(db, try server.changes()) }
        // The server has the rule and receives the phone's change.
        try sync(phone, to: server)
        try sync(server, to: phone)
        XCTAssertEqual(try item(server, id)?.title, "B")
        XCTAssertEqual(try item(server, id)?.notes, "about Oslo\n\nChanged on Test phone while apart: A")
        XCTAssertEqual(try item(phone, id)?.title, "B")
        XCTAssertEqual(try item(phone, id)?.notes, "about Oslo\n\nChanged on Test phone while apart: A")
    }

    func testADeletedTaskStaysDeletedWhenTheOtherSideEditedIt() async throws {
        let (phone, server, id) = try await pair()
        try await CachedInboxRemote(database: phone).markDone(id: id)
        pause()
        try await edit(server, id, title: "B", notes: "about Oslo")
        try settle(phone, server)
        XCTAssertEqual(try item(phone, id)?.done, true)
        XCTAssertEqual(try item(server, id)?.done, true)
    }
}
