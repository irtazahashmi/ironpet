import XCTest
@testable import IronPetKit

final class LocalStoresTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-stores-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testAnItemTheAgentAddsLandsInTheLocalInboxAndIsListedUntilDone() async throws {
        let store = JSONFileStore<[LocalInboxRecord]>(url: directory.appendingPathComponent("inbox.json"), empty: [])
        let inbox = PhoneInbox(store: MemoryInboxQueueStore(), remote: LocalInboxRemote(store: store))
        guard case .delivered(let item) = await inbox.add(title: "Call Anna", due: "2026-12-03") else { return XCTFail("a local inbox takes the item at once") }
        let v1 = try await inbox.items().map(\.title)
        XCTAssertEqual(v1, ["Call Anna"])
        try await inbox.done(item.id)
        let v2 = try await inbox.items().count
        XCTAssertEqual(v2, 0)
        let pending = await inbox.pending
        XCTAssertTrue(pending.isEmpty, "nothing waits for a Mac")
    }

    func testDeliveringTheSameIdTwiceAddsOneItem() async throws {
        let remote = LocalInboxRemote(store: JSONFileStore(url: directory.appendingPathComponent("inbox.json"), empty: []))
        let item = QueuedInboxItem(id: "phone-1", title: "Once")
        try await remote.deliver(item)
        try await remote.deliver(item)
        let v3 = try await remote.items().count
        XCTAssertEqual(v3, 1)
    }

    func testItemsSurviveANewStoreOnTheSameFile() async throws {
        let url = directory.appendingPathComponent("inbox.json")
        try await LocalInboxRemote(store: JSONFileStore(url: url, empty: [])).deliver(QueuedInboxItem(title: "Kept"))
        let v4 = try await LocalInboxRemote(store: JSONFileStore(url: url, empty: [])).items().map(\.title)
        XCTAssertEqual(v4, ["Kept"])
    }

    func testMemoryIsWrittenSearchedAndReadOnThePhone() async throws {
        let memory = LocalMemory(store: JSONFileStore(url: directory.appendingPathComponent("memory.json"), empty: []))
        let tools = MemoryTools.all(memory) + [MemoryWriteTool(memory)]
        let write = try XCTUnwrap(tools.first { $0.name == "memory_write" })
        let saved = try await write.run(["title": "Anna", "body": "Anna Berg leads the Oslo team."])
        let id = try XCTUnwrap(saved.split(separator: " ").last.map { String($0.dropLast()) })
        let found = try await memory.search("who is anna")
        XCTAssertTrue(found.contains(id))
        let v5 = try await memory.page(id).contains("Oslo")
        XCTAssertTrue(v5)
        let again = try await write.run(["title": "anna", "body": "Anna now leads Bergen."])
        XCTAssertTrue(again.contains(id), "the same title updates the page")
        let v6 = try await memory.page(id).contains("Bergen")
        XCTAssertTrue(v6)
    }

    func testAnUnmatchedSearchSaysSo() async throws {
        let memory = LocalMemory(store: JSONFileStore(url: directory.appendingPathComponent("memory.json"), empty: []))
        let v7 = try await memory.search("zebra")
        XCTAssertEqual(v7, "Nothing in memory matches.")
    }
}
