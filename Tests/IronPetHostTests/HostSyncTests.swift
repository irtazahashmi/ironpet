import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetServer

/// A secret store that can be locked: a read without a prompt then throws `interactionNeeded`, as the Keychain does after an update
/// changed the app's signature. It counts the reads that were allowed to show a dialog.
private final class LockableSecrets: SecretStore, @unchecked Sendable {
    /// The store every host test that touches voices shares, so the voice key is the same in each (see `HostVoiceSyncTests.secrets`).
    private let inner = HostVoiceSyncTests.secrets
    private let lock = NSLock()
    private var isLocked = false
    private var prompted = 0

    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }
    var promptedReads: Int { lock.withLock { prompted } }

    func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: false) }
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        let blocked: Bool = lock.withLock {
            if allowingPrompt { prompted += 1 }
            return isLocked && !allowingPrompt
        }
        if blocked { throw SecretStoreError.interactionNeeded }
        return try inner.get(service: service, account: account)
    }
    func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
    func accounts(service: String) throws -> [String] { try inner.accounts(service: service) }
}

/// A second server in this process with a database of its own: the Mac the host pairs to. Two `HostApp`s cannot share a process,
/// because both read `Paths.root`, so the other side is the same remote API over a bare `IronPetAPI`.
@MainActor
private final class PeerServer {
    let database: Database
    let api: IronPetAPI
    let service: RemoteService
    let server: RemoteServer
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-peer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        database = Database.open(path: nil, migrations: AppMigrations.all).database
        let spawner = HostApp.defaultSpawner
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
        chat.spawner = spawner
        let automations = AutomationService(
            store: AutomationStore(paths: AutomationPaths(file: folder.appendingPathComponent("automations.json"),
                                                          directory: folder.appendingPathComponent("automations")), defaults: { [] }, watch: false),
            engine: AutomationEngine(env: .init(spawner: spawner)), database: database)
        api = IronPetAPI(stores: .init(
            tasks: TaskStore(database: database), automations: automations, signals: SignalStore(), bubbles: BubbleStore(),
            notifications: NotificationStore(database: database), sessions: SessionStore(), chat: chat, meeting: UnsupportedMeetingRecorder(),
            meetingLibrary: MeetingLibrary(root: folder.appendingPathComponent("meetings")), config: ConfigStore(memory: Config()), speech: chat.speech,
            files: FolderFileIntake(directory: folder.appendingPathComponent("attachments")), nodeID: NodeIdentity.nodeID(in: database),
            dashboards: DashboardStore(paths: DashboardPaths(root: folder.appendingPathComponent("dashboards")), watch: false), spawner: spawner),
                       events: APIEventBus(), clients: ClientRegistry())
        api.attach(sync: database)
        service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()))
        service.hostName = { "Peer Mac" }
        service.onPairingRequest = { [service] request in service.decide(request.id, allow: true) }
        server = RemoteServer(api: api, service: service, transport: HostTransport.make())
    }

    func start() async throws { try await server.start(port: 0, secureAddress: nil) }
    func stop() async {
        await server.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    func link() throws -> PairingLink {
        PairingLink(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(server.port))")), code: service.newPairingCode().code)
    }
}

/// The host as a sync client (#1289): it syncs with the Macs it paired to in both directions, as the Mac app does, while it listens.
@MainActor
final class HostSyncTests: XCTestCase {
    private var host: HostApp?
    private var peer: PeerServer?

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-sync-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        await host?.stop()
        await peer?.stop()
        host = nil
        peer = nil
        AgentRegistry.live = nil
        ChatDevices.shared = nil
    }

    private func startHost(secrets: any SecretStore) async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Sync host", autoAllowPairing: true), secrets: secrets)
        try await app.start()
        host = app
        try HostVoiceSyncTests.dropRowsSealedByOtherHosts(app)
        // A page that holds a sealed voice or word term cannot be read before the voice key has loaded, and the loop then waits for its
        // next round. A host that has voices syncs after the key is in, so the tests wait for it too.
        if let voices = app.api.meetings.regenerator.voiceStore as VoiceStore? { try await poll { voices.keyReady() } }
        return app
    }

    private func startPeer() async throws -> PeerServer {
        let node = try PeerServer()
        try await node.start()
        peer = node
        return node
    }

    private func poll(_ timeout: TimeInterval = 15, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func suggest(_ api: IronPetAPI, _ title: String, key: String) {
        _ = api.tasks.suggest(SuggestTaskRequest(draft: .init(key: key, title: title, due: nil), kind: .pr, sourceRef: "pr:\(key)"))
    }

    private func has(_ api: IronPetAPI, _ title: String) -> Bool { api.tasks.suggestions.contains { $0.title == title } }

    /// Pairs the host to the peer and waits for the first round.
    private func pairHost(_ app: HostApp, to node: PeerServer) async throws -> SyncLoop {
        let clients = try XCTUnwrap(app.api.syncClients)
        _ = try await clients.pair(try node.link(), deviceName: "Sync host")
        let nodeID = try XCTUnwrap(NodeIdentity.nodeID(in: node.database))
        let loop = try XCTUnwrap(clients.loop(for: nodeID))
        try await poll { loop.lastSynced != nil }
        XCTAssertNil(loop.lastError)
        return loop
    }

    /// The desktop app's Devices request: the host's `GET /v1/devices` as a paired same-computer client.
    private func devices(_ app: HostApp) async throws -> [String: Any] {
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Sync desk \(UUID().uuidString.prefix(6))",
                                           nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(try XCTUnwrap(app.server.port))/v1/devices")!)
        request.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// #1391: `POST /v1/sync/changes` over HTTP passes a sealed voice row, because the host attaches `SyncVoices` and opens it with its key.
    func testTheSyncRouteAnswersPastASealedVoiceOfTheHost() async throws {
        let app = try await startHost(secrets: HostVoiceSyncTests.secrets)
        let store = try XCTUnwrap(app.api.meetings.regenerator.voiceStore)
        try await poll { store.keyReady() }
        XCTAssertNotNil(store.enroll(name: "Ana", embedding: (0..<192).map { Float($0 % 7) / 7 + 0.1 }, seconds: 20))
        defer { store.forgetAll() }
        let paired = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "Sync phone \(UUID().uuidString.prefix(6))",
                                           nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)
        let page = try await client.syncChanges(since: [:], limit: 1000)
        let centroid = try XCTUnwrap(page.changes.first { $0.recordType == SyncLog.voice && $0.field == SyncLog.voiceCentroid })
        XCTAssertFalse(centroid.value.isEmpty)
        XCTAssertNotEqual(centroid.value, "null")
    }

    /// S1: a task added on either server shows up on the other.
    func testATaskAddedOnEitherServerReachesTheOther() async throws {
        let app = try await startHost(secrets: HostVoiceSyncTests.secrets)
        let node = try await startPeer()
        suggest(app.api, "Reply to Maya", key: "a")
        suggest(node.api, "Book the venue", key: "b")
        _ = try await pairHost(app, to: node)
        try await poll { self.has(app.api, "Book the venue") && self.has(node.api, "Reply to Maya") }
        XCTAssertTrue(has(app.api, "Book the venue"))
        XCTAssertTrue(has(node.api, "Reply to Maya"))

        // After the pairing, a new task goes the same way within a round.
        suggest(node.api, "Send the invoice", key: "c")
        suggest(app.api, "Call the printer", key: "d")
        app.api.syncClients?.syncAll()
        try await poll { self.has(app.api, "Send the invoice") && self.has(node.api, "Call the printer") }
        XCTAssertTrue(has(app.api, "Send the invoice"))
        XCTAssertTrue(has(node.api, "Call the printer"))
    }

    /// S2: a token the store cannot read without the user pauses that peer. No read asks for a dialog, and the Devices list says why.
    func testAPeerWhoseTokenNeedsTheUserPausesAndTheDevicesListSaysWhy() async throws {
        let secrets = LockableSecrets()
        let app = try await startHost(secrets: secrets)
        let node = try await startPeer()
        _ = try await pairHost(app, to: node)
        let nodeID = try XCTUnwrap(NodeIdentity.nodeID(in: node.database))
        let before = try await devices(app)
        XCTAssertEqual(before["keychain_access_needed"] as? Bool, false)

        // The store locks, then the server starts its sync again, as at a launch after an update.
        secrets.locked = true
        app.stopSync()
        app.startSync()
        let clients = try XCTUnwrap(app.api.syncClients)
        try await poll { clients.keychainAccessNeeded }
        XCTAssertTrue(clients.keychainAccessNeeded)
        XCTAssertNil(clients.loop(for: nodeID), "the paused peer has no loop")
        XCTAssertEqual(secrets.promptedReads, 0, "no read asked for a dialog")
        suggest(node.api, "Paused task", key: "p")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(has(app.api, "Paused task"))

        let list = try await devices(app)
        XCTAssertEqual(list["keychain_access_needed"] as? Bool, true)
        let row = try XCTUnwrap((list["peers"] as? [[String: Any]])?.first { $0["node"] as? String == nodeID })
        XCTAssertEqual(row["syncing"] as? Bool, false)
        XCTAssertNotNil(row["paused"] as? String)

        // The user allows access: the loop starts and the paused task arrives.
        secrets.locked = false
        await clients.grantKeychainAccess()
        try await poll { self.has(app.api, "Paused task") }
        XCTAssertTrue(has(app.api, "Paused task"))
        XCTAssertFalse(clients.keychainAccessNeeded)
    }

    /// S3: while the host is stopped nothing syncs, and the first round after it starts brings what waited.
    func testNothingSyncsWhileTheServerIsStoppedAndTheNextRoundSucceedsAfterItStarts() async throws {
        let app = try await startHost(secrets: HostVoiceSyncTests.secrets)
        let node = try await startPeer()
        _ = try await pairHost(app, to: node)
        let clients = try XCTUnwrap(app.api.syncClients)

        await app.stop()
        XCTAssertTrue(clients.running.isEmpty, "stopping the host stops the loops")
        suggest(node.api, "While stopped", key: "s")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(has(app.api, "While stopped"))

        try await app.start()
        let restarted = try XCTUnwrap(app.api.syncClients)
        let nodeID = try XCTUnwrap(NodeIdentity.nodeID(in: node.database))
        try await poll { restarted.loop(for: nodeID) != nil }
        try await poll { self.has(app.api, "While stopped") }
        XCTAssertTrue(has(app.api, "While stopped"))
    }
}
