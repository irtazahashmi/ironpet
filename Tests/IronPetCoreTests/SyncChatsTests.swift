import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Sync step 4a (#670): chat sessions in the exchange, end to end with three devices in one process. Mac A serves through `SyncAPI`
/// (what the remote routes call) behind a JSON round trip; a standalone phone and Mac B (paired to A only) each run `PeerSync`
/// against it, as their loops do. Each Mac has its own database, thread folder and file log; `SyncFiles.shared` and
/// `ThreadStore.directory` are switched to the Mac a step runs on, as only one Mac runs in a real process.
@MainActor
final class SyncChatsTests: XCTestCase {
    /// One Mac: its database, its file log and its threads folder.
    private struct Mac {
        let database: Database
        let files: SyncFiles
        let threads: URL
        var node: String { NodeIdentity.nodeID(in: database)! }
    }

    private var dir: URL!
    private var threadsBefore: URL!
    private var a: Mac!
    private var b: Mac!
    private var phone: PhoneCacheDatabase!
    private var apiA: SyncAPI!
    private var peerA: Serving!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-chats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        a = try mac("a")
        b = try mac("b")
        phone = PhoneCacheDatabase(directory: dir.appendingPathComponent("phone", isDirectory: true))
        apiA = SyncAPI(database: a.database)
        peerA = Serving(apiA)
        on(a)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func mac(_ name: String) throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let threads = dir.appendingPathComponent("threads-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
        return Mac(database: database, files: SyncFiles(database: database), threads: threads)
    }

    /// Makes `mac` the Mac of this process: its file log and its threads folder.
    private func on(_ mac: Mac) {
        SyncFiles.shared = mac.files
        ThreadStore.directory = mac.threads
    }

    private var phoneNode: String { phone.nodeID! }

    /// The phone syncs with Mac A, as its loop does.
    @discardableResult
    private func syncPhone() async throws -> PeerSync.Report { try await PeerSync.run(local: phone, peer: peerA) }

    /// Mac B syncs with Mac A, as its loop to A does, and writes what came in into its thread files.
    @discardableResult
    private func syncB() async throws -> PeerSync.Report {
        let report = try await PeerSync.run(local: MacSyncLocal(database: b.database), peer: peerA)
        on(b)
        ThreadStore.applySynced()
        on(a)
        return report
    }

    /// Mac A writes what its peers pushed into its thread files, as `IronPetAPI` does after a push.
    @discardableResult
    private func applyOnA() -> [String] {
        on(a)
        return ThreadStore.applySynced()
    }

    private func thread(_ id: String, _ items: [ChatSession.Item], title: String = "Chat") -> ChatThread {
        ChatThread(id: id, title: title, workspace: "/tmp/work", updatedAt: Date(), items: items, agent: "claude")
    }

    /// Chat changes of `node` in `database`'s log, for one thread when `id` is given.
    private func chatChanges(_ database: Database, node: String, id: String? = nil) throws -> [Change] {
        try database.read { try SyncLog.changes($0) }.filter {
            $0.nodeID == node && $0.recordType == SyncLog.chatThread && (id == nil || $0.recordID == id)
        }
    }

    // MARK: Acceptance scenarios

    /// Scenario 1: Mac A has a long chat history, much of it logged before step 4 (no `owner` field), and a phone that synced its
    /// records already. The first sync with chats brings every session, each owned by A, and the cap of 50 does not apply to them.
    func testThePhoneGetsTheMacsWholeHistoryOwnedByTheMac() async throws {
        let rich = UUID()
        let shot = UUID()
        let items: [ChatSession.Item] = [
            .init(kind: .user("Look at this")), .init(id: shot, kind: .screenshot("/Users/ana/Library/shot.png")),
            .init(kind: .tool("Read main.swift", ok: true)), .init(kind: .assistant("It compiles.")),
            .init(kind: .form(ElicitationRecord(message: "Which branch?", skipped: false, lines: [.init(question: "Branch", answer: "main")]))),
            .init(kind: .notice("Folder changed\nfrom a to b")), .init(kind: .notice("")), .init(kind: .error("Rate limited")),
        ]
        // Sixty threads: half logged as before step 4, half saved by this build.
        try a.database.write { db in
            for index in 0..<30 {
                try SyncLog.log(db, SyncFiles.snapshot(thread("old-\(index)", [.init(kind: .user("Old \(index)"))])), agent: .default)
            }
        }
        for index in 0..<29 { ThreadStore.save(thread("new-\(index)", [.init(kind: .user("New \(index)"))])) }
        ThreadStore.save(thread("rich", items, title: "Rich"))
        a.files.wait()
        let tasks = TaskStore(database: a.database)
        XCTAssertFalse(tasks.file([TaskSuggestion.Draft(key: "after", title: "After the chats")], automation: "gmail-watch", name: "Gmail").isEmpty)

        // A phone from step 3 pulled the records stream only: its records vector is past every chat row.
        let records = try await peerA.syncChanges(since: try phone.syncVector(), limit: 1000, stream: .records)
        try phone.apply(records.changes)
        XCTAssertGreaterThan(try phone.syncVector()[a.node] ?? 0, try chatChanges(a.database, node: a.node).compactMap(\.sequence).max() ?? 0)
        XCTAssertTrue(CachedChatStore(database: phone).sessions().isEmpty)

        let report = try await syncPhone()
        XCTAssertGreaterThan(report.pulled, 60)
        let chats = CachedChatStore(database: phone)
        let sessions = chats.sessions()
        XCTAssertEqual(sessions.count, 60, "every session, past the phone's cap of 50")
        XCTAssertTrue(sessions.allSatisfy { $0.owner == a.node && !$0.isLocal })
        XCTAssertTrue(chats.conversations().isEmpty, "the phone's own list holds only its own")
        XCTAssertNil(chats.current())
        XCTAssertEqual(try phone.syncVector(.chats), try a.database.read { try SyncExchange.vector($0, stream: .chats) })

        let conversation = try XCTUnwrap(chats.conversation(id: "rich"))
        XCTAssertEqual(conversation.title, "Rich")
        XCTAssertEqual(conversation.owner, a.node)
        XCTAssertEqual(conversation.messages.map(\.role), [.user, .tool, .tool, .assistant, .tool, .tool, .error])
        XCTAssertEqual(conversation.messages.map(\.text), ["Look at this", "Image", "Read main.swift", "It compiles.", "Which branch?\nBranch: main",
                                                           "Folder changed", "Rate limited"])
        XCTAssertEqual(conversation.messages[1].image, SyncedImage(node: a.node, session: "rich", item: shot.uuidString))
        XCTAssertFalse(conversation.messages.contains { $0.text.contains("/Users/ana") }, "the Mac's path is not a file the phone holds")

        // The phone's own chats still keep their cap and are its current session; the synced ones stay.
        chats.save(StoredConversation(id: "mine", messages: [.init(role: .user, text: "Hi")]))
        XCTAssertEqual(chats.sessions().count, 61)
        XCTAssertEqual(chats.current()?.id, "mine")
        XCTAssertEqual(chats.sessions().first { $0.id == "mine" }?.isLocal, false, "the cache has no local sessions")
    }

    /// Scenario 2: a phone session reaches Mac A as a thread owned by the phone. A never logs it as its own, and never runs a turn in it.
    func testAPhoneSessionReachesTheMacAndNeverRunsThere() async throws {
        let chats = CachedChatStore(database: phone)
        chats.save(StoredConversation(id: "phone-chat", messages: [
            .init(role: .user, text: "What is on today?"), .init(role: .tool, text: "Read calendar"), .init(role: .assistant, text: "Two meetings."),
        ]))
        try await syncPhone()
        XCTAssertEqual(applyOnA(), ["phone-chat"])

        let saved = try XCTUnwrap(ThreadStore.load("phone-chat"))
        XCTAssertEqual(saved.owner, phoneNode)
        XCTAssertFalse(ThreadStore.isLocal(saved))
        XCTAssertEqual(saved.title, "What is on today?")
        XCTAssertEqual(saved.items.map(\.kind), [.user("What is on today?"), .tool("Read calendar", ok: nil), .assistant("Two meetings.")])
        XCTAssertTrue(try chatChanges(a.database, node: a.node, id: "phone-chat").isEmpty)

        // Saving it again, or a catch-up that reads the file, logs nothing as A's.
        ThreadStore.save(saved)
        a.files.catchUpThreads(a.threads)
        XCTAssertTrue(try chatChanges(a.database, node: a.node, id: "phone-chat").isEmpty)
        XCTAssertTrue(ChatSessionsAPI().list().contains { $0.id == "phone-chat" && $0.owner == phoneNode && !$0.isLocal })

        let session = ChatSession(restore: false)
        session.workspace = dir
        session.open(saved)
        XCTAssertFalse(session.isLocalThread)
        XCTAssertEqual(session.workspace, dir, "the phone's chat has no folder, and the next local turn keeps this Mac's")
        XCTAssertEqual(session.submitLocal("Run it here", files: [], reply: nil), .ignored)
        XCTAssertFalse(session.submitFromAutomation("Check", automation: "auto"))
        var events: [ChatSession.TurnEvent] = []
        session.onTurn = { events.append($1) }
        session.submit("From the remote app", from: ChatOrigin(client: "test", ref: "1"))
        XCTAssertEqual(events, [.failed("This chat runs on another device.")])
        session.retryAfterFix()
        session.postSystemNotice(kind: "calendar", text: "Meeting in 5 minutes", title: "Calendar", triggersTurn: false)
        XCTAssertNil(session.sessionID, "a fork automation gets no session of another device")
        XCTAssertFalse(session.isRunning)
        XCTAssertEqual(session.items.map(\.kind), saved.items.map(\.kind), "nothing of this Mac's goes into the phone's chat")

        // At launch agent 1's chat restores its thread before the log is open: the phone's thread still keeps this Mac's folder.
        SyncFiles.shared = nil
        let restored = ChatSession(restore: false)
        restored.workspace = dir
        restored.open(saved)
        XCTAssertFalse(restored.isLocalThread)
        XCTAssertEqual(restored.workspace, dir)
        on(a)
        session.newChat()
        XCTAssertTrue(session.isLocalThread)
        XCTAssertEqual(session.items.map(\.kind), [.notice("Calendar\n\nMeeting in 5 minutes")], "the held notice comes back in this Mac's chat")

        // A notice held while the phone's thread is open also comes back when a thread of this Mac is opened.
        let own = thread("own", [.init(kind: .user("Hi"))])
        ThreadStore.save(own)
        session.open(saved)
        session.postSystemNotice(kind: "mail", text: "New mail", title: nil, triggersTurn: false)
        session.open(own)
        XCTAssertEqual(session.items.map(\.kind), [.user("Hi"), .notice("")])

        // A delete on the phone removes the file on A.
        chats.delete(id: "phone-chat")
        try await syncPhone()
        XCTAssertEqual(applyOnA(), ["phone-chat"])
        XCTAssertNil(ThreadStore.load("phone-chat"))
        XCTAssertTrue(try chatChanges(a.database, node: a.node, id: "phone-chat").isEmpty)
    }

    /// Scenario 3: a streamed reply is logged once, with its final text, and every device shows that text. A log from before step 4,
    /// which holds the reply once per save, ends with the latest text everywhere too.
    func testAStreamedReplyIsLoggedOnceWithItsFinalText() async throws {
        let reply = UUID()
        var live = thread("streamed", [.init(kind: .user("Explain")), .init(id: reply, kind: .assistant("Hel"))])
        live.streaming = reply
        ThreadStore.save(live)
        live.items[1].kind = .assistant("Hello wor")
        ThreadStore.save(live)
        XCTAssertTrue(try chatChanges(a.database, node: a.node, id: "streamed").filter { $0.entry == reply.uuidString }.isEmpty)
        live.items[1].kind = .assistant("Hello world")
        live.streaming = nil
        ThreadStore.save(live)
        let appends = try chatChanges(a.database, node: a.node, id: "streamed").filter { $0.entry == reply.uuidString }
        XCTAssertEqual(appends.count, 1)
        XCTAssertTrue(appends[0].value.contains("Hello world"))

        // An older build logged a reply at every save.
        let question = UUID(), old = UUID()
        try a.database.write { db in
            for text in ["Th", "The ans", "The answer"] {
                let items: [ChatSession.Item] = [.init(id: question, kind: .user("Q")), .init(id: old, kind: .assistant(text))]
                try SyncLog.log(db, SyncFiles.snapshot(thread("repeats", items)), agent: .default)
            }
        }

        try await syncPhone()
        try await syncB()
        let chats = CachedChatStore(database: phone)
        XCTAssertEqual(chats.conversation(id: "streamed")?.messages.map(\.text), ["Explain", "Hello world"])
        XCTAssertEqual(chats.conversation(id: "repeats")?.messages.map(\.text), ["Q", "The answer"])
        on(b)
        XCTAssertEqual(ThreadStore.load("streamed")?.items.map(\.kind), [.user("Explain"), .assistant("Hello world")])
        XCTAssertEqual(ThreadStore.load("repeats")?.items.map(\.kind), [.user("Q"), .assistant("The answer")])
    }

    /// Scenario 3 through a real turn: a save while the reply streams leaves it out, and the save at the end of the turn logs it once,
    /// with its final text.
    func testATurnLogsItsStreamedReplyOnceWithTheFinalText() async throws {
        let session = ChatSession(restore: false)
        session.workspace = dir
        session.threadSaver = ThreadSaver(delay: 0)
        var deliver: [(AgentEvent) -> Void] = []
        session.turnRunner = { _, onEvent in deliver.append(onEvent) }
        XCTAssertEqual(session.submitLocal("Explain", files: [], reply: nil), .sent)
        let end = Date().addingTimeInterval(5)
        while deliver.isEmpty, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        let send = try XCTUnwrap(deliver.first)
        let live = try XCTUnwrap(session.threadID)
        send(.session(live))
        send(.assistant("Hello"))
        // The agent names its session again mid-turn, which saves the thread while the reply streams.
        send(.session(live))
        session.threadSaver.flush()
        a.files.wait()
        let reply = try XCTUnwrap(session.items.last { if case .assistant = $0.kind { true } else { false } })
        XCTAssertTrue(try chatChanges(a.database, node: a.node, id: live).filter { $0.entry == reply.id.uuidString }.isEmpty)

        send(.assistant(" world"))
        send(.finished(error: nil))
        session.threadSaver.flush()
        a.files.wait()
        let appends = try chatChanges(a.database, node: a.node, id: live).filter { $0.entry == reply.id.uuidString }
        XCTAssertEqual(appends.count, 1)
        XCTAssertTrue(appends.first?.value.contains("Hello world") == true)
    }

    /// A save during a turn keeps no stamp, so when the app quits in the turn the next launch's catch-up logs the text it ended with.
    func testAReplyCutShortByAQuitIsLoggedByTheCatchUp() throws {
        let reply = UUID()
        var live = thread("cut", [.init(kind: .user("Go")), .init(id: reply, kind: .assistant("Half a rep"))])
        live.streaming = reply
        ThreadStore.save(live)
        a.files.catchUpThreads(a.threads)
        let appends = try chatChanges(a.database, node: a.node, id: "cut").filter { $0.entry == reply.uuidString }
        XCTAssertEqual(appends.count, 1)
        XCTAssertTrue(appends[0].value.contains("Half a rep"))
    }

    /// Scenario 4: each device's current session is known on every device, through the relay too.
    func testEveryDeviceKnowsEachDevicesCurrentSession() async throws {
        a.files.current(agent: "agent_default", thread: "a-open")
        a.files.current(agent: "agent_x", thread: "a-other")
        a.files.wait()
        CachedChatStore(database: phone).save(StoredConversation(id: "phone-open", messages: [.init(role: .user, text: "Hi")]))
        b.files.current(agent: "agent_default", thread: "b-open")
        b.files.wait()

        try await syncPhone()
        try await syncB()
        try await syncPhone()

        let expected = [
            CurrentChatSession(node: a.node, agent: "agent_default", session: "a-open"),
            CurrentChatSession(node: a.node, agent: "agent_x", session: "a-other"),
            CurrentChatSession(node: b.node, agent: "agent_default", session: "b-open"),
            CurrentChatSession(node: phoneNode, agent: "agent_default", session: "phone-open"),
        ].sorted { ($0.node, $0.agent) < ($1.node, $1.agent) }
        on(a)
        XCTAssertEqual(ChatSessionsAPI().current(), expected)
        on(b)
        XCTAssertEqual(ChatSessionsAPI().current(), expected)
        XCTAssertEqual(CachedChatStore(database: phone).currentSessions(), expected)

        // A chat that is left empty clears the device's entry.
        a.files.current(agent: "agent_x", thread: nil)
        a.files.wait()
        on(a)
        XCTAssertFalse(ChatSessionsAPI().current().contains { $0.agent == "agent_x" })
    }

    /// Scenario 5: a screenshot of Mac A is a placeholder on Mac B, with A's node, the thread id and the item id.
    func testAScreenshotIsAPlaceholderOnTheOtherMac() async throws {
        let shot = UUID()
        ThreadStore.save(thread("shots", [.init(kind: .user("See")), .init(id: shot, kind: .screenshot("/Users/ana/shot.png"))]))
        a.files.wait()
        try await syncB()
        on(b)
        let saved = try XCTUnwrap(ThreadStore.load("shots"))
        XCTAssertEqual(saved.owner, a.node)
        guard case .screenshot(let reference) = saved.items[1].kind else { return XCTFail("not a screenshot: \(saved.items[1].kind)") }
        XCTAssertEqual(SyncedImage(reference: reference), SyncedImage(node: a.node, session: "shots", item: shot.uuidString))
        XCTAssertTrue(try chatChanges(b.database, node: b.node).isEmpty, "B logged nothing of A's thread as its own")
    }

    /// Mac and Mac both ways: B's own thread goes to A, owned by B, and A's goes to B, owned by A.
    func testTwoMacsExchangeTheirThreads() async throws {
        ThreadStore.save(thread("from-a", [.init(kind: .user("On A"))]))
        on(b)
        ThreadStore.save(thread("from-b", [.init(kind: .user("On B"))]))
        try await syncB()
        XCTAssertEqual(applyOnA(), ["from-b"])
        XCTAssertEqual(ThreadStore.load("from-b")?.owner, b.node)
        XCTAssertNil(ThreadStore.load("from-a")?.owner, "A's own thread stays A's")
        on(b)
        XCTAssertEqual(ThreadStore.load("from-a")?.owner, a.node)
        XCTAssertEqual(Set(ChatSessionsAPI().list().map { "\($0.id):\($0.isLocal)" }), ["from-a:false", "from-b:true"])
        // A synced automation's runs on another Mac are never continued here.
        on(a)
        ThreadStore.save(ChatThread(id: "run-a", title: "Runs", workspace: "", updatedAt: Date(), items: [.init(kind: .user("Run"))],
                                    agent: "claude", automation: "auto-1"))
        try await syncB()
        on(b)
        XCTAssertNotNil(ThreadStore.load("run-a"))
        XCTAssertNil(ThreadStore.latest(automation: "auto-1"))
        ThreadStore.prune(automation: "auto-1", keep: 0)
        XCTAssertNotNil(ThreadStore.load("run-a"), "pruning leaves another device's runs alone")
    }

    /// #806 S4: a thread in the format before paging (items inline in its file) and one in the paged format both reach the other Mac, and
    /// each Mac pages what it received.
    func testAnOldFormatThreadAndAPagedOneSyncBothWays() async throws {
        let oldItems = (0..<3).map { ChatSession.Item(kind: .user("old \($0)")) }
        var old = thread("old-format", oldItems)
        old.storedCount = nil
        try FileManager.default.createDirectory(at: ThreadStore.directory, withIntermediateDirectories: true)
        try ThreadStore.encoder.encode(old).write(to: ThreadStore.legacyFile("old-format"))
        a.files.catchUpThreads(a.threads)
        a.files.wait()
        let pagedItems = (0..<120).map { ChatSession.Item(kind: .assistant("paged \($0)")) }
        on(b)
        ThreadStore.save(thread("paged-b", pagedItems))
        try await syncB()
        on(b)
        XCTAssertEqual(ThreadStore.load("old-format")?.items.map(\.id), oldItems.map(\.id), "the old file's items reached the other Mac, in order")
        XCTAssertEqual(ThreadStore.tail("old-format")?.owner, a.node)
        XCTAssertEqual(applyOnA(), ["paged-b"])
        on(a)
        let received = try XCTUnwrap(ThreadStore.tail("paged-b"))
        XCTAssertEqual(received.storedCount, 120)
        XCTAssertEqual(received.items.map(\.id), pagedItems.suffix(ThreadStore.pageSize).map(\.id))
        XCTAssertEqual(received.owner, b.node)
        XCTAssertEqual(ThreadStore.load("old-format")?.items.map(\.id), oldItems.map(\.id), "reading split the old file and lost nothing")
    }

    /// #806 S4: deleting a thread that is still a single old-format file logs the delete, although the log holds it by that file's path.
    func testDeletingAnOldFormatThreadLogsTheDelete() async throws {
        var old = thread("old-gone", [ChatSession.Item(kind: .user("old"))])
        old.storedCount = nil
        try FileManager.default.createDirectory(at: ThreadStore.directory, withIntermediateDirectories: true)
        try ThreadStore.encoder.encode(old).write(to: ThreadStore.legacyFile("old-gone"))
        a.files.catchUpThreads(a.threads)
        a.files.wait()
        ThreadStore.delete("old-gone")
        ThreadStore.logRemoval("old-gone", in: a.files)
        a.files.wait()
        XCTAssertEqual(try a.database.read { try SyncLog.chat($0, "old-gone") }?.deleted, true)
    }

    /// #806 S4, S5: a save of the newest page logs the messages that changed, not the thread again.
    func testAWindowSaveLogsOnlyTheMessagesThatChanged() async throws {
        let all = (0..<200).map { ChatSession.Item(kind: .assistant("message \($0)")) }
        ThreadStore.save(thread("long", all))
        a.files.wait()
        let logged = try chatChanges(a.database, node: a.node, id: "long").count
        var window = try XCTUnwrap(ThreadStore.tail("long", track: true))
        window.items[window.items.count - 1].kind = .assistant("edited")
        window.items.append(.init(kind: .user("new")))
        window.updatedAt = Date()
        ThreadStore.save(window)
        a.files.wait()
        let after = try chatChanges(a.database, node: a.node, id: "long")
        XCTAssertEqual(after.count - logged, 2, "the edited message and the new one")
        let texts = after.suffix(2).map(\.value)
        XCTAssertTrue(texts.contains { $0.contains("edited") } && texts.contains { $0.contains("new") })
    }

    /// Decision 8: only the device that owns a session deletes it. A delete of B's session that another node logged (an older phone, or
    /// a Mac that removed its copy) reaches A and B and changes nothing: both keep the session, and B's later messages still arrive.
    /// B's own delete removes it on A and on the phone.
    func testOnlyTheOwnerDeletesASession() async throws {
        on(b)
        let first = ChatSession.Item(kind: .user("On B"))
        ThreadStore.save(thread("b-own", [first]))
        b.files.wait()
        try await syncB()
        applyOnA()
        try await syncPhone()
        XCTAssertNotNil(ThreadStore.load("b-own"))
        XCTAssertEqual(CachedChatStore(database: phone).sessions().first { $0.id == "b-own" }?.owner, b.node)

        // The phone's store refuses to delete another device's session, so an older build's delete is logged here by hand.
        CachedChatStore(database: phone).delete(id: "b-own")
        XCTAssertNotNil(CachedChatStore(database: phone).conversation(id: "b-own"), "the phone deletes only its own sessions")
        try phone.database.write { try SyncLog.logDelete($0, SyncLog.chatThread, "b-own", agent: .default) }
        try await syncPhone()
        applyOnA()
        try await syncB()
        applyOnA()
        XCTAssertNotNil(ThreadStore.load("b-own"), "A keeps B's session")
        on(b)
        XCTAssertNotNil(ThreadStore.load("b-own"), "B keeps its session")
        XCTAssertEqual(try a.database.read { try SyncLog.chat($0, "b-own") }?.deleted, false)

        // B goes on in the session, and A gets the new message: the dropped delete left no tombstone to swallow it.
        on(b)
        ThreadStore.save(thread("b-own", [first, .init(kind: .assistant("Still here"))]))
        b.files.wait()
        try await syncB()
        applyOnA()
        XCTAssertEqual(ThreadStore.load("b-own")?.items.map(\.kind), [.user("On B"), .assistant("Still here")])

        // B deletes it: gone on A and on the phone.
        on(b)
        let url = ThreadStore.file("b-own")
        try FileManager.default.removeItem(at: ThreadStore.folder("b-own"))
        b.files.removed(url)
        b.files.wait()
        try await syncB()
        applyOnA()
        XCTAssertNil(ThreadStore.load("b-own"))
        try await syncPhone()
        XCTAssertNil(CachedChatStore(database: phone).conversation(id: "b-own"))
    }

    /// The merge settles a session's owner from the whole batch: a page is ordered by node, so a delete from a node that sorts before
    /// the owner comes ahead of the change that made the session.
    func testTheMergeTakesTheOwnerFromTheEarliestChangeOfTheBatch() throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let made = Change(id: "zz-owner:1", recordType: SyncLog.chatThread, recordID: "s1", field: "title", op: .set, value: "\"Hi\"",
                          version: FieldVersion(wallMs: 1_000, counter: 0, node: "zz-owner"), nodeID: "zz-owner", agentID: nil)
        let deleted = Change(id: "aa-other:1", recordType: SyncLog.chatThread, recordID: "s1", field: "", op: .delete, value: "null",
                             version: FieldVersion(wallMs: 2_000, counter: 0, node: "aa-other"), nodeID: "aa-other", agentID: nil)
        try database.write { _ = try SyncLog.merge($0, [deleted, made]) }
        let chat = try XCTUnwrap(try database.read { try SyncLog.chat($0, "s1") })
        XCTAssertFalse(chat.deleted)
        XCTAssertEqual(chat.owner, "zz-owner")

        // A device that knows nothing of a session gets a non-owner's delete one page before the owner's changes: it is dropped.
        let other = try Database(path: nil, migrations: AppMigrations.all)
        try other.write { _ = try SyncLog.merge($0, [deleted]) }
        try other.write { _ = try SyncLog.merge($0, [made]) }
        XCTAssertEqual(try other.read { try SyncLog.chat($0, "s1") }?.deleted, false)

        let byOwner = Change(id: "zz-owner:2", recordType: SyncLog.chatThread, recordID: "s1", field: "", op: .delete, value: "null",
                             version: FieldVersion(wallMs: 3_000, counter: 0, node: "zz-owner"), nodeID: "zz-owner", agentID: nil)
        try database.write { _ = try SyncLog.merge($0, [byOwner]) }
        XCTAssertEqual(try database.read { try SyncLog.chat($0, "s1") }?.deleted, true)
    }

    /// Scenario 6: phone, Mac A and Mac B, with B paired to A only. A message the phone adds to its session reaches B after both syncs.
    func testAPhoneMessageReachesAMacPairedOnlyToTheOtherMac() async throws {
        let chats = CachedChatStore(database: phone)
        var conversation = StoredConversation(id: "relayed", messages: [.init(role: .user, text: "First")])
        chats.save(conversation)
        try await syncPhone()
        try await syncB()
        on(b)
        XCTAssertEqual(ThreadStore.load("relayed")?.items.map(\.kind), [.user("First")])

        conversation.messages += [.init(role: .assistant, text: "Answer"), .init(role: .user, text: "Second")]
        chats.save(conversation)
        try await syncPhone()
        try await syncB()
        on(b)
        let relayed = try XCTUnwrap(ThreadStore.load("relayed"))
        XCTAssertEqual(relayed.owner, phoneNode)
        XCTAssertEqual(relayed.items.map(\.kind), [.user("First"), .assistant("Answer"), .user("Second")])
        XCTAssertTrue(try chatChanges(b.database, node: b.node).isEmpty)
        XCTAssertTrue(try chatChanges(a.database, node: a.node).isEmpty)
    }

    /// A Mac from before step 4 ignores the stream and answers `records`: the run leaves chats out with it instead of failing, and
    /// counts the phone's chat changes as done, so its loop does not run again for them.
    func testAPeerBeforeStepFourSkipsTheChats() async throws {
        CachedChatStore(database: phone).save(StoredConversation(id: "kept", messages: [.init(role: .user, text: "Hi")]))
        let report = try await PeerSync.run(local: phone, peer: OldMac(apiA))
        XCTAssertEqual(report.pushedThrough, try XCTUnwrap(phone.ownSequence()))
        XCTAssertTrue(try a.database.read { try SyncExchange.vector($0, stream: .chats) }[phoneNode] == nil)
    }
}

/// Mac A as its peers see it: `SyncAPI` behind a JSON round trip of each page and push.
private final class Serving: SyncPeer, @unchecked Sendable {
    let api: SyncAPI
    init(_ api: SyncAPI) { self.api = api }

    static func wire<T: Codable>(_ value: T) throws -> T {
        try WireJSON.makeDecoder().decode(T.self, from: try WireJSON.makeEncoder().encode(value))
    }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        let api = api
        return try Self.wire(try await MainActor.run { try api.changes(since: vector, limit: limit, stream: stream) })
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        let sent = try Self.wire(push)
        let api = api
        return try Self.wire(try await api.push(sent))
    }
}

/// A Mac before sync step 4: it reads no stream, answers every request from `records` with a page of no stream, and refuses chats.
private final class OldMac: SyncPeer, @unchecked Sendable {
    let api: SyncAPI
    init(_ api: SyncAPI) { self.api = api }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        let api = api
        var page = try await MainActor.run { try api.changes(since: vector, limit: limit) }
        page.stream = nil
        return try Serving.wire(page)
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        var sent = try Serving.wire(push)
        guard sent.stream == nil else { throw URLError(.badServerResponse) }
        sent.stream = nil
        let api = api
        return try Serving.wire(try await api.push(sent))
    }
}
