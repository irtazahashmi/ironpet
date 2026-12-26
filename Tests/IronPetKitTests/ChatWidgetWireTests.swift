import XCTest
@testable import IronPetKit

/// The widget on a chat message as a client reads it, and the click call.
final class ChatWidgetWireTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() { server.stop() }

    private func client() -> IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token) }

    // S12
    func testAnItemCarriesTheViewTitleAndRevisionAndNothingElse() throws {
        let json = #"{"id":"1","kind":"assistant","text":"Total: 3","widget":{"tree":{"type":"column","children":[{"type":"stat","label":"Total","value":"3"}]},"title":"Totals","revision":2}}"#
        let item = try WireJSON.makeDecoder().decode(RemoteChatItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.text, "Total: 3")
        XCTAssertEqual(item.row, .assistant("Total: 3"))
        XCTAssertEqual(item.widget?.title, "Totals")
        XCTAssertEqual(item.widget?.revision, 2)
        XCTAssertEqual(item.widget?.tree.children?.first?.value, "3")
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: WireJSON.makeEncoder().encode(item.widget)) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["tree", "title", "revision"], "no script and no data")
    }

    func testAnItemWithoutAWidgetOrWithOneThatCannotBeReadKeepsItsText() throws {
        for extra in ["", #","widget":"oops""#, #","widget":{"revision":"x"}"#, #","widget":null"#] {
            let json = #"{"id":"1","kind":"assistant","text":"Total: 3""# + extra + "}"
            let item = try WireJSON.makeDecoder().decode(RemoteChatItem.self, from: Data(json.utf8))
            XCTAssertEqual(item.row, .assistant("Total: 3"), extra)
            XCTAssertNil(item.widget, extra)
        }
    }

    func testTheClickPostsToTheItemsWidgetRouteAndDecodesTheAnswer() async throws {
        server.chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: DashboardNode(type: "text", text: "sorted"), title: "T", revision: 3),
                                                       effects: [RemoteDashboardEffect(kind: "open", value: "https://example.com")], problem: nil)
        let result = try await client().chatWidgetClick(thread: "th-1", item: "A1B2", handler: "h0", value: "true", revision: 2)
        XCTAssertEqual(result.widget.revision, 3)
        XCTAssertEqual(result.widget.tree.text, "sorted")
        XCTAssertEqual(result.effects, [RemoteDashboardEffect(kind: "open", value: "https://example.com")])
        XCTAssertNil(result.problem)
        let request = try XCTUnwrap(server.requests.last { $0.path == "/v1/chat/threads/th-1/items/A1B2/widget/click" })
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.json["handler"] as? String, "h0")
        XCTAssertEqual(request.json["value"] as? String, "true")
        XCTAssertEqual(request.json["revision"] as? Int, 2)
        XCTAssertEqual(APIPath.chatThreadItemWidgetClick("th-1", item: "A1B2"), "/v1/chat/threads/th-1/items/A1B2/widget/click")
    }

    func testAClickSendsNoValueUnlessGivenAndAStaleAnswerCarriesTheProblem() async throws {
        server.chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: DashboardNode(type: "text"), revision: 5), problem: "the widget changed; try again")
        let result = try await client().chatWidgetClick(thread: "th-1", item: "A1B2", handler: "h1", revision: 4)
        XCTAssertEqual(result.problem, "the widget changed; try again")
        XCTAssertEqual(result.widget.revision, 5)
        XCTAssertEqual(result.effects, [])
        XCTAssertNil(server.requests.last { $0.path.hasSuffix("/widget/click") }?.json["value"])
    }

    func testAnAnswerWithoutEffectsDecodes() throws {
        let json = #"{"widget":{"tree":{"type":"text"},"revision":1}}"#
        let result = try WireJSON.makeDecoder().decode(RemoteChatWidgetClick.self, from: Data(json.utf8))
        XCTAssertEqual(result.effects, [])
        XCTAssertNil(result.problem)
    }
}
