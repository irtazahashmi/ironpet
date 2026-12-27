import XCTest
@testable import IronPetCore
@testable import IronPetKit

/// The word list tools of the IronPet MCP server, the spoken marker and where the word list text goes (#980).
@MainActor
final class WordListAgentToolsTests: XCTestCase {
    private var list: WordListStore!

    override func setUp() async throws {
        list = WordListStore(database: try Database(path: nil, migrations: AppMigrations.all))
    }

    private func call(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]])
        let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, wordList: list)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(reply)")
        let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        if result["isError"] as? Bool == true { throw WordListMCP.Failure(message: content) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
    }

    // S1
    func testAnAgentAddsATermWithItsMisheardFormAndTheSourceAgent() async throws {
        _ = try await call("word_list_add", ["term": "IronPet", "heard_as": "iron pad"])
        XCTAssertEqual(list.terms.map(\.term), ["IronPet"])
        XCTAssertEqual(list.terms.first?.misheard, ["iron pad"])
        XCTAssertEqual(list.terms.first?.source, .agent)
    }

    // S2
    func testATermMatchesIgnoringCaseAndAMisheardFormIsNotAddedTwice() async throws {
        _ = try await call("word_list_add", ["term": "IronPet", "heard_as": "iron pad"])
        let again = try await call("word_list_add", ["term": "ironpet", "heard_as": "Iron Pad"])
        _ = try await call("word_list_add", ["term": "IRONPET", "heard_as": "iron pet"])
        XCTAssertEqual(list.terms.count, 1)
        XCTAssertEqual(list.terms.first?.term, "IronPet", "an agent does not respell an entry")
        XCTAssertEqual(list.terms.first?.misheard, ["iron pad", "iron pet"])
        XCTAssertEqual(again["misheard"] as? [String], ["iron pad"])
    }

    func testAnAgentAddingToAnEntryTheUserMadeLeavesItsSourceAlone() async throws {
        list.add("Langfuse", misheard: ["length fuse"])
        _ = try await call("word_list_add", ["term": "langfuse", "heard_as": "length views"])
        XCTAssertEqual(list.terms.first?.source, .hand)
        XCTAssertEqual(list.terms.first?.misheard, ["length fuse", "length views"])
    }

    func testAMissingArgumentIsAnError() async throws {
        for arguments in [["term": "IronPet"], ["heard_as": "iron pad"], ["term": " ", "heard_as": "iron pad"]] {
            do { _ = try await call("word_list_add", arguments); XCTFail("\(arguments) should fail") } catch {}
        }
        XCTAssertTrue(list.terms.isEmpty)
    }

    // S3
    func testListingGivesEveryTermWithItsMisheardForms() async throws {
        list.add("Langfuse", misheard: ["length fuse", "length views"])
        _ = try await call("word_list_add", ["term": "IronPet", "heard_as": "iron pad"])
        let answer = try await call("word_list_list", [:])
        let words = try XCTUnwrap(answer["words"] as? [[String: Any]])
        XCTAssertEqual(words.compactMap { $0["term"] as? String }.sorted(), ["IronPet", "Langfuse"])
        XCTAssertEqual(words.first { $0["term"] as? String == "Langfuse" }?["misheard"] as? [String], ["length fuse", "length views"])
        XCTAssertEqual(words.first { $0["term"] as? String == "IronPet" }?["source"] as? String, "agent")
    }

    // S4
    func testBothToolsAreListedExactlyOnce() async throws {
        let names = MCPEndpoint.tools.compactMap { $0["name"] as? String }
        for name in ["word_list_add", "word_list_list"] { XCTAssertEqual(names.filter { $0 == name }.count, 1, name) }
        XCTAssertEqual(Set(names).count, names.count, "no tool name appears twice")
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let (_, data) = await MCPEndpoint.handle(body, automations: nil, tasks: nil, wordList: list)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let listed = (try XCTUnwrap((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])).compactMap { $0["name"] as? String }
        for name in ["word_list_add", "word_list_list"] { XCTAssertEqual(listed.filter { $0 == name }.count, 1, name) }
    }

    func testAnAgentMayUseThemWithoutAskingTheUser() {
        for name in ["word_list_add", "word_list_list"] { XCTAssertTrue(ApprovalRules.isOwnTaskTool(server: "ironpet", tool: name), name) }
    }

    // S5
    func testASpokenMessageCarriesTheMarkerAndATypedOneDoesNot() {
        XCTAssertEqual(WordListAgent.marked("hi", spoken: false), "hi")
        XCTAssertTrue(WordListAgent.marked("hi", spoken: true).hasSuffix("[spoken message]"))
    }

    // S6
    func testTheWordListTextIsAddedToAChatPreamble() {
        let text = "When a spoken message contains a word that was clearly transcribed wrong, and you understood what was meant (for example 'iron pad' for 'IronPet', 'length views' for 'Langfuse'), call `word_list_add` with the right term and the misheard form. Only for names and specific terms, not for ordinary words or grammar. Don't mention it unless asked."
        XCTAssertTrue(WordListAgent.instructions.contains(text))
        XCTAssertTrue(ChatSession.withWordList("NOTES")?.hasPrefix("NOTES\n\n") == true)
        XCTAssertTrue(ChatSession.withWordList("NOTES")?.contains(text) == true)
        XCTAssertEqual(ChatSession.withWordList(nil), WordListAgent.instructions + "\n\n" + ChatWidgetAgent.rule)
    }

    // The chat widget rule sits once, right after the word list instruction.
    func testTheChatWidgetRuleFollowsTheWordListOnce() throws {
        let preamble = try XCTUnwrap(ChatSession.withWordList("NOTES"))
        XCTAssertEqual(preamble.components(separatedBy: ChatWidgetAgent.rule).count - 1, 1)
        XCTAssertTrue(preamble.hasSuffix(WordListAgent.instructions + "\n\n" + ChatWidgetAgent.rule))
    }
}
