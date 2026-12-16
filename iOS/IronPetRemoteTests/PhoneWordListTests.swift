import IronPetKit
import XCTest
@testable import IronPetRemote

/// The phone agent's word list tools, its prompt and the spoken marker on what it receives (#980).
@MainActor
final class PhoneWordListTests: XCTestCase {
    private var directory: URL!
    private var suite: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "word-list-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
    }

    override func tearDownWithError() throws {
        suite.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Keeps each request body and answers with an empty stream, so a turn ends at once.
    private final class Recorder: AgentTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String] = []
        var requests: [String] { lock.lock(); defer { lock.unlock() }; return bodies }
        func lines(for request: AgentHTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock(); bodies.append(String(decoding: request.body, as: UTF8.self)); lock.unlock()
            return AsyncThrowingStream { $0.finish() }
        }
    }

    private func agent(_ transport: any AgentTransport = Recorder()) throws -> StandaloneAgentModel {
        let keys = MemoryAgentKeyStore()
        try keys.setKey("sk-ant", for: .anthropic)
        let model = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: suite), directory: directory, transport: transport)
        model.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        return model
    }

    // S4
    func testBothToolsAreInTheAgentsToolListOnce() async throws {
        let names = try agent().makeTools().map(\.name)
        for name in ["word_list_add", "word_list_list"] { XCTAssertEqual(names.filter { $0 == name }.count, 1, name) }
        XCTAssertEqual(Set(names).count, names.count, "no tool name appears twice")
    }

    // S1 on the phone
    func testTheAgentAddsATermToThePhonesOwnList() async throws {
        let model = try agent()
        let add = try XCTUnwrap(model.makeTools().first { $0.name == "word_list_add" })
        _ = try await add.run(["term": "IronPet", "heard_as": "iron pad"])
        let list = try XCTUnwrap(model.makeTools().first { $0.name == "word_list_list" })
        let text = try await list.run([:])
        XCTAssertTrue(text.contains("IronPet (misheard as: iron pad)"), text)
    }

    // S5
    func testVoiceModeTextCarriesTheMarkerAndTypedTextDoesNot() async throws {
        let recorder = Recorder()
        let model = try agent(recorder)
        _ = await model.run("said aloud")
        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertTrue(recorder.requests[0].contains("[spoken message]"), recorder.requests[0])
        model.send("typed text")
        for _ in 0..<200 where recorder.requests.count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(recorder.requests.count, 2)
        // The prompt and the first message hold the marker already, so the typed one adds no more.
        func marks(_ body: String) -> Int { body.components(separatedBy: "[spoken message]").count - 1 }
        XCTAssertEqual(marks(recorder.requests[1]), marks(recorder.requests[0]), recorder.requests[1])
        XCTAssertTrue(recorder.requests[1].contains("typed text\""), recorder.requests[1])
    }

    // S6
    func testTheAgentsPromptHasTheWordListText() async throws {
        let recorder = Recorder()
        let model = try agent(recorder)
        _ = await model.run("hello")
        XCTAssertTrue(recorder.requests.first?.contains("word_list_add") == true)
        XCTAssertTrue(recorder.requests.first?.contains("transcribed wrong") == true)
    }

    /// A dictated draft the phone sends to its own agent carries the marker.
    func testADictatedMessageToThePhoneAgentCarriesTheMarker() async throws {
        let recorder = Recorder()
        let model = try agent(recorder)
        model.send("dictated then edited", spoken: true)
        for _ in 0..<200 where recorder.requests.count < 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(recorder.requests.first?.contains("[spoken message]") == true)
    }
}
