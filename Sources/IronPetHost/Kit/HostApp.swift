import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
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
    /// The agents the chat can start. A test points agent 1 at the stub CLI through it.
    package let registry: AgentRegistry
    package let server: RemoteServer
    package let database: Database
    package let settings: HostSettings
    package let spawner: ProcessSpawner
    package let reviewer: InboxReviewer
    /// Background jobs. The first-run pet drawing runs as one.
    package let jobs: JobService
    /// The first-run helpers the desktop app reaches through `/v1/onboarding/...`.
    package let firstRun: FirstRunHost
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

    package init(settings: HostSettings = HostSettings(), spawner: ProcessSpawner? = nil, petCreator: PetCreator? = nil,
                       now: @escaping () -> Date = Date.init) throws {
        self.settings = settings
        try Paths.ensureRoot()
        let spawner = spawner ?? Self.defaultSpawner
        self.spawner = spawner
        let events = APIEventBus()
        let clients = ClientRegistry()
        database = Database.open(path: Paths.root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        database.compactHistoryInBackground { try SyncLog.pruneReplacedDashboards($0, limit: 5000) }
        UsageStore.shared = UsageStore(database: database)
        let config = ConfigStore.shared
        config.events = events
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
        chat.spawner = spawner
        let registry = AgentRegistry(database: database)
        registry.adoptLegacySettings(pet: config.config.pet)
        chat.attach(registry: registry)
        // The desktop shell's first-run screen lists these, so the user picks an agent that is installed.
        chat.listInstalledAgents()
        let tasks = TaskStore(database: database)
        let bubbleStore = BubbleStore()
        let store = AutomationStore()
        let engine = AutomationEngine(env: .init(spawner: spawner))
        let automations = AutomationService(store: store, engine: engine, database: database)
        let executableFolder = Bundle.main.executableURL?.deletingLastPathComponent()
        api = IronPetAPI(stores: .init(
            tasks: tasks, automations: automations, signals: SignalStore(), bubbles: bubbleStore,
            notifications: NotificationStore(database: database), sessions: SessionStore(), chat: chat,
            meeting: UnsupportedMeetingRecorder(), meetingLibrary: MeetingLibrary(root: Paths.meetings), config: config,
            speech: chat.speech, petAssets: HostPetAssets(root: Paths.root, executableFolder: executableFolder),
            usage: UsageStore.shared, nodeID: NodeIdentity.nodeID(in: database), agents: registry, dashboards: DashboardStore(),
            spawner: spawner), events: events, clients: clients)
        api.session.serverVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        api.attach(sync: database)
        // The parts of the Mac's app that are data and agent work, so the desktop app's Memory, Timeline and inbox review have a host to ask.
        let memoryStore = EntityMemoryStore(database: database)
        EntityMemoryStore.shared = memoryStore
        api.attach(memory: { MemoryMCP.Services(store: memoryStore, index: memoryStore.index) })
        api.attach(journal: JournalAPI(store: JournalStore(database: database)))
        let reviewer = InboxReviewer(store: tasks, reviews: ReviewStore(database: database), spawner: spawner)
        reviewer.automatic = false
        reviewer.config = { config.config.tasks }
        reviewer.agent = { [weak chat] in chat?.agent.id }
        reviewer.post = { [weak chat] text in chat?.postSystemNotice(kind: "inbox-review", text: text, title: "Inbox review", triggersTurn: false) }
        self.reviewer = reviewer
        let jobService = JobService(database: database)
        jobService.spawner = spawner
        jobService.currentAgent = { [weak chat] in chat.map { ($0.agent, $0.model) } }
        jobs = jobService
        let name = settings.name ?? ProcessInfo.processInfo.hostName
        api.attach(jobHost: database, thisName: { name })
        // Keep recordings is a logged setting, so it needs the database even where nothing records yet.
        api.meetings.settingsDatabase = database
        clients.registerLocal(name: name, kind: Self.kind, capabilities: [])

        self.registry = registry
        service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: FileKeyStorage()), now: now)
        service.hostName = { name }
        server = RemoteServer(api: api, service: service, transport: HostTransport.make())
        // The desktop app's voice key and Composio account. The secrets stay in the host's own store.
        let secrets = FileSecretStore.host()
        server.secrets = secrets
        // The built-in agent: its keys stay in the host's secret store, and its download runs on this host's spawner.
        BuiltinAgent.keys = BuiltinAgentKeys(store: secrets)
        BuiltinAgentSetup.shared.spawner = spawner
        Task { await BuiltinAgentSetup.shared.updateIfDue() }
        let petAPI = api.pet
        let creation = PetCreation(creator: petCreator ?? JobPetCreator(jobs: { [jobService] in jobService })) { sheet in
            guard let atlas = Atlas.load(sheet) else { throw PetLibrary.ImportError.notAnAtlas(sheet.lastPathComponent) }
            let stem = sheet.deletingPathExtension().lastPathComponent
            let entry = PetEntry(id: PetLibrary.standardized(sheet.path), name: PetLibrary.displayName(forStem: stem), url: sheet, atlas: atlas)
            petAPI.select(entry)
            return entry.name
        }
        let firstRun = FirstRunHost(spawner: spawner, creation: creation)
        creation.onChange = { [firstRun, weak creation] state in
            firstRun.record(state)
            // The desktop app reads the finished state from `firstRun`, so the request is free for the next one.
            if case .ready = state { creation?.acknowledge() }
        }
        self.firstRun = firstRun
        api.attach(onboardingHost: firstRun)
        server.identityRotated = { [weak self] in try? self?.writeIdentity() }
        server.serveFront = true
        let composio = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        })
        server.composio = composio
        server.composioRedirect = { HostComposioRedirect() }
        server.reviewInbox = { [reviewer] in reviewer.reviewAllNow() }
        // Telegram runs on this host too. A pairing request shows as a bubble the desktop app can answer, and the Integrations page lists it too.
        let telegramTokens = TelegramToken(secrets: secrets)
        let offsetFile = Paths.root.appendingPathComponent("telegram-offset")
        let telegram = TelegramBridge(
            client: TelegramAPI(token: { telegramTokens.load() }), host: api.chat, tokens: telegramTokens,
            storage: .init(
                users: { config.config.telegram.allowedUsers },
                add: { user in config.update { $0.telegram.allowedUsers.append(user) } },
                remove: { id in config.update { $0.telegram.allowedUsers.removeAll { $0.id == id } } },
                offset: { (try? String(contentsOf: offsetFile, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0 },
                setOffset: { try? String($0).write(to: offsetFile, atomically: true, encoding: .utf8) }),
            voiceEnabled: { config.config.voice.enabled },
            transcribe: { [api] audio, name in
                try await api.voice.transcribe(TranscribeRequest(audio: audio, fileName: name, mime: TelegramVoice.mime(for: name)))
            },
            petName: { config.config.pet.name })
        api.attach(telegram: telegram)
        telegram.showPairingRequests(show: { bubbleStore.show($0) }, dismiss: { bubbleStore.dismiss($0) }, petName: { config.config.pet.name })
        if config.config.telegram.enabled { telegram.setEnabled(true) }
        ACPBackend.defaultMCPServers = { MainActor.assumeIsolated { composio.mcpServers } }
        ACPBackend.prepareMCPServers = { _ = await composio.renewIfNeeded() }
        Task { await composio.loadCredential(); composio.scheduleRenewal() }
        if settings.autoAllowPairing {
            service.onPairingRequest = { [service] request in service.decide(request.id, allow: true) }
        }
    }

    package static var defaultSpawner: ProcessSpawner {
        POSIXProcessSpawner()
    }

    /// Where the host writes the certificate (DER) and private key (PEM) of its identity, for the desktop app or a TLS front to read.
    package static var tlsFolder: URL { Paths.root.appendingPathComponent("tls", isDirectory: true) }

    /// Starts listening: plain HTTP on 127.0.0.1 for the desktop shell and the CLI. The host has no TLS of its own, so it refuses any
    /// other address. Returns the port.
    @discardableResult
    package func start() async throws -> Int {
        let config = api.settings.config.remote
        let port = settings.port ?? config.port
        let address = settings.bindAddress ?? ProcessInfo.processInfo.environment["IRONPET_BIND"]
        if let address, address != "none", address != "127.0.0.1" {
            if settings.autoAllowPairing { throw HostError.autoAllowOnNetwork(address) }
            throw HostError.loopbackOnly(address)
        }
        service.identity.ensure()
        try writeIdentity()
        try await server.start(port: port, secureAddress: nil)
        return server.port ?? port
    }

    /// Writes `cert.der` and `key.pem` into `tlsFolder`. The key file is readable by this user only.
    private func writeIdentity() throws {
        let material = service.identity.material
        try FileManager.default.createDirectory(at: Self.tlsFolder, withIntermediateDirectories: true)
        try material.der.write(to: Self.tlsFolder.appendingPathComponent("cert.der"), options: .atomic)
        let key = Self.tlsFolder.appendingPathComponent("key.pem")
        // The file exists with mode 0600 before the key goes in, so the key is never readable by another user, not even briefly.
        try? FileManager.default.removeItem(at: key)
        guard FileManager.default.createFile(atPath: key.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try Data(material.key.pemRepresentation.utf8).write(to: key)
    }

    package func stop() async { await server.stop() }

    /// A link that pairs a client with this host, with a new single-use code, over plain HTTP on 127.0.0.1. Nil while it does not listen.
    package func pairingLink() -> PairingLink? {
        guard let port = server.port, let url = URL(string: "http://127.0.0.1:\(port)") else { return nil }
        return PairingLink(baseURL: url, code: service.newPairingCode().code)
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
    case loopbackOnly(String)

    package var errorDescription: String? {
        switch self {
        case .autoAllowOnNetwork(let address):
            return "--auto-allow would let any device on the network pair without an Allow, and \(address) is on the network. The host listens on 127.0.0.1 only."
        case .loopbackOnly(let address):
            return "the host listens on 127.0.0.1 only, so it cannot bind \(address). A phone on the network needs a TLS front."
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
