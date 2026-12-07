import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Sync step 5a (#711): a tool row records the tool, the node and agent that asked for it and the node that ran it, and the fields
/// follow the session to the other devices. Rows saved before they existed still show and sync, with no device label.
@MainActor
final class ToolRunSyncTests: XCTestCase {
    private struct Mac {
        let database: Database
        let files: SyncFiles
        let threads: URL
        var node: String { NodeIdentity.nodeID(in: database)! }
    }

    private var dir: URL!
    private var threadsBefore: URL!
    private var a: Mac!
    private var b: Mac!
    private var phone: StandaloneDatabase!
    private var peerA: Serving!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tool-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        a = try mac("a")
        b = try mac("b")
        phone = StandaloneDatabase(directory: dir.appendingPathComponent("phone", isDirectory: true))
        peerA = Serving(SyncAPI(database: a.database))
        on(a)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    private func mac(_ name: String) throws -> Mac {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let threads = dir.appendingPathComponent("threads-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
        return Mac(database: database, files: SyncFiles(database: database), threads: threads)
    }

    private func on(_ mac: Mac) {
        SyncFiles.shared = mac.files
        ThreadStore.directory = mac.threads
    }

    private func thread(_ id: String, _ items: [ChatSession.Item]) -> ChatThread {
        ChatThread(id: id, title: "Chat", workspace: "/tmp/work", updatedAt: Date(), items: items, agent: "claude")
    }

    // MARK: S1: a Mac session's tool row reaches the other devices with its fields

    func testAToolRowKeepsItsFieldsOnAnotherMacAndOnThePhone() async throws {
        let run = ToolRun(name: "Bash", askedNode: a.node, askedAgent: "agent_default", ranNode: a.node)
        ThreadStore.save(thread("chat", [.init(kind: .user("Run it")), .init(kind: .tool("Ran `ls`", ok: true), run: run)]))
        a.files.wait()

        _ = try await PeerSync.run(local: MacSyncLocal(database: b.database), peer: peerA)
        on(b)
        ThreadStore.applySynced()
        let onB = try XCTUnwrap(ThreadStore.load("chat"))
        XCTAssertEqual(onB.items.compactMap(\.run), [run])
        XCTAssertEqual(onB.items[1].kind, .tool("Ran `ls`", ok: true))

        _ = try await PeerSync.run(local: phone, peer: peerA)
        let message = try XCTUnwrap(LocalChatStore(database: phone).conversation(id: "chat")?.messages.last)
        XCTAssertEqual(message.role, .tool)
        XCTAssertEqual(message.run, run)
    }

    /// The row on the wire and on the other Mac, as the phone and a remote Mac read it.
    func testTheWireItemCarriesTheRun() async throws {
        let run = ToolRun(name: "Bash", askedNode: "node_a", askedAgent: "agent_default", ranNode: "node_b")
        let item = ChatSession.Item(kind: .tool("Ran `ls`", ok: true), run: run)
        let json = try JSONSerialization.data(withJSONObject: RemoteChat.json(item))
        let remote = try JSONDecoder().decode(RemoteChatItem.self, from: json)
        XCTAssertEqual(remote.run, run)
        XCTAssertEqual(RemoteSessionChat.item(remote, owner: "node_a", session: "s").run, run)
    }

    func testANewToolStepRecordsTheToolTheAskingAgentAndThisMac() async throws {
        let session = ChatSession(restore: false)
        session.handleBackground(.toolStarted(id: "t1", summary: "Ran `ls`", name: "Bash"))
        let item = try XCTUnwrap(session.items.first { if case .tool = $0.kind { return true } else { return false } })
        XCTAssertEqual(item.run, ToolRun(name: "Bash", askedNode: a.node, askedAgent: AgentOwner.defaultID, ranNode: a.node))
    }

    // MARK: S3: rows saved before this change

    func testAnOldThreadFileLoadsAndSyncsItsToolRowsWithNoRun() async throws {
        let old = #"""
        {"id":"old","title":"Old","workspace":"/tmp/work","updatedAt":"2026-01-01T00:00:00Z","agent":"claude","items":[
        {"id":"\#(UUID().uuidString)","kind":{"tool":{"_0":"Read main.swift","ok":true}}}]}
        """#
        let file = ThreadStore.directory.appendingPathComponent("old.json")
        try old.write(to: file, atomically: true, encoding: .utf8)
        let loaded = try XCTUnwrap(ThreadStore.load("old"))
        XCTAssertEqual(loaded.items.map(\.kind), [.tool("Read main.swift", ok: true)])
        XCTAssertNil(loaded.items[0].run)

        ThreadStore.save(loaded)
        a.files.wait()
        _ = try await PeerSync.run(local: phone, peer: peerA)
        let message = try XCTUnwrap(LocalChatStore(database: phone).conversation(id: "old")?.messages.first)
        XCTAssertEqual(message.text, "Read main.swift")
        XCTAssertNil(message.run)
    }

    // MARK: S4: a phone session's tool row reaches the Mac

    func testAPhoneToolRowKeepsItsFieldsOnTheMac() async throws {
        let node = try XCTUnwrap(phone.nodeID)
        let run = ToolRun(name: "web_fetch", askedNode: node, askedAgent: "agent_default", ranNode: node)
        LocalChatStore(database: phone).save(StoredConversation(id: "phone-chat", messages: [
            .init(role: .user, text: "Open the page"), .init(role: .tool, text: "Reading a web page", run: run), .init(role: .assistant, text: "Done."),
        ]))
        _ = try await PeerSync.run(local: phone, peer: peerA)
        on(a)
        XCTAssertEqual(ThreadStore.applySynced(), ["phone-chat"])
        let saved = try XCTUnwrap(ThreadStore.load("phone-chat"))
        XCTAssertEqual(saved.items.compactMap(\.run), [run])
    }

    // MARK: S2: the label

    func testOnlyARowThatRanOnAnotherDeviceGetsALabel() async {
        let devices = SessionDevices(thisNode: "node_mac", thisName: "MacBook Pro", devices: [], peers: [], tokens: [],
                                     named: [SyncedDevice(node: "node_phone", name: "iPhone 17", kind: .phone)], now: Date())
        XCTAssertEqual(devices.ranOn(ToolRun(ranNode: "node_phone"), sessionOwner: nil), "Ran on iPhone 17")
        XCTAssertEqual(devices.ranOn(ToolRun(ranNode: "node_mac"), sessionOwner: "node_phone"), "Ran on MacBook Pro")
        XCTAssertNil(devices.ranOn(ToolRun(ranNode: "node_mac"), sessionOwner: nil), "ran on the session's own device")
        XCTAssertNil(devices.ranOn(ToolRun(ranNode: "node_phone"), sessionOwner: "node_phone"))
        XCTAssertNil(devices.ranOn(ToolRun(name: "Bash"), sessionOwner: nil), "a row that does not say where it ran")
        XCTAssertNil(devices.ranOn(nil, sessionOwner: nil), "a row saved before runs")
        XCTAssertEqual(devices.ranOn(ToolRun(ranNode: "node_unknown"), sessionOwner: nil), "Ran on Another device")
    }
}

/// Mac A as its peers see it: `SyncAPI` behind a JSON round trip of each page and push.
private final class Serving: SyncPeer, @unchecked Sendable {
    let api: SyncAPI
    init(_ api: SyncAPI) { self.api = api }

    static func wire<T: Codable>(_ value: T) throws -> T {
        try WireJSON.makeDecoder().decode(T.self, from: try WireJSON.makeEncoder().encode(value))
    }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        let api = api
        return try Self.wire(try await MainActor.run { try api.changes(since: vector, limit: limit, stream: stream) })
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        let sent = try Self.wire(push)
        let api = api
        return try Self.wire(try await MainActor.run { try api.push(sent) })
    }
}
