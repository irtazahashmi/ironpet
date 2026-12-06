import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Sync step 4 (#374), the step's acceptance scenarios with three devices in one process: Mac A serves through `SyncAPI` behind a JSON
/// round trip, a standalone phone paired to A and Mac B paired to A only each run `PeerSync` against it, as their loops do. B and the
/// phone are not paired with each other, so each knows the other only from what A passes on. Each Mac has its own database, thread
/// folder and file log, switched in as `SyncChatsTests` does.
///
/// The scenarios that need a running agent or the routes run with two devices over loopback: scenario 2 in `RemoteChatSessionsTests`,
/// 5 in `MacToMacChatTests`, 7 in `RemoteChatSessionsTests` and `SessionDevicesTests`, 9 in `RemoteChatSessionsTests` and
/// `SyncThreeDeviceTests`. The phone's labels and notices (scenarios 3, 4 and 6 on the phone) are iOS code, in `DeviceSessionsTests`.
@MainActor
final class SessionsAcrossDevicesTests: XCTestCase {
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
    private var peerA: ServingMac!
    private let phoneName = "Ana's iPhone"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-across-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        a = try mac("a")
        b = try mac("b")
        phone = StandaloneDatabase(directory: dir.appendingPathComponent("phone", isDirectory: true))
        peerA = ServingMac(SyncAPI(database: a.database))
        // Each device logs its name as the app does at launch: the Macs when their chat windows get the devices, the phone when
        // standalone sync starts.
        _ = devices(on: a, name: "Mac A")
        _ = devices(on: b, name: "Mac B")
        LocalChatStore(database: phone).logDevice(name: phoneName)
        on(a)
    }

    override func tearDown() async throws {
        ChatDevices.shared = nil
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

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

    private var phoneNode: String { phone.nodeID! }

    /// The devices as `mac`'s chat windows read them, which also logs the Mac's name.
    private func devices(on mac: Mac, name: String, now: Date = Date()) -> SessionDevices {
        ChatDevices(database: mac.database, clients: nil, thisName: { name }, now: { now }).current()
    }

    /// B paired to A on its Devices page: A is B's outbound peer, last reached at `lastSync`.
    private func pairBToA(lastSync: Date = Date()) throws {
        try SyncPeerStore(database: b.database).recordSuccess(
            SyncPeerRecord(nodeID: a.node, name: "Mac A", kind: .mac, direction: .outbound, deviceID: "dev-a",
                           endpoint: URL(string: "https://a.local:8443")), at: lastSync)
    }

    @discardableResult
    private func syncPhone() async throws -> PeerSync.Report { try await PeerSync.run(local: phone, peer: peerA) }

    /// B syncs with A and writes what came in into its thread files, as its loop and the app's apply do.
    private func syncB() async throws {
        _ = try await PeerSync.run(local: MacSyncLocal(database: b.database), peer: peerA)
        on(b)
        ThreadStore.applySynced()
        on(a)
    }

    /// The phone and B push to A, A writes what came in, then both pull again, so each device has every other device's changes.
    private func syncAll() async throws {
        try await syncPhone()
        try await syncB()
        on(a)
        ThreadStore.applySynced()
        try await syncPhone()
        try await syncB()
    }

    private func thread(_ id: String, _ items: [ChatSession.Item], title: String = "Chat") -> ChatThread {
        ChatThread(id: id, title: title, workspace: "/tmp/work", updatedAt: Date(), items: items, agent: "claude")
    }

    // MARK: Scenarios

    /// Scenario 1: Mac A has a long history, part of it logged before step 4 with no owner. After the first sync the phone lists
    /// every session of A, past its cap of 50, and reads each one; B, paired to A, gets the same.
    func testAMacsWholeHistoryReachesThePhoneAndTheOtherMac() async throws {
        try a.database.write { db in
            for index in 0..<30 {
                try SyncLog.log(db, SyncFiles.snapshot(thread("old-\(index)", [.init(kind: .user("Old \(index)")), .init(kind: .assistant("Reply \(index)"))])),
                                agent: .default)
            }
        }
        for index in 0..<30 { ThreadStore.save(thread("new-\(index)", [.init(kind: .user("New \(index)"))], title: "New \(index)")) }
        a.files.wait()

        try await syncPhone()
        try await syncB()
        let chats = LocalChatStore(database: phone)
        let sessions = chats.sessions().filter { $0.owner == a.node }
        XCTAssertEqual(sessions.count, 60, "every session of A, past the phone's cap of 50")
        XCTAssertTrue(sessions.allSatisfy { !$0.isLocal })
        for index in 0..<30 {
            XCTAssertEqual(chats.conversation(id: "old-\(index)")?.messages.map(\.text), ["Old \(index)", "Reply \(index)"])
            XCTAssertEqual(chats.conversation(id: "new-\(index)")?.messages.map(\.text), ["New \(index)"])
        }
        on(b)
        let onB = ChatSessionsAPI().list().filter { $0.owner == a.node }
        XCTAssertEqual(onB.count, 60)
        XCTAssertEqual(ThreadStore.load("old-7")?.items.map(\.kind), [.user("Old 7"), .assistant("Reply 7")])
    }

    /// Scenario 3, on a Mac: once A has not synced with B for over 2 minutes, A's sessions are read-only on B, with the time A was
    /// last reached. The same on the phone is in `DeviceSessionsTests`.
    func testAnUnreachableMacsSessionsAreReadOnlyOnTheOtherMac() async throws {
        ThreadStore.save(thread("a-chat", [.init(kind: .user("On A"))]))
        a.files.wait()
        try await syncB()
        let now = Date()
        let lastSync = now.addingTimeInterval(-(SyncPeerRecord.reachableWindow + 60))
        try pairBToA(lastSync: lastSync)
        let onB = devices(on: b, name: "Mac B", now: now)
        XCTAssertEqual(onB.access(owner: a.node),
                       .readOnly("Mac A is unreachable since \(PairedDevices.moment(lastSync, now: now)). This chat is read-only."))
        // Reached again, A is no longer unreachable. `current()` without `tokenFor:` counts no token, so A waits for the two to sync.
        try pairBToA(lastSync: now)
        XCTAssertEqual(devices(on: b, name: "Mac B", now: now).access(owner: a.node),
                       .readOnly("Mac A has not given this Mac access to its chats yet. This chat is read-only until the two sync."))
    }

    /// Scenario 4: every device knows each device's open session and the name and kind of the device, also of a device it is not
    /// paired with, so the lists label each one with its icon and name.
    func testEveryDeviceLabelsEachDevicesOpenSessionWithItsName() async throws {
        try pairBToA()
        a.files.current(agent: AgentOwner.defaultID, thread: "a-open")
        a.files.wait()
        on(b)
        b.files.current(agent: AgentOwner.defaultID, thread: "b-open")
        b.files.wait()
        on(a)
        LocalChatStore(database: phone).save(StoredConversation(id: "phone-open", messages: [.init(role: .user, text: "Hi")]))
        try await syncAll()

        let expected = [
            CurrentChatSession(node: a.node, agent: AgentOwner.defaultID, session: "a-open"),
            CurrentChatSession(node: b.node, agent: AgentOwner.defaultID, session: "b-open"),
            CurrentChatSession(node: phoneNode, agent: AgentOwner.defaultID, session: "phone-open"),
        ].sorted { $0.node < $1.node }
        let names = [SyncedDevice(node: a.node, name: "Mac A", kind: .mac), SyncedDevice(node: b.node, name: "Mac B", kind: .mac),
                     SyncedDevice(node: phoneNode, name: phoneName, kind: .phone)].sorted { $0.node < $1.node }
        let chats = LocalChatStore(database: phone)
        XCTAssertEqual(chats.currentSessions(), expected)
        XCTAssertEqual(chats.devices(), names, "the phone knows B's name though it is not paired with B")
        for mac in [a!, b!] {
            on(mac)
            XCTAssertEqual(ChatSessionsAPI().current(), expected)
            XCTAssertEqual(try mac.database.read { try SyncLog.devices($0) }, names)
        }

        // On B, the phone's open session is labelled with the phone's name and icon, and A's with A's.
        let onB = devices(on: b, name: "Mac B")
        XCTAssertEqual(onB.device(phoneNode).name, phoneName)
        XCTAssertEqual(onB.device(phoneNode).symbol, SharedSymbols.sourceIPhone)
        XCTAssertFalse(onB.device(phoneNode).isPaired)
        XCTAssertEqual(onB.device(a.node).name, "Mac A")
        XCTAssertEqual(onB.device(a.node).symbol, SharedSymbols.sourceMac)
        XCTAssertEqual(onB.device(b.node).name, "Mac B")
    }

    /// Scenario 6: a phone session reaches both Macs, B through A. Each shows it read-only, labelled with the phone's name, and no
    /// turn runs in it there.
    func testAPhoneSessionIsReadOnlyOnBothMacsWithThePhonesName() async throws {
        LocalChatStore(database: phone).save(StoredConversation(id: "phone-chat", messages: [
            .init(role: .user, text: "What is on today?"), .init(role: .assistant, text: "Two meetings."),
        ]))
        try await syncAll()

        for (mac, name) in [(a!, "Mac A"), (b!, "Mac B")] {
            on(mac)
            let saved = try XCTUnwrap(ThreadStore.load("phone-chat"), "the phone's session is on \(name)")
            XCTAssertEqual(saved.owner, phoneNode)
            let known = devices(on: mac, name: name)
            XCTAssertEqual(known.access(owner: phoneNode), .readOnly("This chat runs on \(phoneName). Continue it there."))
            XCTAssertEqual(known.device(phoneNode).symbol, SharedSymbols.sourceIPhone)

            let session = ChatSession(restore: false)
            session.workspace = dir
            session.open(saved)
            XCTAssertFalse(session.isLocalThread)
            XCTAssertEqual(session.submitLocal("Run it here", files: [], reply: nil), .ignored)
            XCTAssertFalse(session.isRunning)
        }
    }

    /// Scenario 8: A streams a reply. The log holds its final text once, and A, B and the phone show the same text.
    func testAStreamedReplyIsLoggedOnceAndEveryDeviceShowsTheSameText() async throws {
        let reply = UUID()
        var live = thread("streamed", [.init(kind: .user("Explain")), .init(id: reply, kind: .assistant("Hel"))])
        live.streaming = reply
        ThreadStore.save(live)
        for text in ["Hello", "Hello wor"] {
            live.items[1].kind = .assistant(text)
            ThreadStore.save(live)
        }
        live.items[1].kind = .assistant("Hello world")
        live.streaming = nil
        ThreadStore.save(live)
        a.files.wait()
        try await syncAll()

        for (name, database) in [("A", a.database), ("B", b.database), ("the phone", phone.database)] {
            let appends = try database.read { try SyncLog.changes($0) }.filter { $0.entry == reply.uuidString }
            XCTAssertEqual(appends.count, 1, "the log on \(name) holds the reply once")
            XCTAssertTrue(appends.first?.value.contains("Hello world") == true)
        }
        XCTAssertEqual(LocalChatStore(database: phone).conversation(id: "streamed")?.messages.map(\.text), ["Explain", "Hello world"])
        on(b)
        XCTAssertEqual(ThreadStore.load("streamed")?.items.map(\.kind), [.user("Explain"), .assistant("Hello world")])
        on(a)
        XCTAssertEqual(ThreadStore.load("streamed")?.items.map(\.kind), [.user("Explain"), .assistant("Hello world")])
    }

    // MARK: Device names

    /// A renamed device's sessions take the new name on the devices that are not paired with it. A paired device keeps the name of
    /// its row on the Devices page.
    func testARenamedDeviceIsLabelledWithItsNewName() async throws {
        try pairBToA()
        try await syncAll()
        XCTAssertEqual(devices(on: b, name: "Mac B").device(phoneNode).name, phoneName)

        LocalChatStore(database: phone).logDevice(name: "Work iPhone")
        LocalChatStore(database: phone).logDevice(name: "Work iPhone")
        _ = devices(on: a, name: "Studio")
        try await syncAll()
        let names = try phone.database.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.device && $0.recordID == phoneNode }
        XCTAssertEqual(names.filter { $0.field == "name" }.count, 2, "a name is logged again only when it changed")
        let onB = devices(on: b, name: "Mac B")
        XCTAssertEqual(onB.device(phoneNode).name, "Work iPhone")
        XCTAssertEqual(onB.access(owner: phoneNode), .readOnly("This chat runs on Work iPhone. Continue it there."))
        XCTAssertEqual(onB.device(a.node).name, "Mac A", "B shows A by its Devices row")
        XCTAssertEqual(LocalChatStore(database: phone).devices().first { $0.node == a.node }?.name, "Studio")
    }

    /// Only a device names itself: a newer `device` record another node logged under the phone's node is not taken as the phone's
    /// name, as for `chat_current`. It hides the phone's own name, so the phone shows as an unnamed device until it logs its name again.
    func testADeviceRecordLoggedByAnotherNodeHidesTheName() async throws {
        try await syncAll()
        let forged = Change(id: "\(a.node):999999", recordType: SyncLog.device, recordID: phoneNode, field: "name", op: .set,
                            value: "\"Not the phone\"", version: FieldVersion(wallMs: Int64(Date().timeIntervalSince1970 * 1000) + 60_000, counter: 0, node: a.node),
                            nodeID: a.node, agentID: nil)
        try b.database.write { _ = try SyncLog.merge($0, [forged]) }
        XCTAssertFalse(try b.database.read { try SyncLog.devices($0) }.contains { $0.node == phoneNode },
                       "the newest name of the phone's record is not the phone's own")
        XCTAssertEqual(devices(on: b, name: "Mac B").device(phoneNode).kind, .unknown)
    }

    /// A Mac that is not paired with this one is named, and read-only with the reason (decision 3): B's session on the phone's side
    /// is checked in `DeviceSessionsTests`; here a third Mac's session on B.
    func testAMacThatIsNotPairedIsNamedAndReadOnly() async throws {
        let c = try mac("c")
        _ = devices(on: c, name: "Mac C")
        on(c)
        ThreadStore.save(thread("c-chat", [.init(kind: .user("On C"))]))
        c.files.wait()
        on(a)
        // C syncs with A too; B is paired with A only.
        _ = try await PeerSync.run(local: MacSyncLocal(database: c.database), peer: peerA)
        on(a)
        ThreadStore.applySynced()
        try await syncB()
        on(b)
        XCTAssertEqual(ThreadStore.load("c-chat")?.owner, c.node)
        let onB = devices(on: b, name: "Mac B")
        XCTAssertEqual(onB.device(c.node).name, "Mac C")
        XCTAssertEqual(onB.device(c.node).symbol, SharedSymbols.sourceMac)
        XCTAssertEqual(onB.access(owner: c.node), .readOnly("Mac C is not paired with this Mac. This chat is read-only."))
    }
}

/// Mac A as its peers see it: `SyncAPI` behind a JSON round trip of each page and push.
private final class ServingMac: SyncPeer, @unchecked Sendable {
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
