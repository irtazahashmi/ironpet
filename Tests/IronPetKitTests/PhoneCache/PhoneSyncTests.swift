import XCTest
@testable import IronPetKit

/// The paired phone's run with its one server: queued edits go out once and in order, then a pull fills the cache. The server is the
/// mock, whose REST writes show in its next sync page.
final class PhoneSyncTests: XCTestCase {
    private var server: MockIronPetServer!
    private var directory: URL!
    private var database: PhoneCacheDatabase!
    private var queue: PhoneEditQueue!
    private var edits: PhoneEdits!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        open()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Opens the cache and the queue from the same directory, as a launch does.
    private func open() {
        database = PhoneCacheDatabase(directory: directory)
        queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "pairing-a")
        edits = PhoneEdits(database: database, queue: queue)
    }

    private func run() async throws -> PhoneSync.Report {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        return try await PhoneSync.run(database: database, client: client, queue: queue, edits: edits)
    }

    private func titles() async throws -> [String] { try await CachedInboxRemote(database: database).items().map(\.title) }

    func testAPullFillsTheCacheFromAnEmptyVector() async throws {
        let report = try await run()
        XCTAssertTrue(report.pullDone)
        XCTAssertEqual(report.serverNode, server.macNodeID)
        let held = try await titles()
        XCTAssertEqual(Set(held), ["Send the notes to Bo", "Check the flaky build"])
    }

    /// S1: a pull of every kind of record the server logs fills the cache, and a reopened cache still has it with the server gone.
    func testAPullOfEveryKindOfRecordFillsTheCacheForAnOfflineReopen() async throws {
        server.syncLog.setPetState(RemotePet(name: "Mochi", mood: "idle", badge: 0, tricks: ["Wave"], background: "dusk", accent: "#FF9500", accentDark: "#FF9F0A"),
                                   bubbles: [], spriteHash: nil, backgroundHash: nil)
        server.syncLog.setToday([RemoteToday(kind: "brief", title: "Morning brief", lines: ["1 alert"], sections: [])])
        server.syncLog.addMemoryPage(id: "e-oslo", type: "project", name: "Oslo trip", ref: "page_0510a0")
        server.syncLog.addMemoryFact(page: "e-oslo", ref: "claim-1", text: "Book the ferry on Friday")
        server.syncLog.addMeeting(ref: "meeting_aa11bb22cc33", title: "Planning sync", transcript: "Ship on Friday.", summary: "Ship on Friday.")
        let report = try await run()
        XCTAssertTrue(report.pullDone)
        server.stop()
        open()
        XCTAssertNotNil(try CachedPet(database: database, node: { self.server.macNodeID }).state(), "the pet the server logged")
        XCTAssertEqual(try CachedToday(database: database, node: { self.server.macNodeID }).today(kind: "brief")?.title, "Morning brief")
        XCTAssertEqual(try CachedMemory(database: database).pages().map(\.name), ["Oslo trip"])
        XCTAssertEqual(CachedMeetingStore(database: database).meetings().map(\.title), ["Planning sync"])
    }

    // S2 / S3: three edits made with the server away are shown at once, survive a relaunch, and each reaches the server once.
    func testQueuedEditsSurviveARelaunchAndEachGoesOnce() async throws {
        server.syncLog.addMemoryPage(id: "topic:lighthouse", type: "topic", name: "Lighthouse", ref: "page_4e91b0")
        _ = try await run()

        var form = InboxForm()
        form.title = "Call the plumber"
        let added = try edits.addTask(form)
        try edits.markDone(id: "s-2")
        try edits.addNote("Plumber is Ana's cousin", toPage: "topic:lighthouse")
        let held = try await titles()
        XCTAssertTrue(held.contains("Call the plumber"))
        XCTAssertFalse(held.contains("Check the flaky build"))
        XCTAssertEqual(queue.count, 3)

        open()
        XCTAssertEqual(queue.pending.map(\.kind), [.addTask, .doneTask, .addNote], "the queue is back, in order")
        let rows = try await titles()
        XCTAssertTrue(rows.contains("Call the plumber"), "the cache row is still there")

        let before = server.requests.count
        let report = try await run()
        XCTAssertEqual(report.sent, 3)
        XCTAssertEqual(queue.count, 0)
        let seen = Array(server.requests.dropFirst(before)).map(\.line)
        XCTAssertEqual(seen.filter { $0 == "POST /v1/suggestions/manual" }.count, 1)
        XCTAssertEqual(seen.filter { $0 == "POST /v1/suggestions/s-2/accept" }.count, 1)
        XCTAssertEqual(seen.filter { $0 == "POST /v1/memory/facts" }.count, 1)
        XCTAssertEqual(try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/manual" }).json["id"] as? String, added.id)
        XCTAssertFalse(seen.contains("POST /v1/sync/push"))
        XCTAssertNil(server.requests.compactMap { $0.headers["x-ironpet-node"] }.first, "the phone names no node")
        let after = try await titles()
        XCTAssertEqual(after.filter { $0 == "Call the plumber" }.count, 1, "the pulled row replaces the one made here")
    }

    // S3: a run that stops after the first send resumes without sending it twice.
    func testARunCutOffAfterTheFirstSendResumesWithoutSendingItAgain() async throws {
        _ = try await run()
        var form = InboxForm()
        form.title = "First"
        try edits.addTask(form)
        try edits.markDone(id: "s-1")
        try edits.remove(id: "s-2")

        server.brokenRoutes = ["/v1/suggestions/s-1/accept": 500]
        do { _ = try await run(); XCTFail("a 500 stops the run") } catch {}
        XCTAssertEqual(queue.pending.map(\.kind), [.doneTask, .removeTask], "the sent entry left the queue, the others stay")

        server.brokenRoutes = [:]
        let report = try await run()
        XCTAssertEqual(report.sent, 2)
        XCTAssertEqual(server.count("POST /v1/suggestions/manual"), 1)
        XCTAssertEqual(server.count("POST /v1/suggestions/s-1/accept"), 2, "the failed try and the resend")
        XCTAssertEqual(server.count("POST /v1/suggestions/s-2/reject"), 1)
        XCTAssertEqual(queue.count, 0)
    }

    // S4: only the changed field goes, and the pulled row has both the new title and the server's new due date.
    func testATitleChangedHereAndADueDateChangedThereMeetInTheCache() async throws {
        _ = try await run()
        var form = try XCTUnwrap(server.suggestions.first { $0.id == "s-1" }).form
        form.title = "Send the notes to Bo and Ana"
        try edits.editTask(id: "s-1", form)
        server.suggestions = server.suggestions.map { var item = $0; if item.id == "s-1" { item.due = "2026-12-24" }; return item }

        _ = try await run()
        let body = try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/s-1/edit" }).json
        XCTAssertEqual(Set(body.keys), ["title"], "an edit sends only the field the user changed")
        let remote = try XCTUnwrap(server.suggestions.first { $0.id == "s-1" })
        XCTAssertEqual([remote.title, remote.due], ["Send the notes to Bo and Ana", "2026-12-24"])
        let entries = try await CachedInboxRemote(database: database).entries()
        let row = try XCTUnwrap(entries.first { $0.id == "s-1" })
        XCTAssertEqual([row.title, row.due], ["Send the notes to Bo and Ana", "2026-12-24"])
    }

    // A 4xx answer is the server's decision: the entry is dropped and the cache goes back to the server's row.
    func testARefusedEditIsDroppedAndTheCacheShowsTheServersRow() async throws {
        _ = try await run()
        var form = InboxForm()
        form.title = "Will be refused"
        try edits.addTask(form)
        var other = try XCTUnwrap(server.suggestions.first { $0.id == "s-1" }).form
        other.title = "Renamed"
        try edits.editTask(id: "s-1", other)
        server.addRefusal = nil
        server.brokenRoutes = ["/v1/suggestions/manual": 400]

        let report = try await run()
        XCTAssertEqual(report.dropped, 1)
        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(queue.count, 0)
        let held = try await titles()
        XCTAssertFalse(held.contains("Will be refused"))
        XCTAssertTrue(held.contains("Renamed"))
    }

    // Reopen answers 409 when the server forgot the item: dropped, and the pull shows the truth.
    func testAReopenTheServerRefusesIsDropped() async throws {
        _ = try await run()
        try edits.markDone(id: "s-1")
        _ = try await run()
        try edits.reopen(id: "s-1")
        server.brokenRoutes = ["/v1/suggestions/s-1/reopen": 409]
        let report = try await run()
        XCTAssertEqual(report.dropped, 1)
        let held = try await titles()
        XCTAssertFalse(held.contains("Send the notes to Bo"))
        XCTAssertEqual(queue.count, 0)
    }

    func testAQueueForAnotherPairingIsEmpty() throws {
        var form = InboxForm()
        form.title = "Waits"
        try edits.addTask(form)
        XCTAssertEqual(queue.count, 1)
        queue.use(pairing: "pairing-b")
        XCTAssertEqual(queue.count, 0, "a new pairing starts with an empty queue")
        let again = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "pairing-a")
        XCTAssertEqual(again.count, 1)
    }

    func testPullOnlyWhenTheQueueIsEmpty() async throws {
        _ = try await run()
        var form = InboxForm()
        form.title = "Unsent"
        try edits.addTask(form)
        server.brokenRoutes = ["/v1/suggestions/manual": 503]
        server.suggestions = server.suggestions + [RemoteSuggestion(id: "s-9", title: "New on the server", origin: "meeting")]
        do { _ = try await run() } catch {}
        let held = try await titles()
        XCTAssertFalse(held.contains("New on the server"), "no pull while an edit waits")
        XCTAssertTrue(held.contains("Unsent"))
    }
}
