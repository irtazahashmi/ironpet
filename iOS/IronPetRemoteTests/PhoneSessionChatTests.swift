import IronPetKit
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

    /// The agent reads no attachments yet, so the composer offers none, and a pasted or shared image attaches nothing.
    func testAPhoneSessionTakesNoAttachments() async throws {
        let chat = try makeAgent([]).phoneChat
        XCTAssertFalse(chat.canAttach)
        XCTAssertFalse(chat.hasSettings, "the agent has no chat options, so the menu offers no Chat settings")
        chat.attach(data: Data([1, 2, 3]), fileName: "a.txt", contentType: "text/plain")
        _ = await chat.attachPastedImage(Data([1, 2, 3]))
        await chat.attachPhotos([{ Data([1]) }])
        XCTAssertTrue(chat.attachments.isEmpty)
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
