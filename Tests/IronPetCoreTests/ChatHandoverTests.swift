import XCTest
@testable import IronPetCore

/// S40, S41 and the session part of S42: the prompt, the saved item, and the queue, with a stub turn runner that records the prompts.
@MainActor
final class ChatHandoverTests: XCTestCase {
    private let handover = ChatHandover(reason: "needs an answer", note: "opened Safari")
    private let terminal = FrontSelection.handover(text: nil, appName: "Terminal", windowTitle: "build", note: nil)

    // S40
    func testOutgoingPromptUsesTheHandoverPromptAndNotTheLookingAtLine() async {
        let prompt = ChatSession.outgoingPrompt(text: "Why did it fail?", reply: nil, selection: terminal, handover: handover)
        XCTAssertEqual(prompt, DesktopHandoverPrompt.build(words: "Why did it fail?", reason: "needs an answer", note: "opened Safari", selection: terminal))
        XCTAssertFalse(prompt.contains("The user was looking at Terminal.\n"), prompt)
        XCTAssertEqual(ChatSession.outgoingPrompt(text: "Why", reply: nil, selection: terminal), FrontSelection.prompt(terminal!, text: "Why"))
        XCTAssertEqual(ChatSession.outgoingPrompt(text: "Why", reply: nil, selection: nil), "Why")
    }

    func testAJobMessageUsesIt() async {
        XCTAssertTrue(ChatSession.jobMessage("Why", reply: nil, files: [], selection: nil, handover: handover).hasPrefix(DesktopHandoverPrompt.marker))
    }

    // S41
    func testTheHandoverSurvivesEncodingAndOlderJSONHasNone() async throws {
        let item = ChatSession.Item(kind: .user("check my email"), handover: handover)
        XCTAssertTrue(item.isFromHelper)
        let back = try JSONDecoder().decode(ChatSession.Item.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(back.handover, handover)
        XCTAssertTrue(back.isFromHelper)

        let old = ChatSession.Item(kind: .user("hello"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json.removeValue(forKey: "handover")
        let decoded = try JSONDecoder().decode(ChatSession.Item.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.handover)
        XCTAssertFalse(decoded.isFromHelper)
    }

    func testARequestKeepsItThroughJSON() async throws {
        let request = SendChatRequest(text: "hi", spoken: true, handover: handover)
        XCTAssertEqual(try JSONDecoder().decode(SendChatRequest.self, from: JSONEncoder().encode(request)).handover, handover)
        let older = try JSONDecoder().decode(SendChatRequest.self, from: Data(#"{"text":"hi","files":[],"uploads":[]}"#.utf8))
        XCTAssertNil(older.handover)
    }

    // S42, the session part
    private func session(_ prompts: Box) -> ChatSession {
        let session = ChatSession(restore: false)
        session.workspace = FileManager.default.temporaryDirectory
        session.turnRunner = { turn, _ in prompts.values.append(turn.prompt) }
        return session
    }

    private final class Box { var values: [String] = [] }

    private func wait(_ box: Box, _ count: Int) async throws {
        let end = Date().addingTimeInterval(5)
        while box.values.count < count, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testAHandedOverMessageStoresTheWordsAndSendsTheHandoverPrompt() async throws {
        let box = Box()
        let chat = session(box)
        XCTAssertEqual(chat.submitLocal("Why did it fail?", files: [], reply: nil, selection: terminal, spoken: true, handover: handover), .sent)
        try await wait(box, 1)
        let user = try XCTUnwrap(chat.items.first { if case .user = $0.kind { true } else { false } })
        XCTAssertEqual(user.kind, .user("Why did it fail?"))
        XCTAssertEqual(user.handover, handover)
        XCTAssertTrue(try XCTUnwrap(box.values.first).contains(DesktopHandoverPrompt.build(words: "Why did it fail?", reason: "needs an answer", note: "opened Safari", selection: terminal)), box.values.first ?? "")
    }

    func testAQueuedHandoverIsSentOnItsOwnWithItsMarker() async throws {
        let box = Box()
        let chat = session(box)
        XCTAssertEqual(chat.submitLocal("first", files: [], reply: nil), .sent)
        try await wait(box, 1)
        XCTAssertEqual(chat.submitLocal("second typed", files: [], reply: nil), .queued)
        XCTAssertEqual(chat.submitLocal("what is this", files: [], reply: nil, spoken: true, handover: handover), .queued)
        XCTAssertEqual(chat.queue.map(\.text), ["second typed", "what is this"])
        XCTAssertEqual(chat.queue.map { $0.handover != nil }, [false, true])
    }
}
