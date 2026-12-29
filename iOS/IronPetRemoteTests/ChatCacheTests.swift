import XCTest
import IronPetKit
@testable import IronPetRemote

/// The chat the phone saved last time shows at launch, and an unchanged Mac answers 304 to its ETag.
@MainActor
final class ChatCacheTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        server.chat = RemoteChatSnapshot(title: "Saved chat", items: (1...5).map { RemoteChatItem(id: "c-\($0)", kind: "user", date: Date(timeIntervalSince1970: 1_700_000_000), origin: "ios", text: "saved \($0)") })
    }

    override func tearDown() { server.stop() }

    private func model(cache: any ChatCaching) -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let model = ChatModel(client: client, events: events, onUnauthorized: {})
        model.useCache(cache)
        return model
    }

    private func poll(_ timeout: Double = 10, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testTheFileCacheRoundTripsAndIsLeftOutOfBackups() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = SavedChat(etag: "\"abc\"", snapshot: server.chat, hasOlderHistory: true)
        let cache = FileChatCache(url: url)
        cache.save(saved)
        XCTAssertEqual(FileChatCache(url: url).load(), saved)
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true, "the saved chat never reaches a backup")
    }

    func testFilesOfEarlierPairingsAreDeletedInTheBackgroundAndTheCurrentOneStays() async throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let stale = (0..<20).map { support.appendingPathComponent("chat-ffff\(String(format: "%08x", $0)).json") }
        for url in stale { try Data("{}".utf8).write(to: url) }
        let current = FileChatCache.forToken("current-token")
        current.save(SavedChat(etag: nil, snapshot: server.chat, hasOlderHistory: false))
        defer { FileChatCache.clearAll() }
        await poll { stale.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } }
        XCTAssertTrue(stale.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "the files of other pairings are gone")
        XCTAssertNotNil(FileChatCache.forToken("current-token", pruning: false).load(), "this pairing's file stays")
    }

    // A delete queued by an earlier call must not remove the file a later call, save or load needs.
    func testAQueuedDeleteSkipsAPairingThatWasAskedForAfterIt() throws {
        defer { FileChatCache.clearAll(); FileChatCache.resetClaims() }
        FileChatCache.resetClaims()
        let page = SavedChat(etag: "\"b\"", snapshot: server.chat, hasOlderHistory: false)
        FileChatCache.forToken("token-b", pruning: false).save(page)
        FileChatCache.resetClaims()
        let gate = DispatchSemaphore(value: 0)
        FileChatCache.pruneQueue.async { gate.wait() }
        _ = FileChatCache.forToken("token-a")
        let b = FileChatCache.forToken("token-b")
        b.save(page)
        gate.signal()
        FileChatCache.pruneQueue.sync {}
        XCTAssertEqual(FileChatCache.forToken("token-b", pruning: false).load(), page, "the delete queued for token-a's call kept token-b's file")
        XCTAssertEqual(b.load(), page)
    }

    func testASavedChatShowsAtLaunchEvenWhenTheMacIsOffline() {
        let cache = MemoryChatCache(SavedChat(etag: "\"abc\"", snapshot: server.chat, hasOlderHistory: false))
        server.stop()
        let launched = model(cache: cache)
        XCTAssertEqual(launched.items.map(\.id), ["c-1", "c-2", "c-3", "c-4", "c-5"], "the phone shows what it saw last")
        XCTAssertEqual(launched.title, "Saved chat")
        XCTAssertFalse(launched.running)
    }

    func testTheSavedApprovalsAreNotShownAfterALaunch() {
        var page = server.chat
        page.running = true
        page.approvals = [RemoteApproval(id: "a-1", title: "Run the tests", detail: "npm test")]
        XCTAssertTrue(ChatModel.savable(page).approvals.isEmpty, "approvals are the live Mac's, never saved")
        XCTAssertFalse(ChatModel.savable(page).running)
    }

    func testAnUnchangedChatAnswers304AndTheSavedPageIsKept() async {
        let cache = MemoryChatCache()
        let first = model(cache: cache)
        first.start()
        await poll { first.snapshot != nil }
        first.stop()
        let etag = cache.load()?.etag
        XCTAssertNotNil(etag, "the first read saved the Mac's ETag")

        let second = model(cache: cache)
        second.start()
        await poll { server.requests.contains { $0.path == "/v1/chat/current" && $0.headers["if-none-match"] == etag } }
        XCTAssertTrue(server.requests.contains { $0.path == "/v1/chat/current" && $0.headers["if-none-match"] == etag }, "the launch sends the saved ETag")
        XCTAssertEqual(second.items.map(\.id), ["c-1", "c-2", "c-3", "c-4", "c-5"])
        second.stop()
    }

    func testAChangedChatAnswers200AndReplacesTheSavedPage() async {
        let cache = MemoryChatCache()
        let first = model(cache: cache)
        first.start()
        await poll { first.snapshot != nil }
        first.stop()
        let oldETag = cache.load()?.etag

        server.pushUserItem(text: "sent from the Mac", origin: "mac")
        let second = model(cache: cache)
        second.start()
        await poll { second.items.count == 6 }
        second.stop()
        XCTAssertEqual(second.items.count, 6, "a changed chat is read in full")
        XCTAssertNotEqual(cache.load()?.etag, oldETag, "the saved ETag follows the new page")
        XCTAssertEqual(cache.load()?.snapshot.items.count, 6)
    }

    /// #1315 S5: with the Mac away, a chat that shows messages kept on the phone keeps showing them. The full-page error covers only a
    /// chat with nothing to show.
    func testAChatWithMessagesKeptOnThePhoneHasNoFullPageErrorWhenTheMacIsAway() async throws {
        let away = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x")
        func chat() -> ChatModel { ChatModel(client: away, events: NoEvents(), session: "mac-thread-1", onUnauthorized: {}) }

        let empty = chat()
        await empty.refresh()
        XCTAssertTrue(empty.showsLoadError, "nothing to show and no answer is the full-page error")

        let synced = chat()
        synced.showSyncedCopy([StoredChatMessage(id: "m-1", role: .user, text: "What is on today?"),
                               StoredChatMessage(id: "m-2", role: .assistant, text: "Two meetings and a review."),
                               StoredChatMessage(id: "m-3", role: .tool, text: "ran a tool")])
        await synced.refresh()
        XCTAssertEqual(synced.items.map(\.text), ["What is on today?", "Two meetings and a review."], "the synced copy shows, text lines only")
        XCTAssertFalse(synced.showsLoadError)

        let cached = chat()
        cached.useCache(MemoryChatCache(SavedChat(etag: nil, snapshot: server.chat, hasOlderHistory: false)))
        await cached.refresh()
        XCTAssertEqual(cached.items.count, 5)
        XCTAssertFalse(cached.showsLoadError, "the saved page stays in view with the Mac away")
    }
}
