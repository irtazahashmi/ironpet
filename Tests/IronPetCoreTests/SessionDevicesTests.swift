import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Sync step 4c: which device runs a session, whether this Mac can chat in it, and chatting in another Mac's session from this
/// Mac's chat. The other Mac is a fake client here; `MacToMacChatTests` runs the same over the real routes.
@MainActor
final class SessionDevicesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var threadsBefore: URL!
    private var dir: URL!

    override func setUp() async throws {
        threadsBefore = ThreadStore.directory
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-devices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ThreadStore.directory = dir
        SyncFiles.shared = nil
    }

    override func tearDown() async throws {
        ChatDevices.shared = nil
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Devices

    private func devices(macState lastSync: Date?, token: Bool = true) -> SessionDevices {
        let phone = RemoteDevice(id: "dev-phone", name: "Ana's iPhone", created: now, lastSeen: now, nodeID: "node-phone", kind: .phone)
        let macB = SyncPeerRecord(nodeID: "node-b", name: "Studio Mac", kind: .mac, direction: .outbound, deviceID: "dev-b",
                                  endpoint: URL(string: "https://b.local:8443"), lastSuccess: lastSync)
        return SessionDevices(thisNode: "node-a", thisName: "MacBook Pro", devices: [phone], peers: [macB],
                              tokens: token ? ["node-b"] : [], now: now)
    }

    func testThisMacsSessionsAreLocal() {
        let devices = devices(macState: now)
        XCTAssertEqual(devices.access(owner: nil), .local)
        XCTAssertEqual(devices.access(owner: "node-a"), .local)
        XCTAssertEqual(devices.device(nil).name, "MacBook Pro")
        XCTAssertEqual(devices.device(nil).symbol, SharedSymbols.sourceMac)
    }

    /// Acceptance: a reachable Mac with a token is online; one unreachable for over two minutes is read-only since its last sync.
    func testAMacIsOnlineWhileReachableAndReadOnlyAfterTwoMinutes() {
        XCTAssertEqual(devices(macState: now.addingTimeInterval(-30)).access(owner: "node-b"), .online)
        let lastSync = now.addingTimeInterval(-(SyncPeerRecord.reachableWindow + 5))
        let unreachable = devices(macState: lastSync).access(owner: "node-b")
        XCTAssertEqual(unreachable, .readOnly("Studio Mac is unreachable since \(PairedDevices.moment(lastSync, now: now)). This chat is read-only."))
        XCTAssertEqual(devices(macState: nil).access(owner: "node-b"), .readOnly("Studio Mac has not been reached yet. This chat is read-only."))
        guard case .readOnly = devices(macState: now, token: false).access(owner: "node-b") else {
            return XCTFail("a Mac without a token for it cannot take a message")
        }
    }

    /// Decision 2 and 3: a phone's session is read-only however the phone is, and a device that is not paired with this Mac is too.
    func testAPhoneOrAnUnpairedDeviceIsReadOnly() {
        let devices = devices(macState: now)
        XCTAssertEqual(devices.access(owner: "node-phone"), .readOnly("This chat runs on Ana's iPhone. Continue it there."))
        XCTAssertEqual(devices.device("node-phone").symbol, SharedSymbols.sourceIPhone)
        XCTAssertEqual(devices.access(owner: "node-elsewhere"), .readOnly("Another device is not paired with this Mac. This chat is read-only."))
        XCTAssertEqual(devices.device("node-elsewhere").kind, .unknown)
    }

    /// Sync step 4e: a device that is not paired with this Mac is named from its synced `device` record. A Mac stays read-only, as
    /// nothing relays through another Mac (decision 3); a phone's session says where it runs (decision 2). A paired phone shows the
    /// name it synced in place of the name of its Devices row (#696).
    func testADeviceThatIsNotPairedIsNamedFromItsRecord() {
        let phone = RemoteDevice(id: "dev-phone", name: "Ana's iPhone", created: now, lastSeen: now, nodeID: "node-phone", kind: .phone)
        let named = [SyncedDevice(node: "node-c", name: "Mac mini", kind: .mac), SyncedDevice(node: "node-phone-2", name: "Work iPhone", kind: .phone),
                     SyncedDevice(node: "node-phone", name: "Renamed iPhone", kind: .phone), SyncedDevice(node: "node-a", name: "Old name", kind: .mac)]
        let devices = SessionDevices(thisNode: "node-a", thisName: "MacBook Pro", devices: [phone], peers: [], tokens: [], named: named, now: now)
        XCTAssertEqual(devices.device("node-c").name, "Mac mini")
        XCTAssertEqual(devices.device("node-c").symbol, SharedSymbols.sourceMac)
        XCTAssertFalse(devices.device("node-c").isPaired)
        XCTAssertEqual(devices.access(owner: "node-c"), .readOnly("Mac mini is not paired with this Mac. This chat is read-only."))
        XCTAssertEqual(devices.access(owner: "node-phone-2"), .readOnly("This chat runs on Work iPhone. Continue it there."))
        XCTAssertEqual(devices.device("node-phone-2").symbol, SharedSymbols.sourceIPhone)
        XCTAssertEqual(devices.device("node-phone").name, "Renamed iPhone")
        XCTAssertTrue(devices.device("node-phone").isPaired)
        XCTAssertEqual(devices.device(nil).name, "MacBook Pro")
    }

    // MARK: Chatting in another Mac's session

    private func remoteThread(owner: String = "node-b") -> ChatThread {
        ChatThread(id: "b-thread", title: "Fix the flake", workspace: "/Users/b/ironpet", updatedAt: now,
                   items: [ChatItem(kind: .user("Earlier"))], agent: "claude", agentId: "agent_b2", owner: owner)
    }

    private func openRemote(_ client: FakeSessionClient, reconnect: (@MainActor () -> (any RemoteSessionClient)?)? = nil) -> (ChatSession, RemoteSessionChat) {
        let session = ChatSession(restore: false)
        session.open(remoteThread())
        let chat = RemoteSessionChat(threadID: "b-thread", agentID: "agent_b2", owner: "node-b", deviceName: "Studio Mac",
                                     sender: ChatSender(device: "node-a", kind: "mac", name: "MacBook Pro"), client: client, session: session,
                                     busyInterval: .milliseconds(10), idleInterval: .milliseconds(10), retryInterval: .milliseconds(10),
                                     reconnect: reconnect)
        return (session, chat)
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// A message shows at once stamped with this Mac, waits while a turn runs on the other Mac (409), then goes with the same client
    /// id. The other Mac's open chat replaces it with its own copy and the streaming reply.
    func testAMessageWaitsWhileTheOtherMacIsBusyAndTheReplyShows() async throws {
        let client = FakeSessionClient()
        client.busy = 2
        let (session, chat) = openRemote(client)
        chat.send("Run the tests")
        XCTAssertEqual(session.items.last?.kind, .user("Run the tests"))
        XCTAssertEqual(session.items.last?.sender?.name, "MacBook Pro")
        await poll { client.sent.count == 3 }
        XCTAssertEqual(Set(client.sent.map(\.clientID)).count, 1, "a retry keeps its client id, so the other Mac makes one message")
        XCTAssertEqual(client.sent.first?.thread, "b-thread")

        let sent = UUID()
        client.chat = snapshot(thread: "b-thread", running: true, items: [
            RemoteChatItem(id: sent.uuidString, kind: "user", origin: "mac", text: "Run the tests",
                           sender: RemoteChatSender(deviceID: "dev-a", kind: "mac", name: "MacBook Pro")),
            RemoteChatItem(id: UUID().uuidString, kind: "assistant", text: "Running…"),
        ])
        await chat.poll()
        XCTAssertTrue(session.remoteRunning)
        XCTAssertEqual(session.items.map(\.kind), [.user("Run the tests"), .assistant("Running…")])
        XCTAssertEqual(session.items.first?.id, sent)
        XCTAssertEqual(session.items.first?.sender?.kind, "mac")
        XCTAssertEqual(client.reads.last ?? nil, "agent_b2", "the session's own agent on the other Mac")

        await chat.stop()
        XCTAssertEqual(client.stops, ["agent_b2"])
        chat.cancel()
    }

    /// While the other Mac shows another session, this one keeps what sync brought, and no turn shows as running.
    func testAnotherOpenSessionOnTheOtherMacChangesNothing() async {
        let client = FakeSessionClient()
        client.chat = snapshot(thread: "other", running: true, items: [RemoteChatItem(id: UUID().uuidString, kind: "user", text: "Else")])
        let (session, chat) = openRemote(client)
        await chat.poll()
        XCTAssertEqual(session.items.map(\.kind), [.user("Earlier")])
        XCTAssertFalse(session.remoteRunning)
    }

    /// A refusal other than busy shows as an error in the chat, and the message is not sent again.
    func testARefusedMessageShowsWhy() async {
        let client = FakeSessionClient()
        client.failure = ClientError.api(status: 403, code: "read_only", message: "this session runs on another device")
        let (session, chat) = openRemote(client)
        chat.send("Hi")
        await poll { session.items.contains { if case .error = $0.kind { true } else { false } } }
        XCTAssertEqual(session.items.last?.kind, .error("Studio Mac did not take the message: this session runs on another device"))
        XCTAssertEqual(client.sent.count, 1)
        chat.cancel()
    }

    /// The other Mac swapped its token (after the first sync of a pairing, or a new address) while its session was open here. The
    /// old client gets 401, so the message goes again once with the token this Mac holds now, and reaches the other Mac.
    func testAMessageGoesAgainWithTheNewTokenAfterTheOtherMacSwappedIt() async {
        let old = FakeSessionClient()
        old.failure = ClientError.unauthorized
        let fresh = FakeSessionClient()
        var reconnects = 0
        let (session, chat) = openRemote(old) {
            reconnects += 1
            return fresh
        }
        chat.send("Hi")
        await poll { fresh.sent.count == 1 }
        XCTAssertEqual(old.sent.count, 1)
        XCTAssertEqual(fresh.sent.map(\.text), ["Hi"])
        XCTAssertEqual(old.sent.first?.clientID, fresh.sent.first?.clientID, "the same message, not a second one")
        XCTAssertEqual(reconnects, 1)
        XCTAssertFalse(session.items.contains { if case .error = $0.kind { true } else { false } })
        chat.cancel()
    }

    /// The other Mac becomes unreachable while a message waits for its turn to end: the chat stops, and the message says it was not
    /// taken rather than look delivered.
    func testAWaitingMessageSaysSoWhenTheChatEnds() async {
        let client = FakeSessionClient()
        client.busy = 1000
        let (session, chat) = openRemote(client)
        chat.send("Hi")
        await poll { client.sent.count >= 1 }
        chat.cancel(reason: "it cannot be reached from this Mac now")
        XCTAssertEqual(session.items.last?.kind, .error("Studio Mac did not take the message: it cannot be reached from this Mac now"))
        let sent = client.sent.count
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(client.sent.count, sent, "nothing goes after the chat ended")
    }

    /// A poll that started before a newer one was applied does not put back the older chat.
    func testAnOlderPollDoesNotReplaceANewerOne() async {
        let client = SlowReadClient()
        let (session, chat) = openRemote(FakeSessionClient())
        let remote = RemoteSessionChat(threadID: "b-thread", agentID: "agent_b2", owner: "node-b", deviceName: "Studio Mac",
                                       sender: ChatSender(device: "node-a", kind: "mac", name: "MacBook Pro"), client: client, session: session)
        chat.cancel()
        let older = Task { await remote.poll() }
        await poll { client.pending.count == 1 }
        let newer = Task { await remote.poll() }
        await poll { client.pending.count == 2 }
        client.answer(1, snapshot(thread: "b-thread", running: true, items: [RemoteChatItem(id: UUID().uuidString, kind: "assistant", text: "Newer")]))
        await newer.value
        client.answer(0, snapshot(thread: "b-thread", running: false, items: [RemoteChatItem(id: UUID().uuidString, kind: "assistant", text: "Older")]))
        await older.value
        XCTAssertEqual(session.items.map(\.kind), [.assistant("Newer")])
        XCTAssertTrue(session.remoteRunning)
    }

    /// A poll renews the client while a send on the old one is in flight. The send's 401 then finds the new client and goes again
    /// with it, though the 30-second limit keeps it from renewing on its own.
    func testASendThatRacesAPollsRenewalStillGoes() async {
        let old = FakeSessionClient()
        old.failure = ClientError.unauthorized
        old.readFailure = ClientError.unauthorized
        old.holdSends = true
        let fresh = FakeSessionClient()
        var reconnects = 0
        let (_, chat) = openRemote(old) {
            reconnects += 1
            return fresh
        }
        chat.send("Hi")
        await poll { old.sendGate != nil }
        await chat.poll()
        XCTAssertEqual(reconnects, 1, "the poll took the new client")
        old.sendGate?.resume()
        await poll { fresh.sent.count == 1 }
        XCTAssertEqual(fresh.sent.map(\.text), ["Hi"])
        XCTAssertEqual(reconnects, 1, "one renewal for the poll and the send")
        chat.cancel()
    }

    /// A new client that is refused too does not start a loop: the Keychain is read again only after `reconnectInterval`, so the
    /// message is dropped with the reason.
    func testARefusedNewClientIsNotRenewedAgainAtOnce() async {
        let old = FakeSessionClient()
        old.failure = ClientError.unauthorized
        let fresh = FakeSessionClient()
        fresh.failure = ClientError.unauthorized
        var reconnects = 0
        let (session, chat) = openRemote(old) {
            reconnects += 1
            return fresh
        }
        chat.send("Hi")
        await poll { session.items.contains { if case .error = $0.kind { true } else { false } } }
        XCTAssertEqual(reconnects, 1)
        XCTAssertEqual(old.sent.count + fresh.sent.count, 2)
        XCTAssertEqual(session.items.last?.kind, .error("Studio Mac did not take the message: \(ClientError.unauthorized.localizedDescription)"))
        chat.cancel()
    }

    /// The other Mac's messages map onto this Mac's kinds. An image stays there and becomes a reference this Mac fetches.
    func testTheOtherMacsMessagesMapOntoTheTranscript() {
        let shot = UUID().uuidString
        let items = [
            RemoteChatItem(id: shot, kind: "screenshot", fileName: "shot.png", isImage: true),
            RemoteChatItem(id: "x", kind: "tool", text: "Read main.swift", ok: true),
            RemoteChatItem(id: "y", kind: "form", text: "Which branch?", skipped: false, lines: [RemoteFormLine(question: "Branch", answer: "main")]),
            RemoteChatItem(id: "z", kind: "notice", text: "Folder changed"),
        ].map { RemoteSessionChat.item($0, owner: "node-b", session: "b-thread") }
        XCTAssertEqual(items[0].kind, .screenshot(SyncedImage(node: "node-b", session: "b-thread", item: shot).reference))
        XCTAssertEqual(items[0].id.uuidString, shot)
        XCTAssertEqual(items[1].kind, .tool("Read main.swift", ok: true))
        XCTAssertEqual(items[2].kind, .form(ElicitationRecord(message: "Which branch?", skipped: false, lines: [.init(question: "Branch", answer: "main")])))
        XCTAssertEqual(items[3].kind, .notice("Folder changed"))
    }

    // MARK: ChatAPI

    private func attach(_ client: FakeSessionClient, lastSync: Date) throws -> Database {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let peers = SyncPeerStore(database: database)
        try peers.recordSuccess(SyncPeerRecord(nodeID: "node-b", name: "Studio Mac", kind: .mac, direction: .outbound, deviceID: "dev-b",
                                               endpoint: URL(string: "https://b.local:8443")), at: lastSync)
        // This Mac's node, so a thread owned by B is another device's.
        SyncFiles.shared = SyncFiles(database: database)
        ChatDevices.shared = ChatDevices(database: database, clients: nil, thisName: { "MacBook Pro" }, now: { Date() },
                                         connect: { $0 == "node-b" ? client : nil })
        return database
    }

    /// Opening a reachable Mac's session chats there: the window's send goes to that Mac, and Stop stops the turn there.
    func testTheChatSendsIntoAReachableMacsSession() async throws {
        let client = FakeSessionClient()
        _ = try attach(client, lastSync: Date())
        ThreadStore.save(remoteThread())
        let api = ChatAPI(session: ChatSession(restore: false))
        try await api.openThread("b-thread")
        let device = try XCTUnwrap(api.sessionDevice())
        XCTAssertEqual(device.access, .online)
        XCTAssertEqual(device.label, ChatDeviceLabel(name: "Studio Mac", symbol: SharedSymbols.sourceMac))
        XCTAssertNil(device.notice)

        let result = try await api.send(SendChatRequest(text: "From A"))
        XCTAssertEqual(result.outcome, .sent)
        await poll { client.sent.count == 1 }
        XCTAssertEqual(client.sent.first?.text, "From A")
        _ = await api.stop()
        XCTAssertEqual(client.stops, ["agent_b2"])

        await api.newChat()
        XCTAssertNil(api.sessionDevice())
    }

    /// An unreachable Mac's session is read-only: nothing goes out, and the notice says since when.
    func testAnUnreachableMacsSessionIsReadOnly() async throws {
        let client = FakeSessionClient()
        let lastSync = Date().addingTimeInterval(-600)
        _ = try attach(client, lastSync: lastSync)
        ThreadStore.save(remoteThread())
        let api = ChatAPI(session: ChatSession(restore: false))
        try await api.openThread("b-thread")
        let notice = try XCTUnwrap(api.sessionDevice()?.notice)
        XCTAssertTrue(notice.hasPrefix("Studio Mac is unreachable since "), notice)
        let refused = try await api.send(SendChatRequest(text: "Hi"))
        XCTAssertEqual(refused.outcome, .ignored)
        XCTAssertTrue(client.sent.isEmpty)
        do {
            _ = try await api.syncedImage(SyncedImage(node: "node-b", session: "b-thread", item: "i1").reference)
            XCTFail("fetched an image from an unreachable Mac")
        } catch {
            XCTAssertEqual((error as? APIError)?.message, "The image is on Studio Mac.")
        }
    }

    /// Acceptance: a screenshot of a reachable Mac's session loads from that Mac.
    func testAnImageLoadsFromItsMacWhileReachable() async throws {
        let client = FakeSessionClient()
        _ = try attach(client, lastSync: Date())
        let api = ChatAPI(session: ChatSession(restore: false))
        let data = try await api.syncedImage(SyncedImage(node: "node-b", session: "b-thread", item: "i1").reference)
        XCTAssertEqual(data, Data("png".utf8))
        XCTAssertEqual(client.images, [SyncedImage(node: "node-b", session: "b-thread", item: "i1")])
    }

    /// Previous chats lists the sessions of other devices in agent 1's chat, labels each device's open chat, and deletes only this
    /// Mac's own.
    func testPreviousChatsLabelsEachDevicesOpenChatAndDeletesOnlyOwnOnes() async throws {
        let client = FakeSessionClient()
        let database = try attach(client, lastSync: Date())
        let node = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        ThreadStore.save(remoteThread())
        ThreadStore.save(ChatThread(id: "mine", title: "Mine", workspace: "/tmp/web", updatedAt: now.addingTimeInterval(-60),
                                    items: [ChatItem(kind: .user("Hi"))], agent: "claude"))
        try database.write { db in
            try SyncLog.logCurrent(db, agent: AgentOwner.defaultID, session: "mine")
            // Mac B's record of its open chat, as sync brings it.
            let change = Change(id: "node-b:1", recordType: SyncLog.chatCurrent, recordID: "node-b", field: "agent_b2", op: .set,
                                value: "\"b-thread\"", version: FieldVersion(wallMs: 1_000, counter: 0, node: "node-b"), nodeID: "node-b", agentID: nil)
            _ = try SyncLog.merge(db, [change])
        }
        let session = ChatSession(restore: false)
        let api = ChatAPI(session: session)
        let threads = await api.threads()
        let byID = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
        XCTAssertEqual(byID["b-thread"]?.owner, "node-b")
        XCTAssertEqual(byID["b-thread"]?.device, ChatDeviceLabel(name: "Studio Mac", symbol: SharedSymbols.sourceMac))
        XCTAssertEqual(byID["mine"]?.isLocal, true)
        XCTAssertEqual(byID["mine"]?.device, ChatDeviceLabel(name: "MacBook Pro", symbol: SharedSymbols.sourceMac))
        XCTAssertNotEqual(node, "node-b")

        do {
            try await api.deleteThread("b-thread")
            XCTFail("deleted another device's session")
        } catch {
            XCTAssertEqual((error as? APIError)?.code, .unsupported)
        }
        XCTAssertNotNil(ThreadStore.load("b-thread"))
        try await api.deleteThread("mine")
        XCTAssertNil(ThreadStore.load("mine"))
        SyncFiles.shared?.wait()
        XCTAssertEqual(try database.read { try SyncLog.chat($0, "mine") }?.deleted, true, "the delete is logged for the other devices")
    }
}

private func snapshot(thread: String, running: Bool, items: [RemoteChatItem]) -> RemoteChatSnapshot {
    RemoteChatSnapshot(threadID: thread, title: "Chat", state: running ? "running" : "idle", running: running, folderLabel: "ironpet",
                       agent: RemoteChatAgent(id: "claude", name: "Claude Code"), items: items)
}

/// The other Mac's chat routes, scripted. On the main actor, so the poller and the sender of one chat never touch it at once.
@MainActor
private final class FakeSessionClient: RemoteSessionClient {
    var busy = 0
    /// Holds each send until the test resumes `sendGate`.
    var holdSends = false
    var sendGate: CheckedContinuation<Void, Never>?
    var failure: Error?
    var readFailure: Error?
    var sent: [(thread: String, text: String, clientID: String)] = []
    var reads: [String?] = []
    var stops: [String?] = []
    var images: [SyncedImage] = []
    var chat: RemoteChatSnapshot?

    func send(threadID: String, text: String, clientID: String) async throws -> RemoteSendResult {
        sent.append((threadID, text, clientID))
        if holdSends { await withCheckedContinuation { sendGate = $0 } }
        if busy > 0 {
            busy -= 1
            throw ClientError.api(status: 409, code: "conflict", message: "a turn is running")
        }
        if let failure { throw failure }
        return RemoteSendResult(outcome: "sent", threadID: threadID)
    }

    func openChat(etag: String?, agentId: String?) async throws -> ChatRead {
        reads.append(agentId)
        if let readFailure { throw readFailure }
        guard let chat else { return .notModified }
        return .snapshot(chat, etag: nil)
    }

    func stop(agentId: String?) async throws { stops.append(agentId) }

    func image(_ image: SyncedImage) async throws -> Data {
        images.append(image)
        return Data("png".utf8)
    }
}

/// Reads that wait until the test answers them, in any order.
@MainActor
private final class SlowReadClient: RemoteSessionClient {
    var pending: [CheckedContinuation<ChatRead, Never>] = []
    private var answered: Set<Int> = []

    func answer(_ index: Int, _ chat: RemoteChatSnapshot) {
        guard answered.insert(index).inserted else { return }
        pending[index].resume(returning: .snapshot(chat, etag: nil))
    }

    nonisolated func send(threadID: String, text: String, clientID: String) async throws -> RemoteSendResult {
        RemoteSendResult(outcome: "sent", threadID: threadID)
    }

    nonisolated func openChat(etag: String?, agentId: String?) async throws -> ChatRead {
        await withCheckedContinuation { continuation in
            Task { @MainActor in self.pending.append(continuation) }
        }
    }

    nonisolated func stop(agentId: String?) async throws {}

    nonisolated func image(_ image: SyncedImage) async throws -> Data { Data() }
}
