import IronPetKit
import XCTest
@testable import IronPetRemote

private func waitUntil(_ timeout: Double = 15, _ condition: @escaping @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

/// Sync step 4d on the phone: sessions of every device in the Chats list, a Mac session as a chat with that Mac while it is
/// reachable, and read-only otherwise.
@MainActor
final class DeviceSessionsTests: XCTestCase {
    private let mac = "node_mac_a"
    private var directory: URL!
    private var defaults: UserDefaults!
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        let name = "device-sessions-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func pairing(node: String? = "node_mac_a", name: String = "MacBook Pro") -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://mac.local:7777")!), token: "ipt_a", deviceID: "dev-a", nodeID: node, name: name)
    }

    private func record(lastSuccess: Date?) -> SyncPeerRecord {
        SyncPeerRecord(nodeID: mac, name: "MacBook Pro", kind: .mac, direction: .outbound, deviceID: "dev-a", lastSuccess: lastSuccess)
    }

    /// The changes Mac A logs for one of its sessions: title, agent, owner and one append per line, and its open chat when `current`.
    private func macSession(_ id: String, title: String, items: [(id: String, kind: String, text: String)], current: Bool = false,
                            wall: Int64 = 1_800_000_000_000, owner: String? = nil) -> [Change] {
        func change(_ type: String, _ record: String, _ field: String, _ op: Change.Op, entry: String? = nil, _ value: String) -> Change {
            sequence += 1
            return Change(id: Change.id(node: mac, sequence: sequence), recordType: type, recordID: record, field: field, op: op, entry: entry,
                          value: value, version: FieldVersion(wallMs: wall + sequence, counter: 0, node: mac), nodeID: mac,
                          agentID: "\(mac)/agent_default")
        }
        var changes = [change("chat_thread", id, "title", .set, "\"\(title)\""), change("chat_thread", id, "agent_id", .set, "\"agent_default\""),
                       change("chat_thread", id, "owner", .set, "\"\(owner ?? mac)\"")]
        for item in items {
            let value = #"{"id":"\#(item.id)","kind":{"\#(item.kind)":{"_0":"\#(item.text)"}}}"#
            changes.append(change("chat_thread", id, "items", .append, entry: item.id, value))
        }
        if current { changes.append(change("chat_current", mac, "agent_default", .set, "\"\(id)\"")) }
        return changes
    }

    // MARK: Devices

    /// Sync step 5a: a tool row that ran on a device other than the one that runs the session says where, by the device's name. A row that
    /// ran on the session's own device, or that does not say, has no label.
    func testAToolRowThatRanElsewhereNamesTheDevice() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let devices = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: PairedDevices([pairing()]),
                                          records: [record(lastSuccess: now)], now: now)
        let labels = devices.ranOnLabels(sessionOwner: mac)
        XCTAssertEqual(labels.label(ToolRun(name: "Bash", ranNode: "node_phone")), "Ran on iPhone")
        XCTAssertNil(labels.label(ToolRun(name: "Bash", ranNode: mac)), "ran on the session's own device")
        XCTAssertNil(labels.label(ToolRun(name: "Bash")))
        XCTAssertNil(labels.label(nil), "a row saved before runs")
        XCTAssertEqual(labels.label(ToolRun(ranNode: "node_other")), "Ran on Another device")
        XCTAssertNil(devices.ranOnLabels(sessionOwner: nil).label(ToolRun(ranNode: "node_phone")), "no owner means this phone's own session")
    }

    /// Decision 3: a paired Mac is online while it synced within two minutes; then the notice says since when it is unreachable. A
    /// device that is not paired with the phone is read-only and says so.
    func testEachSessionsDeviceDecidesWhatThePhoneCanDo() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pairings = PairedDevices([pairing()])
        let reachable = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: pairings,
                                            records: [record(lastSuccess: now.addingTimeInterval(-30))], now: now)
        XCTAssertEqual(reachable.access(owner: mac), .online(pairing()))
        XCTAssertEqual(reachable.device(mac).name, "MacBook Pro")
        XCTAssertEqual(reachable.device(mac).symbol, SharedSymbols.sourceMac)
        XCTAssertEqual(reachable.device("node_phone").symbol, SharedSymbols.sourceIPhone)

        let lastSeen = now.addingTimeInterval(-300)
        let gone = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: pairings, records: [record(lastSuccess: lastSeen)], now: now)
        let time = lastSeen.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(gone.access(owner: mac), .readOnly("MacBook Pro is unreachable since \(time). This chat is read-only."))

        XCTAssertEqual(gone.access(owner: "node_mac_b"), .readOnly("Another device is not paired with this iPhone. This chat is read-only."))
        XCTAssertEqual(gone.device("node_mac_b").kind, .unknown)

        // A pairing from before node ids were exchanged finds its node in the Mac's row.
        let legacy = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: PairedDevices([pairing(node: nil)]),
                                         records: [record(lastSuccess: now)], now: now)
        XCTAssertEqual(legacy.access(owner: mac), .online(pairing(node: nil)))
        let never = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: pairings, records: [], now: now)
        XCTAssertEqual(never.access(owner: mac), .readOnly("MacBook Pro has not synced with this iPhone yet. This chat is read-only."))
    }

    /// Sync step 4e: a device that is not paired with the phone, but synced its `device` record through a Mac, is labelled with its
    /// name and icon. Mac B stays read-only because it is not paired; another phone's session says where it runs (decision 2).
    func testADeviceThatIsNotPairedIsLabelledWithItsSyncedName() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let named = [SyncedDevice(node: "node_mac_b", name: "Studio Mac", kind: .mac), SyncedDevice(node: "node_ipad", name: "Ana's iPad", kind: .phone),
                     SyncedDevice(node: mac, name: "Renamed Mac", kind: .mac), SyncedDevice(node: "node_phone", name: "Old name", kind: .phone)]
        let devices = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: PairedDevices([pairing()]),
                                          records: [record(lastSuccess: now)], named: named, now: now)
        XCTAssertEqual(devices.device("node_mac_b").label, RemoteDeviceLabel(name: "Studio Mac", symbol: SharedSymbols.sourceMac))
        XCTAssertEqual(devices.access(owner: "node_mac_b"), .readOnly("Studio Mac is not paired with this iPhone. This chat is read-only."))
        XCTAssertEqual(devices.device("node_ipad").label, RemoteDeviceLabel(name: "Ana's iPad", symbol: SharedSymbols.sourceIPhone))
        XCTAssertEqual(devices.access(owner: "node_ipad"), .readOnly("This chat runs on Ana's iPad. Continue it there."))
        XCTAssertEqual(devices.device(mac).name, "MacBook Pro", "a paired Mac keeps the name of its Devices row")
        XCTAssertEqual(devices.access(owner: mac), .online(pairing()))
        XCTAssertEqual(devices.device("node_phone").name, "iPhone", "this phone is itself")
        XCTAssertEqual(devices.device("node_elsewhere").kind, .unknown)
    }

    // MARK: Chats list

    /// Mockup 01a: the list holds the sessions of Mac A, newest first, and each device's open chat names its device.
    func testTheChatsListHoldsTheMacsSessionsWithTheirLabels() throws {
        let cache = PhoneCache(directory: directory)
        _ = try cache.database.apply(macSession("mac-open", title: "Fix outbox delete flake", items: [("u1", "user", "Why does it flake?")], current: true)
                                     + macSession("mac-old", title: "Review PR comments", items: [("u2", "user", "Group them")], wall: 1_600_000_000_000))
        let now = Date()
        let devices = PhoneSessionDevices(thisNode: cache.database.nodeID, thisName: "iPhone", pairings: PairedDevices([pairing()]),
                                          records: [record(lastSuccess: now)], now: now)
        let sessions = devices.listed(cache.chats.sessions())
        XCTAssertEqual(sessions.map(\.id), ["mac-open", "mac-old"])
        XCTAssertEqual(sessions.map(\.isLocal), [false, false], "the server runs every session in the cache")
        let labels = devices.labels(current: cache.chats.currentSessions())
        XCTAssertEqual(labels["mac-open"]?.label, RemoteDeviceLabel(name: "MacBook Pro", symbol: SharedSymbols.sourceMac))
        XCTAssertNil(labels["mac-old"], "only a device's open chat carries its label")
    }

    /// #1401 S2: a chat that ran on a phone, on the phone's node before the update or on another phone, is not in the Chats list.
    func testAChatThatRanOnAPhoneIsNotInTheChatsList() throws {
        let cache = PhoneCache(directory: directory)
        cache.chats.save(StoredConversation(id: "unowned", messages: [.init(role: .user, text: "Plan coupons")]))
        _ = try cache.database.apply(macSession("mac-1", title: "From the Mac", items: [("u1", "user", "Hello")])
                                     + macSession("old-phone", title: "From the old phone node", items: [("u2", "user", "Hi")], owner: "node_old_phone")
                                     + macSession("other-phone", title: "From an iPad", items: [("u3", "user", "Hi")], owner: "node_ipad"))
        let now = Date()
        let named = [SyncedDevice(node: "node_old_phone", name: "iPhone", kind: .phone), SyncedDevice(node: "node_ipad", name: "Ana's iPad", kind: .phone)]
        let devices = PhoneSessionDevices(thisNode: cache.database.nodeID, thisName: "iPhone", pairings: PairedDevices([pairing()]),
                                          records: [record(lastSuccess: now)], named: named, now: now)
        XCTAssertEqual(cache.chats.sessions().count, 4, "the cache holds all of them")
        XCTAssertEqual(devices.listed(cache.chats.sessions()).map(\.id), ["mac-1"])
    }

    /// Decision 8: the phone deletes only its own sessions. A Mac session stays, and nothing of it is logged.
    func testOnlyThePhonesOwnSessionsCanBeDeleted() throws {
        let agent = PhoneCache(directory: directory)
        agent.chats.save(StoredConversation(id: "mine", messages: [.init(role: .user, text: "Hi")]))
        _ = try agent.database.apply(macSession("mac-1", title: "From the Mac", items: [("u1", "user", "Hello")]))
        let logged = try agent.database.changes().count
        agent.chats.delete(id: "mac-1")
        XCTAssertNotNil(agent.chats.conversation(id: "mac-1"))
        XCTAssertEqual(try agent.database.changes().count, logged)
        agent.chats.delete(id: "mine")
        XCTAssertNil(agent.chats.conversation(id: "mine"))
        XCTAssertTrue(try agent.database.changes().contains { $0.recordID == "mine" && $0.op == .delete }, "the delete reaches the Macs")
    }

    /// Opening a Mac session shows it read-only, and closing it leaves the session screen.
    func testOpeningAMacSessionShowsItAndClosingLeavesIt() throws {
        let agent = PhoneCache(directory: directory)
        _ = try agent.database.apply(macSession("mac-1", title: "From the Mac", items: [("u1", "user", "Hello"), ("s1", "screenshot", "/tmp/shot.png")]))
        agent.open(sessionID: "mac-1")
        XCTAssertEqual(agent.syncedSession?.id, "mac-1")
        XCTAssertEqual(agent.syncedSession?.messages.last?.image, SyncedImage(node: mac, session: "mac-1", item: "s1"),
                       "the screenshot stays on the Mac; the line names it")
        XCTAssertEqual(agent.chats.agentID(of: "mac-1"), "agent_default")
        agent.closeSyncedSession()
        XCTAssertNil(agent.syncedSession)
    }

    // MARK: Chatting in a Mac session

    private func sessionModel(_ server: MockIronPetServer, session: String) -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let model = ChatModel(client: client, events: events, session: session, onUnauthorized: {})
        model.sessionRetryInterval = .milliseconds(50)
        return model
    }

    /// Mockup 02: while the Mac has another chat open, the session shows as saved. A message goes into it by id, the Mac opens it, and
    /// the reply streams to the phone.
    func testAMessageGoesIntoTheSessionAndTheReplyStreams() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        var chat = server.chat
        chat.threadID = "other"
        chat.items = [RemoteChatItem(id: "o1", kind: "user", text: "Something else")]
        server.chat = chat
        let model = sessionModel(server, session: "th-1")
        model.start()
        defer { model.stop() }
        await waitUntil { model.items.map(\.id) == ["th-1-u", "th-1-a"] }
        XCTAssertEqual(model.items.map(\.text), ["Old question", "Old answer"])
        XCTAssertFalse(model.sessionOpen)
        XCTAssertFalse(model.running, "the Mac's other chat is not this one")

        model.draft = "Open it as a draft"
        await model.send()
        XCTAssertEqual(server.sessionSends.map(\.thread), ["th-1"])
        XCTAssertEqual(server.sessionSends.first?.text, "Open it as a draft")
        XCTAssertNotNil(server.sessionSends.first?.clientID)
        await waitUntil { model.sessionOpen && model.items.contains { $0.text == "Open it as a draft" } }
        XCTAssertEqual(model.items.last?.sender?.kind, "phone", "the Mac stamps the message with the phone")
        XCTAssertTrue(model.outbox.isEmpty)

        server.streamChunk(item: "r1", "Opening")
        server.streamChunk(item: "r1", " the draft now.")
        await waitUntil { model.items.last?.text == "Opening the draft now." }
        XCTAssertEqual(model.items.last?.text, "Opening the draft now.")
    }

    /// Decision 1: while a turn runs on the Mac (409), the message waits and goes again on its own, once.
    func testABusyMacKeepsTheMessageWaitingAndSendsItAgain() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        server.sessionConflicts = 2
        let model = sessionModel(server, session: "th-1")
        model.start()
        defer { model.stop() }
        await waitUntil { !model.items.isEmpty }
        model.draft = "When you are free"
        await model.send()
        XCTAssertEqual(model.outbox.first?.isWaiting, true, "a busy Mac leaves the message waiting, not failed")
        XCTAssertFalse(model.outbox.contains { $0.isFailed })
        await waitUntil { server.sessionSends.count == 1 && model.outbox.isEmpty }
        XCTAssertEqual(server.sessionSends.map(\.text), ["When you are free"])
        XCTAssertTrue(model.outbox.isEmpty)
        XCTAssertEqual(server.count("POST /v1/chat/threads/th-1/messages"), 3)
    }

    /// Aleksandar's answer to the review (option c): leaving a session while a message waits for a busy Mac keeps its chat, which sends
    /// the message once the Mac is free and only then stops. Opening the session again meanwhile finds the same chat with the message.
    func testAWaitingMessageIsSentAfterTheSessionIsLeft() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        server.sessionConflicts = 3
        let chats = SessionChats()
        chats.makeOutbox = { _, _ in MemoryOutboxStore() }
        chats.drainInterval = .milliseconds(50)
        chats.makeModel = { [unowned self] session, _, _ in self.sessionModel(server, session: session) }
        let pairing = PairedDevice(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token, deviceID: "dev-a", nodeID: mac, name: "MacBook Pro")
        let label = RemoteDeviceLabel(name: "MacBook Pro", symbol: SharedSymbols.sourceMac)
        let model = chats.model(session: "th-1", pairing: pairing, agentID: nil, device: label)
        model.start()
        await waitUntil { !model.items.isEmpty }
        model.draft = "Send it when you can"
        await model.send()
        XCTAssertTrue(model.hasUnsentMessages)

        chats.release(session: "th-1")
        XCTAssertTrue(chats.isKept("th-1"), "the chat stays while its message waits")
        XCTAssertTrue(chats.model(session: "th-1", pairing: pairing, agentID: nil, device: label) === model, "reopening finds the same chat")
        chats.release(session: "th-1")

        await waitUntil { server.sessionSends.count == 1 && !chats.isKept("th-1") }
        XCTAssertEqual(server.sessionSends.map(\.text), ["Send it when you can"])
        XCTAssertFalse(chats.isKept("th-1"), "once it went, the chat stops")

        // A chat with nothing to send stops as soon as its screen goes.
        let idle = chats.model(session: "th-2", pairing: pairing, agentID: nil, device: label)
        XCTAssertFalse(idle.hasUnsentMessages)
        chats.release(session: "th-2")
        XCTAssertFalse(chats.isKept("th-2"))
    }

    /// The session's images come from its Mac by session and item, whether or not the Mac has the session open.
    func testASessionsImageComesFromItsMac() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        server.setChatImage(Data([1, 2, 3]), for: "shot-1")
        let model = sessionModel(server, session: "th-1")
        guard case .success(let data) = await model.images.data(for: "shot-1") else { return XCTFail("the image loads from the Mac") }
        XCTAssertEqual(data, Data([1, 2, 3]))
        XCTAssertEqual(server.count("GET /v1/chat/threads/th-1/items/shot-1/file"), 1)
    }
}
