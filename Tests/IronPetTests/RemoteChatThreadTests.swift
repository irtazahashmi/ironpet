import XCTest
@testable import IronPet
@testable import IronPetCore

/// S1: `RemoteChat.thread` answers a saved session one page at a time, whatever its length.
@MainActor
final class RemoteChatThreadTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var savedDirectory: URL!
    private var items: [ChatItem] = []

    override func setUp() async throws {
        TestMemory.isolate()
        savedDirectory = ThreadStore.directory
        ThreadStore.directory = FileManager.default.temporaryDirectory.appendingPathComponent("thread-pages-\(UUID().uuidString)")
        h = RemoteServerHarness(chat: ChatSession(restore: false, speech: SpeechPlayer()))
        items = (1...2000).map { ChatItem(kind: .user("message \($0)")) }
        ThreadStore.save(ChatThread(id: "long-thread", title: "Long", workspace: "/tmp/work", updatedAt: Date(), items: items, agent: "claude"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: ThreadStore.directory)
        ThreadStore.directory = savedDirectory
    }

    private func remote() -> RemoteChat { RemoteChat(api: h.api, device: "phone", uploads: RemoteUploads(directory: FileManager.default.temporaryDirectory)) }

    private func ids(_ answer: [String: Any]) -> [String] { (answer["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }

    func testALongSessionAnswersOnePageWithHasMore() async throws {
        let answer = try await remote().thread("long-thread", limit: 50)
        XCTAssertEqual(ids(answer), items.suffix(50).map(\.id.uuidString))
        XCTAssertEqual(answer["has_more"] as? Bool, true)
        XCTAssertEqual(answer["id"] as? String, "long-thread", "the thread's own fields still come with the page")
    }

    func testWithoutALimitTheAnswerIsStillBoundedByTheDefault() async throws {
        let answer = try await remote().thread("long-thread")
        XCTAssertEqual(ids(answer).count, RemoteChat.defaultLimit)
        XCTAssertEqual(answer["has_more"] as? Bool, true)
    }

    func testThePageBeforeAMessageContinuesWhereTheLastEnded() async throws {
        let answer = try await remote().thread("long-thread", limit: 50, before: items[1950].id.uuidString)
        XCTAssertEqual(ids(answer), items[1900..<1950].map(\.id.uuidString))
        XCTAssertEqual(answer["has_more"] as? Bool, true)
    }

    func testTheFirstPageEndsTheThread() async throws {
        let answer = try await remote().thread("long-thread", limit: 50, before: items[30].id.uuidString)
        XCTAssertEqual(ids(answer).count, 30)
        XCTAssertEqual(answer["has_more"] as? Bool, false)
    }

    func testAnUnknownBeforeAnswersNoItems() async throws {
        let answer = try await remote().thread("long-thread", limit: 50, before: UUID().uuidString)
        XCTAssertTrue(ids(answer).isEmpty)
        XCTAssertEqual(answer["has_more"] as? Bool, false)
    }

    func testAnUnknownThreadIsNotFound() async {
        do { _ = try await remote().thread("missing", limit: 50); XCTFail("expected an error") } catch {}
    }
}
