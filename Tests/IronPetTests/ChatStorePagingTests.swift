import XCTest
@testable import IronPet
@testable import IronPetCore

/// Every chat reads its newest page from the store and pages back on request (#806): the Mac window, the thread switcher and every
/// ChatAPI client.
@MainActor
final class ChatStorePagingTests: XCTestCase {
    private var h: ChatHarness!
    private var savedDirectory: URL!
    private var items: [ChatItem] = []

    override func setUp() async throws {
        TestMemory.isolate()
        savedDirectory = ThreadStore.directory
        ThreadStore.directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-paging-\(UUID().uuidString)")
        items = (0..<2000).map { ChatItem(kind: $0 % 2 == 0 ? .user("message \($0)") : .assistant("reply \($0)")) }
        items[10].kind = .assistant("an old needle")
        items[1990].kind = .assistant("a recent needle")
        ThreadStore.save(ChatThread(id: "long", title: "Long", workspace: "/tmp/work", updatedAt: Date(), items: items, agent: "claude"))
        h = ChatHarness(session: ChatSession(restore: false, speech: SpeechPlayer()))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: ThreadStore.directory)
        ThreadStore.directory = savedDirectory
    }

    private func openLong() async throws {
        try await h.api.openThread("long")
        await h.model.settle()
        h.model.apply(h.api.snapshot())
    }

    // MARK: S1

    func testOpeningALongThreadReadsOnlyTheNewestPage() async throws {
        let before = ThreadStore.itemDecodeCount
        try await h.api.openThread("long")
        XCTAssertLessThanOrEqual(ThreadStore.itemDecodeCount - before, ThreadStore.chunkSize * 2, "no decode of the whole transcript")
        XCTAssertEqual(h.session.items.map(\.id), items.suffix(ChatAPI.pageSize).map(\.id))
        XCTAssertEqual(h.session.windowStart, 2000 - ChatAPI.pageSize)
        h.model.apply(h.api.snapshot())
        XCTAssertEqual(h.model.items.count, ChatAPI.pageSize)
        XCTAssertTrue(h.model.hasEarlier)
    }

    /// A thread saved before paging, picked from the history list: the list holds a header, and the chat reads the newest page.
    func testAThreadInTheOldFormatPickedFromTheListOpensOnItsNewestPage() async throws {
        let old = ChatThread(id: "old", title: "Old", workspace: "/tmp/work", updatedAt: Date(), items: Array(items.prefix(300)), agent: "claude")
        try ThreadStore.encoder.encode(old).write(to: ThreadStore.legacyFile("old"))
        let listed = try XCTUnwrap(ThreadStore.all().first { $0.id == "old" })
        XCTAssertTrue(listed.items.isEmpty)
        XCTAssertEqual(listed.storedCount, 300)
        h.session.open(listed)
        XCTAssertEqual(h.session.items.map(\.id), items.prefix(300).suffix(ChatAPI.pageSize).map(\.id))
        XCTAssertEqual(h.session.windowStart, 250)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThreadStore.legacyFile("old").path), "opening split the file")
        XCTAssertEqual(ThreadStore.load("old")?.items.count, 300)
    }

    /// The history menu opens a thread on the session itself. The window, which showed an empty chat before, learns from the events
    /// that older messages exist, so a scroll to the top and the find over the thread work.
    func testAWindowThatShowedNothingLearnsThatAnOpenedThreadHasOlderMessages() async throws {
        let saved = try XCTUnwrap(ThreadStore.header("long"))
        h.session.open(saved)
        await h.model.settle()
        for _ in 0..<50 where h.model.items.isEmpty { try await Task.sleep(nanoseconds: 20_000_000); await h.model.settle() }
        XCTAssertEqual(h.model.items.count, ChatAPI.pageSize)
        XCTAssertTrue(h.model.hasEarlier)
        let loaded = await h.model.loadEarlier()
        XCTAssertTrue(loaded)
        XCTAssertEqual(h.model.items.count, 2 * ChatAPI.pageSize)
    }

    func testScrollingToTheTopLoadsThePreviousPage() async throws {
        try await openLong()
        let loaded = await h.model.loadEarlier()
        XCTAssertTrue(loaded)
        XCTAssertEqual(h.model.items.map(\.id), items.suffix(ChatAPI.pageSize * 2).map(\.id))
        XCTAssertTrue(h.model.hasEarlier)
    }

    func testManyCallsNearTheTopWhileAFetchRunsMakeOneRequest() async throws {
        try await openLong()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { @MainActor in await self.h.model.loadEarlier() } }
        }
        XCTAssertEqual(h.model.earlierRequests, 1)
        XCTAssertEqual(h.model.items.count, ChatAPI.pageSize * 2)
    }

    func testNoRequestIsMadeOnceTheThreadHasNothingOlder() async throws {
        ThreadStore.save(ChatThread(id: "short", title: "Short", workspace: "/tmp/work", updatedAt: Date(), items: Array(items.prefix(70)), agent: "claude"))
        try await h.api.openThread("short")
        h.model.apply(h.api.snapshot())
        XCTAssertTrue(h.model.hasEarlier)
        await h.model.loadEarlier()
        XCTAssertFalse(h.model.hasEarlier)
        XCTAssertEqual(h.model.items.map(\.id), items.prefix(70).map(\.id))
        let requests = h.model.earlierRequests
        for _ in 0..<5 { await h.model.loadEarlier() }
        XCTAssertEqual(h.model.earlierRequests, requests)
    }

    // MARK: S2

    func testTheOpenChatAnswersAPageWithACursorAndNeverTheFullList() async throws {
        try await h.api.openThread("long")
        let newest = try await h.api.messages(limit: 30)
        XCTAssertEqual(newest.items.map(\.id), items.suffix(30).map(\.id))
        XCTAssertTrue(newest.hasMore)
        let first = try XCTUnwrap(newest.items.first)
        // The page before a message the chat holds, and the page before one it does not hold, which the store answers.
        let older = try await h.api.messages(before: first.id.uuidString, limit: 40)
        XCTAssertEqual(older.items.map(\.id), items[(2000 - 70)..<(2000 - 30)].map(\.id))
        let deep = try await h.api.messages(before: items[100].id.uuidString, limit: 200)
        XCTAssertEqual(deep.items.map(\.id), items[0..<100].map(\.id))
        XCTAssertFalse(deep.hasMore)
        let huge = try await h.api.messages(limit: 100_000)
        XCTAssertEqual(huge.items.count, 200, "a client cannot ask for more than 200")
        do {
            _ = try await h.api.messages(before: UUID().uuidString)
            XCTFail("an unknown message is not a place in the chat")
        } catch {}
    }

    func testAPageSpansTheEdgeBetweenTheWindowAndTheStore() async throws {
        try await h.api.openThread("long")
        let page = try await h.api.messages(limit: 80)
        XCTAssertEqual(page.items.map(\.id), items.suffix(80).map(\.id), "30 older ones come from the store")
    }

    func testThePhoneRouteReadsBeforeTheWindowFromTheStore() async throws {
        try await h.api.openThread("long")
        let remote = RemoteChat(api: APITestSupport.makeAPI(events: h.events, chat: h.session), device: "phone", uploads: RemoteUploads(directory: FileManager.default.temporaryDirectory))
        let window = try XCTUnwrap(h.session.items.first)
        let answer = await remote.current(limit: 20, before: window.id.uuidString)
        let ids = (answer["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(ids, items[(2000 - 70)..<(2000 - 50)].map(\.id.uuidString))
        XCTAssertEqual(answer["has_more"] as? Bool, true)
    }

    func testAMessageOlderThanTheWindowIsReadFromTheStore() async throws {
        try await h.api.openThread("long")
        let old = try await h.api.message(items[5].id)
        XCTAssertEqual(old.kind, items[5].kind)
        let other = try await h.api.message(items[7].id, thread: "long")
        XCTAssertEqual(other.id, items[7].id)
    }

    func testTheMentionedPathsOfAThreadAreFoundWithoutLoadingIt() async throws {
        var withPath = items
        withPath[3].kind = .assistant("see /Users/dev/notes/plan.md for the plan")
        ThreadStore.save(ChatThread(id: "long", title: "Long", workspace: "/tmp/work", updatedAt: Date(), items: withPath, agent: "claude"))
        try await h.api.openThread("long")
        let paths = await h.api.mentionedPaths(thread: "long")
        XCTAssertTrue(paths.contains("/Users/dev/notes/plan.md"))
    }

    func testRPCChatMessagesAnswersAPageWithACursor() async throws {
        try await h.api.openThread("long")
        let api = APITestSupport.makeAPI(events: h.events, chat: h.session)
        func call(_ params: [String: Any]) async throws -> [String: Any] {
            let object: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "chat.messages", "params": params]
            let raw = await RPCDispatcher(api: api).handle(line: try JSONSerialization.data(withJSONObject: object),
                                                           connection: RPCConnection(deviceID: "test", name: "test", kind: .cli, connection: .inProcess))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        }
        let newestAnswer = try await call(["limit": 20])
        let newest = try XCTUnwrap(newestAnswer["result"] as? [String: Any])
        XCTAssertEqual((newest["items"] as? [Any])?.count, 20)
        XCTAssertEqual(newest["hasMore"] as? Bool, true)
        let first = try XCTUnwrap(((newest["items"] as? [[String: Any]])?.first)?["id"] as? String)
        let beforeAnswer = try await call(["before": first, "limit": 5])
        let before = try XCTUnwrap(beforeAnswer["result"] as? [String: Any])
        XCTAssertEqual((before["items"] as? [[String: Any]])?.last?["id"] as? String, items[2000 - 21].id.uuidString)
        let unknown = try await call(["before": UUID().uuidString])
        XCTAssertNotNil(unknown["error"])
    }

    // MARK: S5

    func testAStreamingReplyInALongChatWritesOneChunkAndDecodesNothing() async throws {
        try await h.api.openThread("long")
        h.session.threadSaver.flush()
        let decoded = ThreadStore.itemDecodeCount, headers = ThreadStore.decodeCount, written = ThreadStore.chunkWriteCount
        h.session.items.append(ChatItem(kind: .assistant("")))
        for n in 1...20 {
            h.session.items[h.session.items.count - 1].kind = .assistant(String(repeating: "word ", count: n))
            h.session.threadSaver.schedule(savedThread())
        }
        h.session.threadSaver.flush()
        XCTAssertEqual(ThreadStore.itemDecodeCount, decoded)
        XCTAssertEqual(ThreadStore.decodeCount, headers)
        XCTAssertLessThanOrEqual(ThreadStore.chunkWriteCount - written, 2, "the last chunk, and a new one when the reply starts past the boundary")
        let saved = try XCTUnwrap(ThreadStore.load("long"))
        XCTAssertEqual(saved.items.count, 2001)
        XCTAssertEqual(saved.items.first?.id, items[0].id)
    }

    /// S5: a change to one message reaches the window as that message alone. Nothing is read from the store for it.
    func testALiveUpdateReplacesOnlyTheChangedMessageInTheWindow() async throws {
        try await openLong()
        let before = h.model.items
        let decoded = ThreadStore.itemDecodeCount
        let last = try XCTUnwrap(h.session.items.last).id
        h.session.items[h.session.items.count - 1].kind = .assistant("a streamed reply")
        for _ in 0..<50 where h.model.items.last?.kind != .assistant("a streamed reply") {
            try await Task.sleep(nanoseconds: 20_000_000)
            await h.model.settle()
        }
        XCTAssertEqual(h.model.items.last?.kind, .assistant("a streamed reply"))
        XCTAssertEqual(h.model.items.count, before.count)
        XCTAssertEqual(h.model.items.dropLast().map(\.id), before.dropLast().map(\.id))
        XCTAssertEqual(h.model.items.last?.id, last)
        XCTAssertEqual(ThreadStore.itemDecodeCount, decoded, "the update reads nothing from the store")
    }

    private func savedThread() -> ChatThread {
        var thread = ChatThread(id: "long", title: "Long", workspace: "/tmp/work", updatedAt: Date(), items: h.session.items, agent: "claude",
                                windowStart: h.session.windowStart)
        thread.storedCount = nil
        return thread
    }

    // MARK: S6, S7, S9

    func testTheCountCoversTheStoredThreadWhileOnePageIsLoaded() async throws {
        try await openLong()
        let found = await h.api.findMatches(query: "needle")
        XCTAssertEqual(found.map(\.item), [items[10].id, items[1990].id])
        XCTAssertEqual(h.model.matches(for: "needle").map(\.item), [items[1990].id], "before the store answers only the loaded page counts")
        await h.model.searchStore("needle")
        XCTAssertEqual(h.model.matches(for: "needle").map(\.item), [items[10].id, items[1990].id])
    }

    func testJumpingToAnUnloadedMatchLoadsTheMessagesDownToIt() async throws {
        try await openLong()
        await h.model.searchStore("needle")
        let target = try XCTUnwrap(h.model.matches(for: "needle").first)
        let loaded = await h.model.load(through: target.item)
        XCTAssertTrue(loaded)
        XCTAssertTrue(h.model.items.contains { $0.id == target.item })
        XCTAssertEqual(h.model.items.map(\.id), items[0...].suffix(h.model.items.count).map(\.id), "no gap between the match and the newest message")
        XCTAssertEqual(h.model.matches(for: "needle").count, 2, "the count does not change when the messages load")
    }

    func testSwitchingThreadsMakesFindQueryTheNewThread() async throws {
        try await openLong()
        await h.model.searchStore("needle")
        XCTAssertEqual(h.model.matches(for: "needle").count, 2)
        var other = (0..<120).map { ChatItem(kind: .user("other \($0)")) }
        other[3].kind = .user("the other needle")
        ThreadStore.save(ChatThread(id: "other", title: "Other", workspace: "/tmp/work", updatedAt: Date(), items: other, agent: "claude"))
        try await h.api.openThread("other")
        h.model.apply(h.api.snapshot())
        XCTAssertEqual(h.model.matches(for: "needle").count, 0, "the answer for the old thread is not used")
        await h.model.searchStore("needle")
        XCTAssertEqual(h.model.matches(for: "needle").map(\.item), [other[3].id])
    }

    /// A session of another device shows that device's newest messages, which start elsewhere than the page read from the store. A page
    /// back must not repeat any of them.
    func testAMirroredSessionPagesBackWithoutRepeatingTheMirroredMessages() async throws {
        let remote = (0..<300).map { ChatItem(kind: .user("remote \($0)")) }
        ThreadStore.save(ChatThread(id: "remote", title: "Remote", workspace: "/tmp/work", updatedAt: Date(), items: remote, agent: "claude", owner: "other-node"))
        h.session.open(try XCTUnwrap(ThreadStore.header("remote")))
        XCTAssertEqual(h.session.windowStart, 250)
        h.session.mirror(Array(remote.suffix(120)), running: false, thread: "remote")
        XCTAssertEqual(h.session.windowStart, 180)
        let page = try await h.api.messages(limit: 200)
        XCTAssertEqual(page.items.map(\.id), remote.suffix(200).map(\.id))
        XCTAssertEqual(Set(page.items.map(\.id)).count, 200, "no message appears twice")
    }

    func testThePhoneFindAndAroundRoutesAnswerFromTheStore() async throws {
        try await h.api.openThread("long")
        let remote = RemoteChat(api: APITestSupport.makeAPI(events: h.events, chat: h.session), device: "phone", uploads: RemoteUploads(directory: FileManager.default.temporaryDirectory))
        let found = await remote.find(query: "needle")
        XCTAssertEqual(found["count"] as? Int, 2)
        let first = try XCTUnwrap((found["matches"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["item_id"] as? String, items[10].id.uuidString)
        let around = await remote.around(through: items[10].id.uuidString, before: try XCTUnwrap(h.session.items.first).id.uuidString)
        let ids = (around["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        XCTAssertEqual(ids.first, items[0].id.uuidString, "ten messages above the match, or the start")
        XCTAssertEqual(ids.last, items[2000 - 51].id.uuidString)
        XCTAssertEqual(around["has_more"] as? Bool, false)
    }
}
