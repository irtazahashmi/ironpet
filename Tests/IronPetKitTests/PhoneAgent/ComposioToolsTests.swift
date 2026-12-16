import XCTest
@testable import IronPetKit

private final class StubComposio: ComposioCalling, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(tool: String, arguments: [String: Any])] = []
    func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
        lock.lock(); calls.append((tool, arguments)); lock.unlock()
        switch tool {
        case "COMPOSIO_SEARCH_TOOLS": return #"{"tools":[{"tool_slug":"GMAIL_FETCH_EMAILS"},{"tool_slug":"GMAIL_SEND_EMAIL"}]}"#
        case "COMPOSIO_MULTI_EXECUTE_TOOL": return #"{"messages":[{"from":"Anna Berg","subject":"Budget","date":"today"}]}"#
        default: return ""
        }
    }
}

private final class StubApprover: ComposioApprover, @unchecked Sendable {
    var answer: Bool
    private(set) var asked: [String] = []
    init(_ answer: Bool) { self.answer = answer }
    func approve(title: String, detail: String) async -> Bool { asked.append(title); return answer }
}

private final class SlugApprover: ComposioApprover, @unchecked Sendable {
    private(set) var slugs: [String] = []
    func approve(title: String, detail: String) async -> Bool { false }
    func approve(title: String, detail: String, slugs: [String]) async -> Bool { self.slugs = slugs; return true }
}

/// S5: with Gmail connected through Composio, "what did Anna email me today?" is answered from the mail, with no computer involved.
final class ComposioToolsTests: XCTestCase {
    private let keys = FixedKey(key: "sk-ant")

    func testTheAgentSearchesThenReadsMailWithoutAskingAndAnswersFromIt() async throws {
        let composio = StubComposio()
        let approver = StubApprover(false)
        let search = AgentFixtures.anthropicToolCall(name: "composio_search", id: "toolu_1", arguments: [#"{"use_case":"#, #""emails from Anna today"}"#])
        let run = AgentFixtures.anthropicToolCall(name: "composio_run", id: "toolu_2",
                                                  arguments: [#"{"tools":[{"tool_slug":"GMAIL_FETCH_EMAILS","#, #""arguments":{"query":"from:anna newer_than:1d"}}]}"#])
        let transport = ScriptedTransport([search, run, AgentFixtures.anthropicText])
        let loop = AgentLoop(transport: transport, keys: keys, tools: ComposioTools.all(composio, approver: approver), system: "S")
        _ = try await loop.run("what did Anna email me today?", history: [], config: AgentConfig())
        XCTAssertEqual(composio.calls.map(\.tool), ["COMPOSIO_SEARCH_TOOLS", "COMPOSIO_MULTI_EXECUTE_TOOL"])
        XCTAssertTrue(approver.asked.isEmpty, "reading mail runs without asking")
        // The mail went back to the model as the tool result, in the request after the call.
        let last = try transport.body(2)
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: last), as: UTF8.self).contains("Anna Berg"))
    }

    func testSendingAskedFirstAndADeclineRunsNothing() async throws {
        let composio = StubComposio()
        let approver = StubApprover(false)
        let tool = try XCTUnwrap(ComposioTools.all(composio, approver: approver).first { $0.name == "composio_run" })
        do {
            _ = try await tool.run(["tools": [["tool_slug": "GMAIL_SEND_EMAIL", "arguments": ["to": "anna@example.com"]]]])
            XCTFail("a declined send must throw")
        } catch let error as AgentError {
            XCTAssertTrue(error.message.contains("declined"))
        }
        XCTAssertEqual(approver.asked, ["Run GMAIL_SEND_EMAIL in Composio?"])
        XCTAssertTrue(composio.calls.isEmpty)
        approver.answer = true
        _ = try await tool.run(["tools": [["tool_slug": "GMAIL_SEND_EMAIL", "arguments": ["to": "anna@example.com"]]]])
        XCTAssertEqual(composio.calls.map(\.tool), ["COMPOSIO_MULTI_EXECUTE_TOOL"])
    }

    func testAnActionWithoutASlugIsRefused() async throws {
        let tool = try XCTUnwrap(ComposioTools.all(StubComposio(), approver: StubApprover(true)).first { $0.name == "composio_run" })
        do { _ = try await tool.run(["tools": [["arguments": [:]]]]); XCTFail("needs a slug") } catch is AgentError {}
    }

    func testTheApproverGetsTheSlugsOfTheCall() async throws {
        let approver = SlugApprover()
        let tool = try XCTUnwrap(ComposioTools.all(StubComposio(), approver: approver).first { $0.name == "composio_run" })
        _ = try await tool.run(["tools": [["tool_slug": "GMAIL_SEND_EMAIL"], ["tool_slug": "SLACK_SEND_MESSAGE"]]])
        XCTAssertEqual(approver.slugs, ["GMAIL_SEND_EMAIL", "SLACK_SEND_MESSAGE"])
    }
}
