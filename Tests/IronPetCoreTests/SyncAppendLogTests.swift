import XCTest
import IronPetKit
@testable import IronPetCore

/// The change log of the Mac's append-only data (#636): chat threads, meetings, screen text and automation runs.
@MainActor
final class SyncAppendLogTests: XCTestCase {
    private var dir: URL!
    private var threadsBefore: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sync-append-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = dir.appendingPathComponent("threads")
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private var meetings: URL { dir.appendingPathComponent("meetings") }

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    /// A database with the file log attached, as the app sets it up at launch.
    private func logged() throws -> Database {
        let database = try fresh()
        SyncFiles.shared = SyncFiles(database: database)
        return database
    }

    private func changes(_ database: Database, after: Int64 = 0) throws -> [Change] { try database.read { try SyncLog.changes($0, after: after) } }

    private func sequence(_ database: Database) throws -> Int64 {
        try database.read { try $0.rows("SELECT sequence FROM sync_clock WHERE id = 1").first?.first as? Int64 ?? 0 }
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func thread(_ id: String = "thread-1", title: String = "Plan the launch", items: [ChatSession.Item], agentId: String? = "agent_two") -> ChatThread {
        ChatThread(id: id, title: title, workspace: "/tmp/work", updatedAt: Date(timeIntervalSince1970: 1_700_000_000), items: items,
                   agent: "claude", agentId: agentId)
    }

    private func meetingFolder(_ name: String = "2026-12-01-1030") throws -> URL {
        let folder = meetings.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: folder.appendingPathComponent("mic-000.wav"))
        return folder
    }

    private func write(_ text: String, _ file: String, in folder: URL) throws {
        try text.write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    // MARK: S1

    func testSavedMessagesAreAppendedOnceUnderTheirIds() async throws {
        let database = try logged()
        let node = try node(database)
        let question = ChatSession.Item(kind: .user("When do we ship?"))
        let answer = ChatSession.Item(kind: .assistant("Friday."))
        let start = try sequence(database)
        ThreadStore.save(thread(items: [question, answer]))

        let log = try changes(database, after: start)
        let appends = log.filter { $0.op == .append }
        XCTAssertEqual(appends.map(\.entry), [question.id.uuidString, answer.id.uuidString], "one append per message, under its id")
        for change in appends {
            XCTAssertEqual(change.recordType, SyncLog.chatThread)
            XCTAssertEqual(change.recordID, "thread-1")
            XCTAssertEqual(change.field, "items")
        }
        XCTAssertTrue(appends[1].value.contains("Friday."))
        for change in log {
            XCTAssertEqual(change.nodeID, node)
            XCTAssertEqual(change.agentID, "agent_two", "stamped with the thread's agent")
        }
        XCTAssertTrue(log.contains { $0.op == .set && $0.field == "title" && $0.value == "\"Plan the launch\"" })

        // A message id survives the file, so the next save finds it logged.
        let saved = try XCTUnwrap(ThreadStore.load("thread-1"))
        XCTAssertEqual(saved.items.map(\.id), [question.id, answer.id])
        let again = try sequence(database)
        ThreadStore.save(saved)
        XCTAssertEqual(try changes(database, after: again), [], "saving the thread again with nothing new logs nothing")

        // A new message is the only append.
        let more = ChatSession.Item(kind: .user("And the docs?"))
        ThreadStore.save(thread(items: [question, answer, more]))
        XCTAssertEqual(try changes(database, after: again).map(\.entry), [more.id.uuidString])
    }

    /// A reply saved while it streamed is logged again under the same id when its text grows; peers replace the entry.
    func testAReplySavedWhileItStreamedIsReplacedUnderItsId() async throws {
        let database = try logged()
        var reply = ChatSession.Item(kind: .assistant("Fri"))
        ThreadStore.save(thread(items: [reply]))
        let start = try sequence(database)
        reply.kind = .assistant("Friday, after the review.")
        ThreadStore.save(thread(items: [reply]))
        let log = try changes(database, after: start)
        XCTAssertEqual(log.map(\.op), [.append])
        XCTAssertEqual(log.first?.entry, reply.id.uuidString)
        XCTAssertTrue(log.first?.value.contains("after the review") == true)
    }

    // MARK: S2

    func testATitleChangeIsOneSetAndAppendsNothing() async throws {
        let database = try logged()
        let items = [ChatSession.Item(kind: .user("hi")), ChatSession.Item(kind: .assistant("hello"))]
        ThreadStore.save(thread(items: items))
        let start = try sequence(database)
        var renamed = thread(title: "Launch plan", items: items)
        renamed.updatedAt = Date()
        ThreadStore.save(renamed)
        let log = try changes(database, after: start)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.first?.op, .set)
        XCTAssertEqual(log.first?.field, "title")
        XCTAssertEqual(log.first?.value, "\"Launch plan\"")
    }

    // MARK: S3

    func testAMeetingLogsItsTextFieldsAndNotItsAudio() async throws {
        let database = try logged()
        let folder = try meetingFolder()
        try write("# Transcript\nMaya: we ship Friday\n", "transcript.md", in: folder)
        try write("We ship Friday.\n", "summary.md", in: folder)
        let start = try sequence(database)
        try XCTUnwrap(SyncFiles.shared).meeting(folder)

        let log = try changes(database, after: start)
        let ref = try String(contentsOf: folder.appendingPathComponent(MeetingIdentity.markerName), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(RecordID.parse(ref)?.kind, .meeting)
        XCTAssertTrue(log.allSatisfy { $0.recordType == SyncLog.meeting && $0.recordID == ref && $0.op == .set })
        let fields = Dictionary(uniqueKeysWithValues: log.map { ($0.field, $0.value) })
        XCTAssertEqual(fields["transcript"], "\"# Transcript\\nMaya: we ship Friday\\n\"")
        XCTAssertEqual(fields["summary"], "\"We ship Friday.\\n\"")
        XCTAssertFalse(log.contains { $0.value.contains("wav") || $0.field.contains("audio") }, "the audio file is not logged")

        // The same text written again logs nothing.
        let again = try sequence(database)
        try write("We ship Friday.\n", "summary.md", in: folder)
        try write("# Transcript\nMaya: we ship Friday\n", "transcript.md", in: folder)
        try XCTUnwrap(SyncFiles.shared).meeting(folder)
        try XCTUnwrap(SyncFiles.shared).catchUpMeetings(meetings)
        XCTAssertEqual(try changes(database, after: again), [])

        // A new summary is one set.
        try write("We ship Friday, after the review.\n", "summary.md", in: folder)
        try XCTUnwrap(SyncFiles.shared).meeting(folder)
        XCTAssertEqual(try changes(database, after: again).map(\.field), ["summary"])
    }

    /// A reload of the meeting list catches the log up off the main thread.
    func testAReloadOfTheMeetingListLogsWhatChanged() async throws {
        let database = try logged()
        let folder = try meetingFolder()
        try write("Notes\n", "summary.md", in: folder)
        let start = try sequence(database)
        await MeetingLibrary(root: meetings).reloaded()
        try XCTUnwrap(SyncFiles.shared).wait()
        XCTAssertTrue(try changes(database, after: start).contains { $0.recordType == SyncLog.meeting && $0.field == "summary" })
    }

    // MARK: S4

    func testACaptureGetsAScreenRefAndItsTextIsAppended() async throws {
        let database = try fresh()
        let node = try node(database)
        let store = CaptureStore(database: database)
        let start = try sequence(database)
        guard case .stored(let id) = try store.ingest(app: CaptureApp(bundleId: "com.example.notes", name: "Notes"), title: "Plan", url: nil,
                                                      trigger: .idle, lines: ["ship on Friday", "review first"]) else {
            return XCTFail("nothing stored")
        }
        let ref = try XCTUnwrap(try database.read {
            try $0.rows("SELECT ref FROM record_refs WHERE kind = 'screen' AND key = ?", [String(id)]).first?.first as? String
        })
        XCTAssertEqual(RecordID.parse(ref)?.kind, .screen, "the capture has a screen_ ref as soon as it is stored")
        let log = try changes(database, after: start)
        XCTAssertEqual(log.count, 1)
        let change = try XCTUnwrap(log.first)
        XCTAssertEqual(change.op, .append)
        XCTAssertEqual(change.recordType, SyncLog.screen)
        XCTAssertEqual(change.recordID, node)
        XCTAssertEqual(change.entry, ref)
        XCTAssertTrue(change.value.contains("ship on Friday"))
        XCTAssertFalse(change.value.contains("root"), "the tree and screenshot are not logged")
        XCTAssertEqual(store.records.ref(.screen, String(id)), ref)
    }

    /// The retention covers the text the log copied: a prune and Delete all captures blank it.
    func testPrunedCapturesLeaveNoTextInTheLog() async throws {
        let database = try fresh()
        let store = CaptureStore(database: database)
        let old = Date().addingTimeInterval(-40 * 86_400)
        _ = try store.ingest(app: CaptureApp(bundleId: "a", name: "A"), title: "old", url: nil, trigger: .idle, lines: ["secret plan"], now: old)
        _ = try store.ingest(app: CaptureApp(bundleId: "b", name: "B"), title: "new", url: nil, trigger: .idle, lines: ["fresh plan"])
        XCTAssertEqual(store.prune(olderThanDays: 30), 1)
        let values = try changes(database).filter { $0.recordType == SyncLog.screen }.map(\.value)
        XCTAssertEqual(values.count, 2)
        XCTAssertFalse(values.contains { $0.contains("secret plan") })
        XCTAssertTrue(values.contains { $0.contains("fresh plan") })
        store.clear()
        XCTAssertFalse(try changes(database).contains { $0.recordType == SyncLog.screen && $0.value != "null" })
        let versions = try database.read { try $0.rows("SELECT value FROM sync_versions WHERE record_type = 'screen.captures'") }
        XCTAssertTrue(versions.allSatisfy { $0[0] as? String == "null" })
    }

    // MARK: S5

    func testAnAutomationRunAndItsLogLinesAreAppendedWithItsAgent() async throws {
        let database = try fresh()
        try ContractRig.addAgent("agent_two", number: 2, cli: "claude", model: "opus", to: database)
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let store = AutomationStore(paths: paths, defaults: { [] }, watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: store, engine: engine, database: database)
        service.registry = AgentRegistry(database: database)
        let api = AutomationsAPI(service: service)
        let id = try api.create(CreateAutomationRequest(definition: """
            {"name":"Watch CI","trigger":{"type":"interval","minutes":30,"clock":"wall"},"action":{"type":"bubble","title":"hi"}}
            """, agentId: "agent_two")).id
        let start = try sequence(database)
        service.record(id, "ok", "Build green\nall 40 tests passed")
        service.log(id, "ok", "Second line")

        // The agent rows the rig wrote are logged by the next write too; only the automation's changes matter here.
        let log = try changes(database, after: start).filter { $0.recordType == SyncLog.automation }
        XCTAssertEqual(log.map(\.op), [.append, .append, .append])
        XCTAssertTrue(log.allSatisfy { $0.recordType == SyncLog.automation && $0.recordID == id && $0.agentID == "agent_two" })
        XCTAssertEqual(log.map(\.field), ["runs", "logs", "logs"])
        let runID = try XCTUnwrap(engine.state.history(id).last?.id)
        let runRef = try XCTUnwrap(try database.read {
            try $0.rows("SELECT ref FROM record_refs WHERE kind = 'run' AND key = ?", [String(runID)]).first?.first as? String
        })
        XCTAssertEqual(log[0].entry, runRef)
        XCTAssertTrue(log[0].value.contains("Build green"))
        XCTAssertTrue(log[2].value.contains("Second line"))
        let stored = try database.read { try $0.rows("SELECT agent_id FROM automation_runs WHERE id = ?", [runID]).first?.first as? String }
        XCTAssertEqual(stored, "agent_two", "the run row names the automation's agent too")
    }

    // MARK: S6

    func testADeletedThreadOrMeetingLogsATombstoneAboveEveryField() async throws {
        let database = try logged()
        let files = try XCTUnwrap(SyncFiles.shared)
        ThreadStore.save(ChatThread(id: "run-1", title: "Watch CI", workspace: "/tmp", updatedAt: Date(timeIntervalSince1970: 1),
                                    items: [ChatSession.Item(kind: .assistant("green"))], agent: "claude", automation: "watch-ci"))
        ThreadStore.save(ChatThread(id: "run-2", title: "Watch CI", workspace: "/tmp", updatedAt: Date(timeIntervalSince1970: 2),
                                    items: [ChatSession.Item(kind: .assistant("red"))], agent: "claude", automation: "watch-ci"))
        ThreadStore.prune(automation: "watch-ci", keep: 1)
        try assertDeleted(database, SyncLog.chatThread, "run-1")
        XCTAssertNil(try database.read { try SyncLog.version($0, SyncLog.chatThread, "run-2", "") })

        let folder = try meetingFolder()
        try write("Notes\n", "summary.md", in: folder)
        files.meeting(folder)
        let ref = try XCTUnwrap(MeetingIdentity.ref(folder: folder, records: RecordRefs(database: database)))
        let library = MeetingLibrary(root: meetings)
        await library.reloaded()
        try await library.delete(folder.lastPathComponent)
        files.wait()
        try assertDeleted(database, SyncLog.meeting, ref)
        let deletes = try changes(database).filter { $0.op == .delete }
        XCTAssertEqual(deletes.count, 2, "each record is deleted once: \(deletes.map { "\($0.recordType)/\($0.recordID)" })")
    }

    /// #859: a catch-up that read a half-removed meeting folder wrote its `meeting.id` marker again, and on Linux the `rmdir` that
    /// followed failed with ENOTEMPTY, reported as EPERM. The catch-up is held back while the folder is removed.
    func testTheLogDoesNotWriteIntoAMeetingFolderBeingRemoved() throws {
        _ = try logged()
        let files = try XCTUnwrap(SyncFiles.shared)
        let folder = try meetingFolder()
        try write("Notes\n", "summary.md", in: folder)
        files.meeting(folder)
        let marker = folder.appendingPathComponent(MeetingIdentity.markerName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the first read of a meeting writes its marker")

        try files.removing {
            // The folder is half removed: its text and marker are gone, its audio is not.
            try FileManager.default.removeItem(at: marker)
            try FileManager.default.removeItem(at: folder.appendingPathComponent("summary.md"))
            files.scheduleMeetings(meetings)
            Thread.sleep(forTimeInterval: 0.3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a catch-up must not write the marker into the folder")
            try FileManager.default.removeItem(at: folder)
        }
        files.wait()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testAThreadWrittenAfterItsFileIsGoneIsNotLoggedAgain() throws {
        let database = try logged()
        let files = try XCTUnwrap(SyncFiles.shared)
        let file = meetings.appendingPathComponent("gone.json")
        files.thread(ChatThread(id: "gone", title: "Gone", workspace: "/tmp", updatedAt: Date(timeIntervalSince1970: 1), items: [],
                                agent: "claude"), file: file)
        let logged = try changes(database).filter { $0.recordType == SyncLog.chatThread }
        XCTAssertTrue(logged.isEmpty, "a file that does not exist is not logged, so no row outlives its delete")
    }

    private func assertDeleted(_ database: Database, _ type: String, _ id: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let delete = try XCTUnwrap(try changes(database).last { $0.recordType == type && $0.recordID == id && $0.op == .delete }, file: file, line: line)
        XCTAssertEqual(delete.field, "")
        let tombstone = try XCTUnwrap(try database.read { try SyncLog.version($0, type, id, "") }, file: file, line: line)
        let fields = try database.read {
            try $0.rows("SELECT version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field <> ''", [type, id])
        }.compactMap { ($0[0] as? String).flatMap(FieldVersion.init) }
        XCTAssertFalse(fields.isEmpty, file: file, line: line)
        XCTAssertTrue(fields.allSatisfy { $0 < tombstone }, "the tombstone is above every field version", file: file, line: line)
    }

    // MARK: S7

    func testAnExistingInstallIsBackfilledOnce() async throws {
        let file = dir.appendingPathComponent("ironpet.db")
        let question = ChatSession.Item(kind: .user("old question"))
        var captureID: Int64 = 0
        var runID: Int64 = 0
        do {
            let old = try Database(path: file, migrations: AppMigrations.all.filter { $0.version <= 609 })
            XCTAssertEqual(old.schemaVersion, 609)
            ThreadStore.save(thread(items: [question]))
            let folder = try meetingFolder()
            try write("old transcript\n", "transcript.md", in: folder)
            // The capture of an install from before the device column, written as that version did.
            try old.write { db in
                try db.execute("INSERT INTO capture_window(key, app, app_name, title, first_seen, last_seen) VALUES('k', 'a', 'A', 'w', 0, 0)")
                try db.execute("INSERT INTO capture(window_id, at, app, app_name, title, trigger, text) VALUES(1, 0, 'a', 'A', 'w', 'idle', 'old screen text')")
                captureID = (try db.rows("SELECT last_insert_rowid()")[0][0] as? Int64) ?? 0
            }
            let state = AutomationState(database: old)
            state.record("watch-ci", .init(date: Date(), outcome: "ok", output: "old run"), agent: AgentID("agent_two"))
            state.addLog("watch-ci", date: Date(), duration: 1, outcome: "ok", summary: "old line", detail: "")
            runID = try XCTUnwrap(state.history("watch-ci").last?.id)
            XCTAssertEqual(try old.read { try SyncLog.changes($0) }.filter { $0.recordType != SyncLog.agent }, [], "609 logs none of these")
        }

        let database = try Database(path: file, migrations: AppMigrations.all)
        XCTAssertEqual(database.schemaVersion, AppMigrations.latestVersion)
        let node = try node(database)
        let files = SyncFiles(database: database)
        files.catchUp(threads: ThreadStore.directory, meetings: meetings)

        let log = try changes(database).filter { $0.recordType != SyncLog.agent }
        XCTAssertTrue(log.allSatisfy { $0.nodeID == node })
        XCTAssertTrue(log.contains { $0.recordType == SyncLog.chatThread && $0.op == .append && $0.entry == question.id.uuidString })
        XCTAssertTrue(log.contains { $0.recordType == SyncLog.chatThread && $0.op == .set && $0.field == "title" })
        XCTAssertTrue(log.contains { $0.recordType == SyncLog.meeting && $0.field == "transcript" && $0.value.contains("old transcript") })
        let screen = try XCTUnwrap(log.first { $0.recordType == SyncLog.screen })
        XCTAssertEqual(screen.entry, CaptureStore(database: database).records.ref(.screen, String(captureID)))
        XCTAssertTrue(screen.value.contains("old screen text"))
        let run = try XCTUnwrap(log.first { $0.recordType == SyncLog.automation && $0.field == "runs" })
        XCTAssertEqual(run.entry, AutomationState(database: database).records.ref(.run, String(runID)))
        XCTAssertEqual(run.agentID, "agent_two")
        let line = try XCTUnwrap(log.first { $0.recordType == SyncLog.automation && $0.field == "logs" })
        XCTAssertEqual(line.agentID, "agent_two", "a backfilled log line takes the agent of its automation's newest run")

        // A second open backfills nothing.
        let before = try sequence(database)
        let reopened = try Database(path: file, migrations: AppMigrations.all)
        SyncFiles(database: reopened).catchUp(threads: ThreadStore.directory, meetings: meetings)
        XCTAssertEqual(try reopened.read { try SyncLog.changes($0, after: before) }, [])
    }

    // MARK: S8

    func testTheLogCatchesUpWithFilesItMissed() async throws {
        let database = try fresh()
        // Written while the log was not attached: the same as a log write that failed, or a quit between the file and the log.
        let first = ChatSession.Item(kind: .user("first"))
        ThreadStore.save(thread(items: [first]))
        let folder = try meetingFolder()
        try write("missed summary\n", "summary.md", in: folder)
        let files = SyncFiles(database: database)
        SyncFiles.shared = files
        let start = try sequence(database)
        files.catchUp(threads: ThreadStore.directory, meetings: meetings)
        let caught = try changes(database, after: start)
        XCTAssertEqual(caught.filter { $0.op == .append }.map(\.entry), [first.id.uuidString])
        XCTAssertTrue(caught.contains { $0.recordType == SyncLog.meeting && $0.field == "summary" })

        // Logged, then a second message written behind the log's back: the catch-up adds only that one.
        let second = ChatSession.Item(kind: .assistant("second"))
        SyncFiles.shared = nil
        ThreadStore.save(thread(items: [first, second]))
        SyncFiles.shared = files
        let again = try sequence(database)
        files.catchUp(threads: ThreadStore.directory, meetings: meetings)
        XCTAssertEqual(try changes(database, after: again).map(\.entry), [second.id.uuidString])

        // Nothing is logged twice.
        let last = try sequence(database)
        files.catchUp(threads: ThreadStore.directory, meetings: meetings)
        XCTAssertEqual(try changes(database, after: last), [])
        let entries = try changes(database).compactMap(\.entry)
        XCTAssertEqual(entries.count, Set(entries).count)

        // A thread file removed while the log missed it is logged as deleted.
        try FileManager.default.removeItem(at: ThreadStore.directory.appendingPathComponent("thread-1.d"))
        files.catchUp(threads: ThreadStore.directory, meetings: meetings)
        XCTAssertEqual(try changes(database, after: last).map(\.op), [.delete])
    }
}
