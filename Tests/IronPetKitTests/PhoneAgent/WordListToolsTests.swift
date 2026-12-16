import XCTest
@testable import IronPetKit

/// The phone agent's word list tools, its prompt and the spoken marker (#980).
final class WordListToolsTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func newList() throws -> LocalWordList {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("word-list-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return LocalWordList(database: StandaloneDatabase(directory: directory))
    }

    private func tool(_ name: String, _ list: LocalWordList) throws -> any AgentTool {
        try XCTUnwrap(WordListTools.all(list).first { $0.name == name })
    }

    // S1
    func testAddingATermStoresItWithTheMisheardFormAndTheAgentAsSource() async throws {
        let list = try newList()
        _ = try await tool("word_list_add", list).run(["term": "IronPet", "heard_as": "iron pad"])
        let terms = try await list.terms()
        XCTAssertEqual(terms.map(\.term), ["IronPet"])
        XCTAssertEqual(terms.first?.misheard, ["iron pad"])
        XCTAssertEqual(terms.first?.source, .agent)
    }

    // S2
    func testATermMatchesIgnoringCaseAndAMisheardFormIsNotAddedTwice() async throws {
        let list = try newList()
        let add = try tool("word_list_add", list)
        _ = try await add.run(["term": "IronPet", "heard_as": "iron pad"])
        _ = try await add.run(["term": "ironpet", "heard_as": "Iron Pad"])
        _ = try await add.run(["term": "IRONPET", "heard_as": "iron pet"])
        let terms = try await list.terms()
        XCTAssertEqual(terms.count, 1)
        XCTAssertEqual(terms.first?.term, "IronPet", "the spelling that is there stays")
        XCTAssertEqual(terms.first?.misheard, ["iron pad", "iron pet"])
    }

    func testAddingNeedsBothArguments() async throws {
        let add = try tool("word_list_add", try newList())
        do { _ = try await add.run(["term": "IronPet"]); XCTFail("heard_as is required") } catch {
            XCTAssertEqual((error as? AgentError)?.message, "heard_as is required")
        }
        do { _ = try await add.run(["heard_as": "iron pad"]); XCTFail("term is required") } catch {
            XCTAssertEqual((error as? AgentError)?.message, "term is required")
        }
    }

    // S3
    func testListingGivesEveryTermWithItsMisheardForms() async throws {
        let list = try newList()
        let empty = try await tool("word_list_list", list).run([:])
        XCTAssertEqual(empty, "The word list is empty.")
        let add = try tool("word_list_add", list)
        _ = try await add.run(["term": "IronPet", "heard_as": "iron pad"])
        _ = try await add.run(["term": "Langfuse", "heard_as": "length views"])
        _ = try await add.run(["term": "Langfuse", "heard_as": "length fuse"])
        let text = try await tool("word_list_list", list).run([:])
        XCTAssertTrue(text.contains("IronPet (misheard as: iron pad)"), text)
        XCTAssertTrue(text.contains("Langfuse (misheard as: length views, length fuse)"), text)
    }

    // S4
    func testTheToolsAreListedOnce() throws {
        XCTAssertEqual(WordListTools.all(try newList()).map(\.name).sorted(), ["word_list_add", "word_list_list"])
    }

    // S5
    func testASpokenMessageCarriesTheMarkerAndATypedOneDoesNot() {
        XCTAssertEqual(WordListAgent.marked("hello", spoken: false), "hello")
        XCTAssertEqual(WordListAgent.marked("hello", spoken: true), "hello\n\n[spoken message]")
    }

    // S6
    func testThePhoneAgentPromptCarriesTheWordListText() {
        let text = "When a spoken message contains a word that was clearly transcribed wrong, and you understood what was meant (for example 'iron pad' for 'IronPet', 'length views' for 'Langfuse'), call `word_list_add` with the right term and the misheard form. Only for names and specific terms, not for ordinary words or grammar. Don't mention it unless asked."
        for standalone in [true, false] {
            XCTAssertTrue(PhoneAgentPrompt.system(skills: PhoneAgentSkills.bundled, standalone: standalone).contains(text), "standalone: \(standalone)")
        }
        XCTAssertTrue(WordListAgent.instructions.hasPrefix(text))
    }
}
