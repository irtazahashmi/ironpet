import IronPetKit
import XCTest
@testable import IronPetRemote

/// Settings → Voice → Word list on the phone (#979): what each row shows and allows, and that an edit goes to the list that syncs.
@MainActor
final class WordListModelTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("word-list-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func models() -> (WordListModel, PhoneWordList) {
        let list = PhoneWordList(database: StandaloneDatabase(directory: directory))
        return (WordListModel(list: list), list)
    }

    /// S3: an entry an agent added has the marker, and it can be edited and deleted like the others.
    func testAnAgentEntryHasTheMarkerAndCanBeEditedAndDeleted() async {
        let (model, list) = models()
        list.add("IronPet", misheard: ["iron pad"], source: .agent)
        list.add("Langfuse", misheard: ["length fuse"])
        model.reload()

        let agent = try? XCTUnwrap(model.rows.first { $0.id == "ironpet" })
        let hand = try? XCTUnwrap(model.rows.first { $0.id == "langfuse" })
        XCTAssertEqual(agent?.marker, "Added by an agent")
        XCTAssertEqual(agent?.detail, "Heard as iron pad. Added by an agent")
        XCTAssertNil(hand?.marker)
        XCTAssertEqual(hand?.detail, "Heard as length fuse")
        for row in [agent, hand] {
            XCTAssertEqual(row?.canEdit, true)
            XCTAssertEqual(row?.canDelete, true)
        }

        XCTAssertTrue(model.update(id: "ironpet", term: "IronPet", misheard: "iron pad, iron pet"))
        XCTAssertEqual(model.rows.first { $0.id == "ironpet" }?.marker, "Added by an agent", "an edit keeps the marker")
        XCTAssertEqual(model.rows.first { $0.id == "ironpet" }?.misheard, "iron pad, iron pet")
        model.delete(id: "ironpet")
        XCTAssertEqual(model.rows.map(\.id), ["langfuse"])
    }

    func testAddingEditingAndDeletingGoToTheList() async {
        let (model, list) = models()
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertFalse(model.add(term: "  ", misheard: "x"), "a blank term is refused")
        XCTAssertTrue(model.add(term: " Langfuse ", misheard: "length fuse, , lang few"))
        XCTAssertEqual(list.terms.map(\.term), ["Langfuse"])
        XCTAssertEqual(list.terms.first?.misheard, ["length fuse", "lang few"])
        XCTAssertEqual(model.rows.map(\.term), ["Langfuse"])

        XCTAssertTrue(model.add(term: "Kubernetes", misheard: ""))
        XCTAssertFalse(model.update(id: "kubernetes", term: "langfuse", misheard: ""), "a spelling another term has is refused")
        XCTAssertEqual(Set(model.rows.map(\.term)), ["Langfuse", "Kubernetes"])

        model.delete(id: "langfuse")
        XCTAssertEqual(model.rows.map(\.term), ["Kubernetes"])
        XCTAssertEqual(list.terms.map(\.term), ["Kubernetes"])
    }

    func testATermThatSyncedInShowsAfterAReload() async {
        let (model, list) = models()
        list.add("Langfuse")
        XCTAssertTrue(model.rows.isEmpty, "the rows are what the last read found")
        model.reload()
        XCTAssertEqual(model.rows.map(\.term), ["Langfuse"])
    }

    func testTheMisheardFormsAreSplitOnCommas() async {
        XCTAssertEqual(WordListModel.forms(" length fuse ,lang few,, "), ["length fuse", "lang few"])
        XCTAssertEqual(WordListModel.forms(""), [])
    }

    /// The agent model gives dictation, voice mode and meetings the same list the editor changes.
    func testTheAgentModelReadsTheListTheEditorChanges() async {
        let name = "word-list-agent-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory,
                                         speech: SpeechModelsModel(provider: FixtureSpeechModels(present: [], steps: 2, delay: .milliseconds(1))))
        XCTAssertNil(agent.vocabulary.prompt())
        XCTAssertTrue(agent.wordListModel.add(term: "Langfuse", misheard: "length fuse"))
        XCTAssertEqual(agent.vocabulary.prompt(), "Langfuse")
        let corrected = await agent.vocabulary.correct("trace it in length fuse")
        XCTAssertEqual(corrected, "trace it in Langfuse")
    }
}
