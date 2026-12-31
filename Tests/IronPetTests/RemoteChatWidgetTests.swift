@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// `POST /v1/chat/threads/:id/items/:item/widget/click` over a real listener, the way `dashboards.click` is tested.
@MainActor
final class RemoteChatWidgetTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var token = ""
    private var deliver: [(AgentEvent) -> Void] = []
    private var uploads: URL!
    private var previousThreads: URL!
    private var threads: URL!
    /// The thread the chat minted when the first message was sent.
    private var thread = "widget-route"
    private let script = """
    export default { view(ctx) {
      return Column([Toggle({label: 'Sort', value: ctx.data.sorted, onChange: v => ironpet.setData({sorted: v})}),
                     Button({label: 'Ask', onClick: () => ironpet.prompt('Show me the cheapest one')}),
                     Button({label: 'Open', onClick: () => ironpet.open('https://example.com/a')})]);
    } }
    """

    override func setUp() async throws {
        TestMemory.isolate()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-widget-route-\(UUID().uuidString)")
        ThreadStore.directory = threads
        uploads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-widget-files-\(UUID().uuidString)")
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = FileManager.default.temporaryDirectory
        deliver = []
        chat.turnRunner = { [unowned self] _, onEvent in deliver.append(onEvent) }
        h = RemoteServerHarness(chat: chat, uploads: uploads)
        try await h.start()
        token = try await h.pairDevice().token
    }

    override func tearDown() async throws {
        await h.stop()
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
        try? FileManager.default.removeItem(at: uploads)
    }

    private func shown() async throws -> (id: UUID, tree: [String: Any]) {
        XCTAssertEqual(chat.submitLocal("show", files: [], reply: nil), .sent)
        for _ in 0..<200 where deliver.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        thread = try XCTUnwrap(chat.threadID, "sending a message names the thread")
        deliver.last?(.session(thread))
        let id = try await h.api.chat.showWidget(agent: nil, script: script, data: ["sorted": false], text: "Sorted: no", title: "Sort").get()
        let message = try await h.request("GET", "/v1/chat/messages/\(id.uuidString)", token: token)
        XCTAssertEqual(message.status, 200)
        XCTAssertEqual(message.json["text"] as? String, "Sorted: no")
        let widget = try XCTUnwrap(message.json["widget"] as? [String: Any])
        return (id, widget)
    }

    private func handler(_ widget: [String: Any], child index: Int) throws -> String {
        let tree = try XCTUnwrap(widget["tree"] as? [String: Any])
        let children = try XCTUnwrap(tree["children"] as? [[String: Any]])
        return try XCTUnwrap(children[index]["action"] as? String)
    }

    private func click(_ id: UUID, _ body: [String: Any]) async throws -> RemoteReply {
        try await h.request("POST", "/v1/chat/threads/\(thread)/items/\(id.uuidString)/widget/click", token: token, body: body)
    }

    func testTheMessageCarriesTheViewAndNoScript() async throws {
        let (_, widget) = try await shown()
        XCTAssertEqual(Set(widget.keys), ["tree", "title", "revision"])
        XCTAssertEqual(widget["revision"] as? Int, 0)
        XCTAssertEqual(widget["title"] as? String, "Sort")
    }

    func testAClickRunsTheHandlerOnTheMacAndAnswersTheNewWidget() async throws {
        let (id, widget) = try await shown()
        let reply = try await click(id, ["handler": try handler(widget, child: 0), "value": "true", "revision": 0])
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        let answered = try XCTUnwrap(reply.json["widget"] as? [String: Any])
        XCTAssertEqual(answered["revision"] as? Int, 1)
        XCTAssertNil(reply.json["problem"])
        let tree = try XCTUnwrap(answered["tree"] as? [String: Any])
        let toggle = try XCTUnwrap((tree["children"] as? [[String: Any]])?.first)
        XCTAssertEqual(toggle["value"] as? String, "true")
        XCTAssertEqual(try chat.items.last { $0.widget != nil }?.widget?.revision, 1)
    }

    func testAStaleRevisionAnswersTheCurrentWidgetWithAProblem() async throws {
        let (id, widget) = try await shown()
        let toggle = try handler(widget, child: 0)
        _ = try await click(id, ["handler": toggle, "value": "true", "revision": 0])
        let stale = try await click(id, ["handler": toggle, "value": "false", "revision": 0])
        XCTAssertEqual(stale.status, 200)
        XCTAssertEqual(stale.json["problem"] as? String, "the widget changed; try again")
        XCTAssertEqual((stale.json["widget"] as? [String: Any])?["revision"] as? Int, 1)
    }

    func testAPromptIsTheDevicesMessageAndALinkIsAnEffect() async throws {
        let (id, widget) = try await shown()
        let ask = try await click(id, ["handler": try handler(widget, child: 1), "revision": 0])
        XCTAssertEqual(ask.status, 200)
        XCTAssertEqual(chat.queue.map(\.text), ["Show me the cheapest one"], "queued behind the running turn")
        XCTAssertEqual(chat.queue.first?.origin?.client, ChatOrigin.iosClient)
        let open = try await click(id, ["handler": try handler(widget, child: 2), "revision": 0])
        let effects = try XCTUnwrap(open.json["effects"] as? [[String: Any]])
        XCTAssertEqual(effects.first?["kind"] as? String, "open")
        XCTAssertEqual(effects.first?["value"] as? String, "https://example.com/a")
    }

    func testABadRequestAndAnUnknownItemAreRefused() async throws {
        let (id, _) = try await shown()
        let noHandler = try await click(id, ["revision": 0])
        XCTAssertEqual(noHandler.status, 400)
        let noRevision = try await click(id, ["handler": "h0"])
        XCTAssertEqual(noRevision.status, 400)
        let unknown = try await click(UUID(), ["handler": "h0", "revision": 0])
        XCTAssertEqual(unknown.status, 404)
        let missingThread = try await h.request("POST", "/v1/chat/threads/nope/items/\(id.uuidString)/widget/click", token: token, body: ["handler": "h0", "revision": 0])
        XCTAssertEqual(missingThread.status, 404)
        let noToken = try await h.request("POST", "/v1/chat/threads/\(thread)/items/\(id.uuidString)/widget/click", token: nil, body: ["handler": "h0", "revision": 0])
        XCTAssertEqual(noToken.status, 401)
    }

    func testTheRPCMethodRunsTheSameClick() async throws {
        let (id, widget) = try await shown()
        let result = try await h.api.chat.widgetClick(ChatWidgetClickCall(thread: thread, item: id.uuidString, handler: try handler(widget, child: 0), value: "true", revision: 0))
        XCTAssertEqual(result.widget.revision, 1)
        XCTAssertNil(result.problem)
    }
}
