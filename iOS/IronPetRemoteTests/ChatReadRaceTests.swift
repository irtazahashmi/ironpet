import XCTest
import IronPetKit
@testable import IronPetRemote

/// Answers `GET /v1/chat/current` only when the test releases it, so a test decides in which order the answers arrive.
final class HeldChatProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var held: [HeldChatProtocol] = []
    nonisolated(unsafe) static var requests = 0
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.held.append(self); Self.requests += 1; Self.lock.unlock()
    }
    override func stopLoading() {}

    static func release(_ index: Int, _ snapshot: RemoteChatSnapshot) {
        lock.lock(); let one = held[index]; lock.unlock()
        let body = (try? WireJSON.makeEncoder().encode(snapshot)) ?? Data()
        let response = HTTPURLResponse(url: one.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "ETag": "\"e\(index)\""])!
        one.client?.urlProtocol(one, didReceive: response, cacheStoragePolicy: .notAllowed)
        one.client?.urlProtocol(one, didLoad: body)
        one.client?.urlProtocolDidFinishLoading(one)
    }
    static func reset() { lock.lock(); held = []; requests = 0; lock.unlock() }
    static var count: Int { lock.lock(); defer { lock.unlock() }; return held.count }
}

/// Answers to reads of the newest page that arrive in another order than the Mac built them, with events in between.
@MainActor
final class ChatReadRaceTests: XCTestCase {
    private func item(_ id: String, _ kind: String, _ n: Int) -> RemoteChatItem {
        RemoteChatItem(id: id, kind: kind, date: Date(timeIntervalSince1970: 1_000_000 + Double(n)), order: Int64(n), text: id)
    }

    private func poll(_ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func model() -> ChatModel {
        HeldChatProtocol.reset()
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "t", protocolClasses: [HeldChatProtocol.self])
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ChatModel(client: client, events: events, onUnauthorized: {})
    }

    private func page(_ ids: Range<Int>) -> RemoteChatSnapshot {
        RemoteChatSnapshot(items: ids.map { item("m-\($0)", "user", $0) })
    }

    // S1: read A starts before an automation turn, the turn's events are applied, then A answers. The turn stays on screen.
    func testAnAnswerBuiltBeforeAnAutomationTurnDoesNotTakeItOffTheTranscript() async {
        let model = model()
        let first = Task { await model.refresh() }
        await poll { HeldChatProtocol.count == 1 }
        HeldChatProtocol.release(0, page(1..<51))
        await first.value
        XCTAssertEqual(model.items.last?.id, "m-50")

        let slow = Task { await model.refresh() }
        await poll { HeldChatProtocol.count == 2 }
        let notice = item("n-1", "notice", 100), reply = item("r-1", "assistant", 101)
        await model.handle(RemoteEvent(seq: 1, kind: RemoteEvent.chatItem, id: notice.id, item: notice))
        await model.handle(RemoteEvent(seq: 2, kind: RemoteEvent.chatItem, id: reply.id, item: reply))
        XCTAssertEqual(model.items.suffix(2).map(\.id), ["n-1", "r-1"])

        HeldChatProtocol.release(1, page(1..<51))
        await slow.value
        XCTAssertEqual(model.items.suffix(2).map(\.id), ["n-1", "r-1"], "the answer built before the turn did not remove it")
    }

    // S1: two reads in flight and the older one answers last. What the newer one showed stays.
    func testTheOlderOfTwoReadsAnsweringLastDoesNotReplaceTheNewerAnswer() async {
        let model = model()
        let first = Task { await model.refresh() }
        await poll { HeldChatProtocol.count == 1 }
        HeldChatProtocol.release(0, page(1..<51))
        await first.value

        let older = Task { await model.refresh() }
        await poll { HeldChatProtocol.count == 2 }
        let newer = Task { await model.refresh() }
        await poll { HeldChatProtocol.count == 3 }
        var withTurn = page(1..<51)
        withTurn.items += [item("n-1", "notice", 100), item("r-1", "assistant", 101)]
        HeldChatProtocol.release(2, withTurn)
        await newer.value
        XCTAssertEqual(model.items.last?.id, "r-1")
        HeldChatProtocol.release(1, page(1..<51))
        await older.value
        XCTAssertEqual(model.items.suffix(2).map(\.id), ["n-1", "r-1"], "the older answer is dropped")
    }
}
