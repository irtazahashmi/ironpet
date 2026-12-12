import Foundation
import IronPetCore
import IronPetKit
import IronPetServer

/// What the host listens on.
package struct HostSettings: Sendable {
    package init(port: Int? = nil, bindAddress: String? = nil, name: String? = nil, autoAllowPairing: Bool = false) {
        self.autoAllowPairing = autoAllowPairing || ProcessInfo.processInfo.environment["IRONPET_AUTO_ALLOW"] == "1"
        self.port = port
        self.bindAddress = bindAddress
        self.name = name
    }

    /// The port of both listeners. Nil uses `remote.port` from the config, which is the Mac app's port when the user has not changed it.
    package var port: Int?
    /// The address the HTTPS listener binds for a phone to reach. Nil finds the machine's own network address, and "none" listens on
    /// 127.0.0.1 only. `IRONPET_BIND` sets it from the environment.
    package var bindAddress: String?
    /// The name a paired device shows. Nil uses the machine's name.
    package var name: String?
    /// Allows every pairing request without asking. Smoke tests use it. `IRONPET_AUTO_ALLOW=1` sets it from the environment.
    package var autoAllowPairing = false
}

/// IronPetCore without a Mac: the stores and the API on the data folder, a paired-devices service, and the remote server over them.
/// The desktop shell, the iPhone app and the CLI all reach it through the API that `docs/protocol.md` describes.
@MainActor
package final class HostApp {
    package let api: IronPetAPI
    package let service: RemoteService
    package let server: RemoteServer
    package let database: Database
    package let settings: HostSettings
    package let spawner: ProcessSpawner
    /// The kind this host reports for itself to a client: `windows` on Windows, `mac` on macOS and `cli` elsewhere.
    package nonisolated static var kind: ClientKind {
        #if os(Windows)
        return .windows
        #elseif os(macOS)
        return .mac
        #else
        return .cli
        #endif
    }

    package init(settings: HostSettings = HostSettings(), spawner: ProcessSpawner? = nil, now: @escaping () -> Date = Date.init) throws {
        self.settings = settings
        try Paths.ensureRoot()
        let spawner = spawner ?? Self.defaultSpawner
        self.spawner = spawner
        let events = APIEventBus()
        let clients = ClientRegistry()
        database = Database.open(path: Paths.root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        UsageStore.shared = UsageStore(database: database)
        let config = ConfigStore.shared
        config.events = events
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
        chat.spawner = spawner
        let registry = AgentRegistry(database: database)
        registry.adoptLegacySettings(pet: config.config.pet)
        chat.attach(registry: registry)
        let tasks = TaskStore(database: database)
        let store = AutomationStore()
        let engine = AutomationEngine(env: .init(spawner: spawner))
        let automations = AutomationService(store: store, engine: engine, database: database)
        let executableFolder = Bundle.main.executableURL?.deletingLastPathComponent()
        api = IronPetAPI(stores: .init(
            tasks: tasks, automations: automations, signals: SignalStore(), bubbles: BubbleStore(),
            notifications: NotificationStore(database: database), sessions: SessionStore(), chat: chat,
            meeting: UnsupportedMeetingRecorder(), meetingLibrary: MeetingLibrary(root: Paths.meetings), config: config,
            speech: chat.speech, petAssets: HostPetAssets(root: Paths.root, executableFolder: executableFolder),
            usage: UsageStore.shared, nodeID: NodeIdentity.nodeID(in: database), agents: registry, dashboards: DashboardStore(),
            spawner: spawner), events: events, clients: clients)
        api.session.serverVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        api.attach(sync: database)
        let name = settings.name ?? ProcessInfo.processInfo.hostName
        api.attach(jobHost: database, thisName: { name })
        clients.registerLocal(name: name, kind: Self.kind, capabilities: [])

        service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: FileKeyStorage()), now: now)
        service.hostName = { name }
        server = RemoteServer(api: api, service: service, transport: HostTransport.make())
        if settings.autoAllowPairing {
            service.onPairingRequest = { [service] request in service.decide(request.id, allow: true) }
        }
    }

    package static var defaultSpawner: ProcessSpawner {
        #if os(Windows)
        return FoundationProcessSpawner()
        #else
        return POSIXProcessSpawner()
        #endif
    }

    /// Starts listening: HTTP on 127.0.0.1 for the desktop shell and the CLI, and HTTPS on the network address for a phone. Returns the
    /// port and the address the HTTPS listener took, nil when there is none.
    @discardableResult
    package func start() async throws -> (port: Int, secureAddress: String?) {
        let config = api.settings.config.remote
        let port = settings.port ?? config.port
        var address = settings.bindAddress ?? ProcessInfo.processInfo.environment["IRONPET_BIND"]
        if address == nil, !config.address.isEmpty, RemoteEndpointText.isIPv4(config.address) { address = config.address }
        if address == nil { address = await HostNetwork.primaryIPv4() }
        if address == "none" { address = nil }
        // Anyone on the network could pair without an Allow, so auto-allow is for a host that listens on this machine only.
        if settings.autoAllowPairing, let address, address != "127.0.0.1" { throw HostError.autoAllowOnNetwork(address) }
        service.identity.ensure()
        try await server.start(port: port, secureAddress: address)
        return (server.port ?? port, server.secureAddress)
    }

    package func stop() async { await server.stop() }

    /// A link that pairs a client with this host, with a new single-use code. `network` is the HTTPS link a phone pins by its
    /// certificate, and `loopback` is the plain HTTP link for a client on this machine. Nil when the host does not listen that way.
    package func pairingLink(network: Bool) -> PairingLink? {
        guard let port = server.port else { return nil }
        let code = service.newPairingCode().code
        if network {
            guard let address = server.secureAddress, let fingerprint = server.servedFingerprint,
                  let url = URL(string: "https://\(address):\(port)") else { return nil }
            return PairingLink(baseURL: url, code: code, fingerprint: fingerprint)
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)") else { return nil }
        return PairingLink(baseURL: url, code: code)
    }

    /// The `ironpet://pair` text of a link, which the iPhone app scans or pastes.
    package static func text(of link: PairingLink) -> String {
        var parts = URLComponents()
        parts.scheme = "ironpet"
        parts.host = "pair"
        parts.queryItems = [URLQueryItem(name: "u", value: link.baseURL.absoluteString), URLQueryItem(name: "c", value: link.code)]
            + (link.fingerprint.map { [URLQueryItem(name: "f", value: $0)] } ?? [])
        return parts.string ?? ""
    }
}

package enum HostError: Error, LocalizedError, Equatable {
    case autoAllowOnNetwork(String)

    package var errorDescription: String? {
        switch self {
        case .autoAllowOnNetwork(let address):
            return "--auto-allow would let any device on the network pair without an Allow, and the host would listen on \(address). Use --bind none or --bind 127.0.0.1 with it."
        }
    }
}

/// The checks the host shares with the Mac app's address picker.
enum RemoteEndpointText {
    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in Int(part).map { (0...255).contains($0) && String($0) == part } ?? false }
    }
}
