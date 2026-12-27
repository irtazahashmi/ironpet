import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A reply's widget on the phone: which rows draw a card, what a click does, and how the card looks.
@MainActor
final class ChatWidgetTests: XCTestCase {
    var server: MockIronPetServer!
    private let tree = DashboardNode(type: "column", children: [DashboardNode(type: "toggle", label: "Fastest first", value: "false", action: "sort")])

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        server.chat = RemoteChatSnapshot(threadID: "th-w", title: "Widgets", items: [
            RemoteChatItem(id: "w-1", kind: "user", date: Date(timeIntervalSince1970: 1_700_000_000), origin: "ios", text: "Compare them"),
            RemoteChatItem(id: "w-2", kind: "assistant", date: Date(timeIntervalSince1970: 1_700_000_010), text: "Runners compared",
                           widget: RemoteChatWidget(tree: tree, title: "Runners", revision: 1)),
        ])
    }

    override func tearDown() { server.stop() }

    private func model() -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ChatModel(client: client, events: events, onUnauthorized: {})
    }

    private func loaded() async -> ChatModel {
        let model = model()
        await model.reload()
        return model
    }

    private func clicks() -> [MockIronPetServer.Recorded] { server.requests.filter { $0.path.hasSuffix("/widget/click") } }

    // S1
    func testAnAssistantItemWithAWidgetDrawsTheCardAndOthersDrawText() {
        let widget = RemoteChatWidget(tree: tree, revision: 0)
        XCTAssertEqual(ChatWidgetRows.widget(of: RemoteChatItem(id: "a", kind: "assistant", text: "t", widget: widget)), widget)
        XCTAssertNil(ChatWidgetRows.widget(of: RemoteChatItem(id: "b", kind: "assistant", text: "t")))
        XCTAssertNil(ChatWidgetRows.widget(of: RemoteChatItem(id: "c", kind: "user", text: "t", widget: widget)), "only a reply draws a card")
    }

    func testAnItemDecodesWithAValidWidgetAndKeepsItsTextWhenTheWidgetCannotBeRead() throws {
        let valid = #"{"id":"1","kind":"assistant","text":"T","widget":{"tree":{"type":"text","text":"x"},"title":"Tt","revision":3}}"#
        let broken = #"{"id":"2","kind":"assistant","text":"T","widget":{"tree":"nope","revision":"x"}}"#
        let plain = #"{"id":"3","kind":"assistant","text":"T"}"#
        let decoder = WireJSON.makeDecoder()
        let ok = try decoder.decode(RemoteChatItem.self, from: Data(valid.utf8))
        XCTAssertEqual(ok.widget?.revision, 3)
        XCTAssertNotNil(ChatWidgetRows.widget(of: ok))
        for json in [broken, plain] {
            let item = try decoder.decode(RemoteChatItem.self, from: Data(json.utf8))
            XCTAssertNil(ChatWidgetRows.widget(of: item))
            XCTAssertEqual(item.row, .assistant("T"), "the text bubble draws")
        }
    }

    // S5
    func testTheStepsOfTheWidgetToolsAreHiddenWithOrWithoutThePrefix() {
        func step(_ name: String?) -> RemoteChatItem { RemoteChatItem(id: "s", kind: "tool", text: "x", ok: true, run: name.map { ToolRun(name: $0) }) }
        XCTAssertTrue(ChatWidgetRows.hides(step("chat_widget_show")))
        XCTAssertTrue(ChatWidgetRows.hides(step("mcp__ironpet__chat_widget_show")))
        XCTAssertTrue(ChatWidgetRows.hides(step("chat_widget_guide")))
        XCTAssertTrue(ChatWidgetRows.hides(step("mcp__ironpet__chat_widget_guide")))
        XCTAssertFalse(ChatWidgetRows.hides(step("Bash")))
        XCTAssertFalse(ChatWidgetRows.hides(step(nil)))
        XCTAssertFalse(ChatWidgetRows.hides(RemoteChatItem(id: "f", kind: "tool", text: "x", ok: false, run: ToolRun(name: "chat_widget_show"))), "a failed step stays")
        XCTAssertFalse(ChatWidgetRows.hides(RemoteChatItem(id: "u", kind: "user", text: "x", run: ToolRun(name: "chat_widget_show"))), "only a tool step")
    }

    // S2
    func testAToggleSendsTheClickAndReplacesTheWidgetWithTheAnswer() async {
        let model = await loaded()
        server.chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: DashboardNode(type: "text", text: "sorted"), title: "Runners", revision: 2))
        await model.widgetTap(item: "w-2", handler: "sort", value: "true")
        XCTAssertEqual(clicks().count, 1)
        XCTAssertEqual(clicks().first?.path, "/v1/chat/threads/th-w/items/w-2/widget/click")
        XCTAssertEqual(clicks().first?.json["handler"] as? String, "sort")
        XCTAssertEqual(clicks().first?.json["value"] as? String, "true")
        XCTAssertEqual(clicks().first?.json["revision"] as? Int, 1)
        XCTAssertEqual(model.items.last?.widget?.revision, 2)
        XCTAssertEqual(model.items.last?.widget?.tree.text, "sorted")
        XCTAssertNil(model.widgetNotices["w-2"])
    }

    func testAProblemShowsAsACaptionAndTheOpenEffectOpensTheLink() async {
        let model = await loaded()
        var opened: [URL] = []
        model.openWidgetLink = { opened.append($0) }
        server.chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: tree, revision: 1), problem: "This widget changed. Look again.")
        await model.widgetTap(item: "w-2", handler: "sort", value: "true")
        XCTAssertEqual(model.widgetNotices["w-2"], "This widget changed. Look again.")
        XCTAssertTrue(opened.isEmpty)

        server.chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: tree, revision: 1),
                                                       effects: [RemoteDashboardEffect(kind: "open", value: "https://example.com/docs"),
                                                                 RemoteDashboardEffect(kind: "open", value: "file:///etc/hosts")])
        await model.widgetTap(item: "w-2", handler: "go")
        XCTAssertEqual(opened, [URL(string: "https://example.com/docs")!], "only a web link opens")
        XCTAssertNil(model.widgetNotices["w-2"], "a click that works clears the caption")
    }

    // S3
    func testAPromptButtonMakesOneClickCallAndNoSendFromThePhone() async {
        let model = await loaded()
        await model.widgetTap(item: "w-2", handler: "ask")
        XCTAssertEqual(clicks().count, 1)
        XCTAssertFalse(server.requests.contains { $0.method == "POST" && $0.path.hasSuffix("/messages") }, "the Mac sends the prompt")
    }

    func testAFieldValueGoesThroughTheClickAndASecretDoesNot() async {
        let model = await loaded()
        await model.widgetTap(item: "w-2", event: DashboardValueEvent(action: "q", value: "abc"))
        await model.widgetTap(item: "w-2", event: DashboardValueEvent(action: "pw", value: "secret", isSubmit: true, isSecret: true))
        XCTAssertEqual(clicks().count, 1)
        XCTAssertEqual(clicks().first?.json["value"] as? String, "abc")
    }

    // S4
    func testAnUpdatedItemFromTheMacRedrawsTheCardWithTheNewRevision() async {
        let model = await loaded()
        XCTAssertEqual(model.items.last?.widget?.revision, 1)
        var changed = server.chat
        changed.items[1].widget = RemoteChatWidget(tree: DashboardNode(type: "text", text: "from another device"), title: "Runners", revision: 4)
        server.chat = changed
        await model.reload()
        XCTAssertEqual(model.items.last?.widget?.revision, 4)
        XCTAssertEqual(model.items.last?.widget?.tree.text, "from another device")
        XCTAssertEqual(model.items.count, 2, "the message is replaced, not added")
    }

    // S6
    func testTheCardDrawsInLightAndDarkAtTheLargestTextSize() throws {
        let widget = DemoData.comparisonWidget(sortedBySpeed: false, revision: 0)
        let directory = ProcessInfo.processInfo.environment["WIDGET_SHOTS_DIR"]
        for (name, scheme, size) in [("light", ColorScheme.light, DynamicTypeSize.large), ("dark", .dark, .large), ("largest", .light, .accessibility3)] {
            let card = ChatWidgetCard(itemID: "demo", widget: widget)
                .frame(width: 360).padding(12)
                .background(Color(uiColor: .systemBackground))
                .environment(\.colorScheme, scheme).dynamicTypeSize(size)
            // A hosting controller in a window draws the controls UIKit backs (the toggle, the table), which ImageRenderer leaves blank.
            let controller = UIHostingController(rootView: card)
            controller.safeAreaRegions = []
            controller.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            let fitted = controller.sizeThatFits(in: CGSize(width: 384, height: 2000))
            let window = UIWindow(frame: CGRect(origin: .zero, size: fitted))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(size: fitted).image { _ in controller.view.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            XCTAssertGreaterThan(image.size.height, 100, name)
            if let directory, let data = image.pngData() { try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("widget-\(name).png")) }
        }
    }

    func testTheDemoChatHasOneSampleWidgetReplyAndItsToggleSortsTheTable() throws {
        let widgets = DemoData.chat(now: Date()).items.compactMap(\.widget)
        XCTAssertEqual(widgets.count, 1)
        let sorted = DemoData.comparisonWidget(sortedBySpeed: true, revision: 1)
        XCTAssertEqual(sorted.tree.children?.last?.rows?.first?.first, "Vitest")
        XCTAssertEqual(widgets[0].tree.children?.first?.type, "toggle")
    }
}
