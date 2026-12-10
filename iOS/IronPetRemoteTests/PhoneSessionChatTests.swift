import IronPetKit
import UIKit
import XCTest
@testable import IronPetRemote

/// #710: a phone session runs the same `ChatModel` a computer's session does, over the phone's own agent.
@MainActor
final class PhoneSessionChatTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        let name = "phone-session-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private static func textStream(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
        return """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"claude-sonnet-5-5","stop_reason":null}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\(escaped)"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":12}}

        event: message_stop
        data: {"type":"message_stop"}

        """
    }

    private static func toolStream(name: String, arguments: String) -> String {
        let escaped = arguments.replacingOccurrences(of: "\"", with: "\\\"")
        return """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_2","type":"message","role":"assistant","content":[],"model":"claude-sonnet-5-5","stop_reason":null}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_01","name":"\(name)","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\(escaped)"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":12}}

        event: message_stop
        data: {"type":"message_stop"}

        """
    }

    private func makeAgent(_ answers: [String]) throws -> StandaloneAgentModel {
        let keys = MemoryAgentKeyStore()
        try keys.setKey("sk-ant", for: .anthropic)
        let agent = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory,
                                         transport: ScriptedAgentTransport(answers))
        agent.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        return agent
    }

    private func wait(_ what: String, until condition: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// S1: the phone's lines are the items a computer's chat has: a user message from this phone with a time, the reply, and each tool
    /// call as its own tool item, which the shared transcript folds into "Ran N commands".
    func testAPhoneSessionReadsAsTheItemsOfAComputerSession() async throws {
        let agent = try makeAgent([Self.toolStream(name: "inbox_list", arguments: "{}"), Self.textStream("You have **nothing** left.")])
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        chat.draft = "What is in my inbox?"
        await chat.send()
        try await wait("the reply") { chat.items.last?.kind == "assistant" && chat.items.last?.text == "You have **nothing** left." && !chat.running }

        XCTAssertEqual(chat.items.map(\.kind), ["user", "tool", "assistant"])
        let user = try XCTUnwrap(chat.items.first)
        XCTAssertEqual(user.text, "What is in my inbox?")
        XCTAssertNotNil(user.date, "the time line under the bubble needs a time")
        XCTAssertEqual(user.sender?.name, PhoneDeviceName().current, "the device line names this phone")
        XCTAssertEqual(chat.items[1].text, PhoneChatMessage.toolLabel("inbox_list"))
        XCTAssertEqual(chat.sessionDevice?.name, PhoneDeviceName().current)
    }

    /// Moved from PhoneSessionChatUITests. A phone session's tool lines are labels such as "Reading memory", not commands, so the folded
    /// row counts tools, and the three lines fold into one row.
    func testAPhoneSessionsToolLabelsFoldIntoOneUsedNToolsRow() {
        func tool(_ id: String, _ text: String) -> RemoteChatItem { RemoteChatItem(id: id, kind: "tool", date: Date(), text: text, ok: true) }
        let steps = [tool("t1", "Reading memory"), tool("t2", "Reading the inbox"), tool("t3", "Working")]
        XCTAssertEqual(ChatToolSteps.header(steps, expanded: false), "Used 3 tools")
        let groups = RemoteTranscriptGroup.make([RemoteChatItem(id: "u", kind: "user", date: Date(), text: "Check the build")] + steps
                                                + [RemoteChatItem(id: "a", kind: "assistant", date: Date(), text: "The build is green.")])
        XCTAssertEqual(groups.map(\.id), ["u", "t1", "a"], "no row of its own for each tool call")
    }

    /// S3: markdown reaches the shared row as the agent wrote it, so it renders as in a computer's session.
    func testMarkdownAndLinksArriveUnchanged() async throws {
        let reply = "See [the docs](https://example.com/auth) and `login()`.\n\n1. One\n2. Two"
        let agent = try makeAgent([Self.textStream(reply)])
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        await chat.sendPrompt("Where are the docs?")
        try await wait("the reply") { chat.items.last?.text == reply && !chat.running }
        XCTAssertEqual(chat.items.last?.kind, "assistant")
    }

    private nonisolated static func jpeg(side: Int = 64) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    /// S4: the composer offers photos, and nothing else. A pasted or picked image attaches, and a file that is not an image does not.
    func testAPhoneSessionTakesPhotosAndNoOtherFiles() async throws {
        let chat = try makeAgent([]).phoneChat
        XCTAssertTrue(chat.canAttach, "the attach button shows")
        XCTAssertFalse(chat.canAttachFiles, "its menu has no File item")
        XCTAssertFalse(chat.hasSettings, "the agent has no chat options, so the menu offers no Chat settings")
        chat.attach(data: Data([1, 2, 3]), fileName: "a.txt", contentType: "text/plain")
        XCTAssertTrue(chat.attachments.isEmpty)
        XCTAssertNotNil(chat.errorMessage)
        _ = await chat.attachPastedImage(Self.jpeg())
        await chat.attachPhotos([{ Self.jpeg() }])
        XCTAssertEqual(chat.attachments.count, 2)
    }

    /// S1: a photo attached in the composer is shown in the transcript before the message, reaches the model with the text, and
    /// opens from the phone's own store.
    func testAPhotoGoesToTheModelWithTheTextAndShowsInTheTranscript() async throws {
        let transport = ScriptedAgentTransport([Self.textStream("A teal square.")])
        let keys = MemoryAgentKeyStore()
        try keys.setKey("sk-ant", for: .anthropic)
        let agent = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory, transport: transport)
        agent.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        _ = await chat.attachPastedImage(Self.jpeg())
        chat.draft = "What colour is this?"
        await chat.send()
        try await wait("the reply") { chat.items.last?.text == "A teal square." && !chat.running }

        XCTAssertEqual(chat.items.map(\.kind), ["screenshot", "user", "assistant"], "the photo comes first, as on the Mac")
        XCTAssertEqual(chat.items[0].isImage, true)
        let content = try XCTUnwrap((try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].body) as? [String: Any])["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"], "the request carries the image block with the text")
        XCTAssertEqual(content[1]["text"] as? String, "What colour is this?")
        let image = try await chat.images.data(for: chat.items[0].id).get()
        XCTAssertNotNil(UIImage(data: image), "the transcript can open the photo")
    }

    /// A photo sent with no words still sends, with the words the Mac uses for it.
    func testAPhotoWithNoTextStillSends() async throws {
        let agent = try makeAgent([Self.textStream("Done.")])
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        _ = await chat.attachPastedImage(Self.jpeg())
        await chat.send()
        try await wait("the reply") { chat.items.last?.text == "Done." && !chat.running }
        XCTAssertEqual(chat.items.first { $0.kind == "user" }?.text, "Help me with the attached photo.")
    }

    /// S5: the photo is still on the line after the app restarts, and the next turn sends it again with the new text.
    func testAReopenedConversationKeepsItsPhotoAndSendsLaterTurns() async throws {
        let first = try makeAgent([Self.textStream("A teal square.")])
        let chat = first.phoneChat
        chat.start()
        _ = await chat.attachPastedImage(Self.jpeg())
        chat.draft = "What colour is this?"
        await chat.send()
        try await wait("the reply") { chat.items.last?.text == "A teal square." && !chat.running }
        chat.stop()

        let transport = ScriptedAgentTransport([Self.textStream("Still teal.")])
        let keys = MemoryAgentKeyStore()
        try keys.setKey("sk-ant", for: .anthropic)
        let second = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory, transport: transport)
        second.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        let reopened = second.phoneChat
        reopened.start()
        defer { reopened.stop() }
        try await wait("the stored lines") { reopened.items.count == 3 }
        XCTAssertEqual(reopened.items.map(\.kind), ["screenshot", "user", "assistant"])
        let image = try await reopened.images.data(for: reopened.items[0].id).get()
        XCTAssertNotNil(UIImage(data: image), "the stored photo opens")

        reopened.draft = "And now?"
        await reopened.send()
        try await wait("the second reply") { reopened.items.last?.text == "Still teal." && !reopened.running }
        let messages = try XCTUnwrap((try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].body) as? [String: Any])["messages"] as? [[String: Any]]))
        let firstTurn = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertEqual(firstTurn.map { $0["type"] as? String }, ["image", "text"], "the earlier photo goes with the history")
    }

    /// A photo that is too large or not a JPEG is converted before the model sees it.
    func testALargePhotoIsShrunkBeforeItIsKept() async throws {
        let agent = try makeAgent([])
        _ = agent.phoneChat
        let server = try XCTUnwrap(agent.chatServer)
        let url = server.baseURL.appendingPathComponent("v1/uploads")
        // A type the providers refuse goes through the same conversion as an oversized photo.
        let answer = server.respond(method: "POST", url: url, body: Self.jpeg(side: 3000), headers: ["content-type": "image/heic", "x-file-name": "big.heic"])
        XCTAssertEqual(answer.status, 200)
        XCTAssertNotNil((try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any])?["id"])
        let text = server.respond(method: "POST", url: url, body: Data("x".utf8), headers: ["content-type": "text/plain"])
        XCTAssertEqual(text.status, 415, "other files are refused")
    }

    /// A new chat from the shared menu starts a new conversation of the phone's agent and clears the transcript.
    func testANewChatClearsTheTranscript() async throws {
        let agent = try makeAgent([Self.textStream("Hello.")])
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        await chat.sendPrompt("Hi")
        try await wait("the reply") { chat.items.count == 2 && !chat.running }
        let before = agent.conversationID
        let started = await chat.newChat()
        XCTAssertTrue(started)
        try await wait("the empty transcript") { chat.items.isEmpty }
        XCTAssertNotEqual(agent.conversationID, before)
    }

    /// Without a key the chat says so in the notice the shared screen shows, and a send shows the agent's error as an error row.
    func testAPhoneWithoutAKeyShowsTheNoticeAndAnError() async throws {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let chat = agent.phoneChat
        chat.start()
        defer { chat.stop() }
        try await wait("the notice") { chat.snapshot?.notice != nil }
        await chat.sendPrompt("Hi")
        try await wait("the error") { chat.items.contains { $0.kind == "error" } }
    }
}
