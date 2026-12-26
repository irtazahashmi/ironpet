import XCTest
@testable import IronPetKit

private final class StubComposio: ComposioCalling, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [(tool: String, arguments: [String: Any])] = []
    var executeText = #"{"messages":[{"from":"Anna Berg","subject":"Budget","date":"today"}]}"#
    func call(_ tool: String, _ arguments: [String: Any]) async throws -> String {
        lock.lock(); calls.append((tool, arguments)); lock.unlock()
        switch tool {
        case "COMPOSIO_SEARCH_TOOLS":
            return #"""
            {"data":{"results":[{"primary_tool_slugs":["GMAIL_FETCH_EMAILS","GMAIL_SEND_EMAIL"],"related_tool_slugs":["SLACK_SEND_MESSAGE"]}],
             "tool_schemas":{
               "GMAIL_FETCH_EMAILS":{"toolkit":"gmail","description":"Fetch emails from the inbox. Filter by sender. Third sentence.","input_schema":{"type":"object","properties":{"query":{"type":"string"}},"required":[]}},
               "GMAIL_SEND_EMAIL":{"toolkit":"gmail","description":"Send an email.","input_schema":{"type":"object","properties":{"recipient_email":{"type":"string"},"max":{"type":"integer"}},"required":["recipient_email"]}},
               "SLACK_SEND_MESSAGE":{"toolkit":"slack","description":"Post a message.","input_schema":{"type":"object","properties":{}}}},
             "toolkit_connection_statuses":[{"toolkit":"gmail","has_active_connection":true},{"toolkit":"slack","has_active_connection":false}]}}
            """#
        case "COMPOSIO_GET_TOOL_SCHEMAS":
            let slug = ((arguments["tool_slugs"] as? [String]) ?? []).first ?? ""
            if slug == "GMAIL_SEND_EMAIL" {
                return #"{"data":{"tool_schemas":{"GMAIL_SEND_EMAIL":{"toolkit":"gmail","description":"Send an email.","input_schema":{"type":"object","properties":{"recipient_email":{"type":"string"},"max":{"type":"integer"}},"required":["recipient_email"]}}}}}"#
            }
            return #"{"data":{"tool_schemas":{}}}"#
        case "COMPOSIO_MULTI_EXECUTE_TOOL": return executeText
        default: return ""
        }
    }
}

private final class StubApprover: ComposioApprover, @unchecked Sendable {
    var answer: Bool
    private(set) var asked: [(title: String, detail: String, slugs: [String])] = []
    init(_ answer: Bool) { self.answer = answer }
    func approve(title: String, detail: String) async -> Bool { asked.append((title, detail, [])); return answer }
    func approve(title: String, detail: String, slugs: [String]) async -> Bool { asked.append((title, detail, slugs)); return answer }
}

/// The phone agent's three app tools over a fake Composio: the same names, arguments and answers as the Mac's.
final class ComposioToolsTests: XCTestCase {
    private let keys = FixedKey(key: "sk-ant")

    private func tool(_ name: String, _ composio: StubComposio, _ approver: StubApprover = StubApprover(true)) throws -> any AgentTool {
        try XCTUnwrap(ComposioTools.all(composio, approver: approver).first { $0.name == name })
    }

    private func object(_ text: String) throws -> [String: Any] { try XCTUnwrap(AppsAnswer.object(text)) }

    // S1
    func testTheToolsAreTheThreeAppToolsAndNoComposioOnes() {
        let names = ComposioTools.all(StubComposio(), approver: StubApprover(true)).map(\.name)
        XCTAssertEqual(names, ["apps_search", "apps_describe", "apps_call"])
        XCTAssertFalse(names.contains("composio_search") || names.contains("composio_run"))
    }

    // S2
    func testSearchSendsComposioSearchAndAnswersInTheMacsShape() async throws {
        let composio = StubComposio()
        let answer = try object(try await tool("apps_search", composio).run(["query": "today's emails from Anna"]))
        let call = try XCTUnwrap(composio.calls.first)
        XCTAssertEqual(call.tool, "COMPOSIO_SEARCH_TOOLS")
        XCTAssertEqual(((call.arguments["queries"] as? [[String: Any]])?.first)?["use_case"] as? String, "today's emails from Anna")
        let tools = try XCTUnwrap(answer["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["tool"] as? String }, ["composio/GMAIL_FETCH_EMAILS", "composio/GMAIL_SEND_EMAIL"],
                       "Slack is not connected, so its tool is left out")
        XCTAssertEqual(tools[0]["app"] as? String, "Gmail")
        XCTAssertEqual(tools[0]["summary"] as? String, "Fetch emails from the inbox. Filter by sender.")
        XCTAssertEqual(tools[0]["runsWithoutAsking"] as? Bool, true)
        XCTAssertEqual(tools[1]["runsWithoutAsking"] as? Bool, false)
        let required = try XCTUnwrap(tools[1]["required"] as? [[String: String]])
        XCTAssertEqual(required, [["name": "recipient_email", "type": "string"]])
        XCTAssertEqual(Set(tools[0].keys), ["tool", "app", "summary", "runsWithoutAsking", "required"])
        XCTAssertTrue((answer["message"] as? String)?.contains("Slack is not connected") ?? false)
    }

    func testSearchHonoursTheLimit() async throws {
        let answer = try object(try await tool("apps_search", StubComposio()).run(["query": "mail", "limit": 1]))
        XCTAssertEqual((answer["tools"] as? [Any])?.count, 1)
    }

    // S3
    func testDescribeReturnsTheSchemaFromGetToolSchemas() async throws {
        let composio = StubComposio()
        let text = try await tool("apps_describe", composio).run(["tool": "composio/GMAIL_SEND_EMAIL"])
        XCTAssertEqual(composio.calls.map(\.tool), ["COMPOSIO_GET_TOOL_SCHEMAS"])
        XCTAssertEqual(composio.calls[0].arguments["tool_slugs"] as? [String], ["GMAIL_SEND_EMAIL"])
        let answer = try object(text)
        XCTAssertEqual(answer["tool"] as? String, "composio/GMAIL_SEND_EMAIL")
        XCTAssertEqual(answer["app"] as? String, "Gmail")
        XCTAssertEqual(answer["runsWithoutAsking"] as? Bool, false)
        let schema = try XCTUnwrap(answer["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["recipient_email"])
    }

    func testDescribeRefusesAMalformedNameAndAnUnknownTool() async throws {
        let describe = try tool("apps_describe", StubComposio())
        do { _ = try await describe.run(["tool": "GMAIL_SEND_EMAIL"]); XCTFail("needs app/tool") } catch let error as AgentError {
            XCTAssertTrue(error.message.contains("app/tool"))
        }
        do { _ = try await describe.run(["tool": "composio/NOPE"]); XCTFail("unknown") } catch let error as AgentError {
            XCTAssertTrue(error.message.contains("NOPE"))
        }
    }

    // S4
    func testCallingASendAsksWithTheActionTheAppAndTheArgumentsAndADenyRunsNothing() async throws {
        let composio = StubComposio()
        let approver = StubApprover(false)
        let call = try tool("apps_call", composio, approver)
        let arguments: [String: Any] = ["tool": "composio/GMAIL_SEND_EMAIL", "arguments": ["recipient_email": "anna@example.com"]]
        let answer = try await call.run(arguments)
        XCTAssertEqual(answer, "The user declined, so nothing was run.")
        let asked = try XCTUnwrap(approver.asked.first)
        XCTAssertEqual(asked.title, "Run GMAIL_SEND_EMAIL (Gmail) in Composio?")
        XCTAssertTrue(asked.detail.contains("anna@example.com"))
        XCTAssertEqual(asked.slugs, ["GMAIL_SEND_EMAIL"])
        XCTAssertFalse(composio.calls.contains { $0.tool == "COMPOSIO_MULTI_EXECUTE_TOOL" })
        approver.answer = true
        _ = try await call.run(arguments)
        let run = try XCTUnwrap(composio.calls.last)
        XCTAssertEqual(run.tool, "COMPOSIO_MULTI_EXECUTE_TOOL")
        let sent = try XCTUnwrap((run.arguments["tools"] as? [[String: Any]])?.first)
        XCTAssertEqual(sent["tool_slug"] as? String, "GMAIL_SEND_EMAIL")
    }

    func testAReadRunsWithoutAsking() async throws {
        let composio = StubComposio()
        let approver = StubApprover(false)
        let text = try await tool("apps_call", composio, approver).run(["tool": "composio/GMAIL_FETCH_EMAILS", "arguments": ["query": "from:anna"]])
        XCTAssertTrue(approver.asked.isEmpty)
        XCTAssertTrue(text.contains("Anna Berg"))
    }

    func testWrongArgumentsNameTheFieldAndNothingIsSent() async throws {
        let composio = StubComposio()
        let approver = StubApprover(true)
        let call = try tool("apps_call", composio, approver)
        do {
            _ = try await call.run(["tool": "composio/GMAIL_SEND_EMAIL", "arguments": [String: Any]()])
            XCTFail("a missing field must throw")
        } catch let error as AgentError {
            XCTAssertTrue(error.message.contains("recipient_email is required"), error.message)
        }
        do {
            _ = try await call.run(["tool": "composio/GMAIL_SEND_EMAIL", "arguments": ["recipient_email": "a@b.c", "max": "five"]])
            XCTFail("a wrong type must throw")
        } catch let error as AgentError {
            XCTAssertTrue(error.message.contains("max: expected integer"), error.message)
        }
        XCTAssertTrue(approver.asked.isEmpty, "the check runs before the question")
        XCTAssertFalse(composio.calls.contains { $0.tool == "COMPOSIO_MULTI_EXECUTE_TOOL" })
    }

    func testFieldsKeepOnlyTheNamedFieldsAndALongResultCarriesACursor() async throws {
        let composio = StubComposio()
        let call = try tool("apps_call", composio)
        let kept = try await call.run(["tool": "composio/GMAIL_FETCH_EMAILS", "fields": ["subject"]])
        XCTAssertEqual(kept, #"{"messages":[{"subject":"Budget"}]}"#)
        composio.executeText = String(repeating: "x", count: ComposioTools.sizeLimit + 100)
        let first = try object(try await call.run(["tool": "composio/GMAIL_FETCH_EMAILS"]))
        XCTAssertEqual((first["result"] as? String)?.count, ComposioTools.sizeLimit)
        XCTAssertEqual(first["remaining"] as? Int, 100)
        let cursor = try XCTUnwrap(first["cursor"] as? String)
        let rest = try object(try await call.run(["cursor": cursor]))
        XCTAssertEqual((rest["result"] as? String)?.count, 100)
        XCTAssertNil(rest["cursor"])
        do { _ = try await call.run(["cursor": cursor]); XCTFail("a finished cursor is gone") } catch is AgentError {}
    }

    func testTheAgentSearchesThenReadsMailWithoutAskingAndAnswersFromIt() async throws {
        let composio = StubComposio()
        let approver = StubApprover(false)
        let search = AgentFixtures.anthropicToolCall(name: "apps_search", id: "toolu_1", arguments: [#"{"query":"#, #""emails from Anna today"}"#])
        let run = AgentFixtures.anthropicToolCall(name: "apps_call", id: "toolu_2",
                                                  arguments: [#"{"tool":"composio/GMAIL_FETCH_EMAILS","#, #""arguments":{"query":"from:anna newer_than:1d"}}"#])
        let transport = ScriptedTransport([search, run, AgentFixtures.anthropicText])
        let loop = AgentLoop(transport: transport, keys: keys, tools: ComposioTools.all(composio, approver: approver), system: "S")
        _ = try await loop.run("what did Anna email me today?", history: [], config: AgentConfig())
        XCTAssertEqual(composio.calls.map(\.tool), ["COMPOSIO_SEARCH_TOOLS", "COMPOSIO_GET_TOOL_SCHEMAS", "COMPOSIO_MULTI_EXECUTE_TOOL"])
        XCTAssertTrue(approver.asked.isEmpty, "reading mail runs without asking")
        let last = try transport.body(2)
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: last), as: UTF8.self).contains("Anna Berg"))
    }

    // S5
    func testTheSkillTextNamesTheNewTools() {
        let text = PhoneAgentPrompt.standaloneSystem(skills: [], name: "Ghost", apps: true)
        XCTAssertTrue(text.contains("apps_search") && text.contains("apps_call"))
        XCTAssertFalse(text.contains("composio_search") || text.contains("composio_run"))
    }
}
