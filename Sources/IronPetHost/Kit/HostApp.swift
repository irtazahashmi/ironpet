import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetCore
import IronPetKit
import IronPetServer
import NIOCore
import NIOPosix

/// What the host listens on.
package struct HostSettings: Sendable {
    package init(port: Int? = nil, bindAddress: String? = nil, name: String? = nil, autoAllowPairing: Bool = false) {
        self.autoAllowPairing = autoAllowPairing || ProcessInfo.processInfo.environment["IRONPET_AUTO_ALLOW"] == "1"
        // `--port`, else `IRONPET_PORT`, else nil, which `HostApp.start` reads from `remote.port` (47380 unless the user changed it).
        self.port = port ?? ProcessInfo.processInfo.environment["IRONPET_PORT"].flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil }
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
    /// Where the agents' hook files go. Nil uses the user's own folders, except that a host with its own `IRONPET_ROOT` installs none.
    package var hookLocations: HookInstaller.Locations?
    /// The folder the skills are installed under, as a user's home. Nil uses `RemoteSkills.home()`.
    package var skillsHome: URL?
    /// The speech helper to use instead of `ironpet-speech`, for tests. Nil finds the helper beside the host on Windows and Linux.
    package var speechHelper: SpeechHelperTransport?
    /// How long `HostApp.start` keeps trying to bind a port that another process still holds, such as the app that is closing.
    /// Seconds between ticks of the automation clock. `IRONPET_AUTOMATION_TICK` sets it, for tests.
    package var automationTick: TimeInterval = ProcessInfo.processInfo.environment["IRONPET_AUTOMATION_TICK"].flatMap(TimeInterval.init).flatMap { $0 >= 0.2 ? $0 : nil } ?? 30
    package var bindTimeout: TimeInterval = ProcessInfo.processInfo.environment["IRONPET_BIND_TIMEOUT"].flatMap(TimeInterval.init) ?? 10
}

/// IronPetCore without a Mac: the stores and the API on the data folder, a paired-devices service, and the remote server over them.
/// The desktop shell, the iPhone app and the CLI all reach it through the API that `docs/protocol.md` describes.
@MainActor
package final class HostApp {
    /// The file the Linux and Windows packages write next to `IronPetHost`: one line, `<version>` or `<version>+<build>`.
    nonisolated package static let versionFileName = "IronPetHost.version"

    /// The release version of this server, which the desktop app compares with its own. On a Mac it is the bundle's
    /// `CFBundleShortVersionString`. Without one, it is the first line of `IronPetHost.version` in `executableFolder`, up to a `+`.
    /// With neither it is "dev", which never makes the app replace a running server.
    nonisolated package static func releaseVersion(bundle: Bundle, executableFolder: URL?) -> String {
        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty { return version }
        return versionFileLine(in: executableFolder)?.version ?? "dev"
    }

    /// The build number: `CFBundleVersion`, else the part after the `+` of `IronPetHost.version`, else "dev".
    nonisolated package static func releaseBuild(bundle: Bundle, executableFolder: URL?) -> String {
        if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty { return build }
        return versionFileLine(in: executableFolder)?.build ?? "dev"
    }

    nonisolated private static func versionFileLine(in folder: URL?) -> (version: String, build: String?)? {
        guard let folder,
              let text = try? String(contentsOf: folder.appendingPathComponent(versionFileName), encoding: .utf8) else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let parts = line.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let version = parts.first, !version.isEmpty else { return nil }
        return (version, parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil)
    }

    package let api: IronPetAPI
    package let service: RemoteService
    /// The agents the chat can start. A test points agent 1 at the stub CLI through it.
    package let registry: AgentRegistry
    package let server: RemoteServer
    /// The tools of the devices with an open tool channel (phones and desktop apps), offered to this host's agents. A call that needs
    /// approval waits on `desktopApprovals`.
    package let deviceTools: DeviceTools
    /// Desktop-control, settings and device-tool approvals. Each shows as a bubble and waits for Allow, Deny or 120 s.
    package let desktopApprovals: DesktopApprovals
    package let database: Database
    package let settings: HostSettings
    package let spawner: ProcessSpawner
    /// The process groups this host started, which `stop` ends and a later host sweeps after a kill.
    package let groups: AgentGroups
    /// The automations and their clock. `start` ticks the clock, so a due automation runs with no client connected.
    package let automationService: AutomationService
    private var automationClock: Task<Void, Never>?
    /// The bubbles the desktop app lists.
    package let bubbles: BubbleStore
    /// The pass at launch that installs and updates skills. Tests wait for it.
    package var skillsPass: Task<Void, Never>?
    /// Runs one chat per enabled agent. It stops with the host, before the open chats are saved.
    private var supervisor: AgentSupervisor?
    /// Called after `POST /v1/server/quit` has answered. `IronPetHost` stops the host and exits there.
    package var onQuit: (() -> Void)?
    /// What a platform adds to the host. `main.swift` registers these before `start`: on macOS `IronPetMacServer` adds its services
    /// (speech, capture, meetings, the terminal) here, because HostKit cannot import it. Each `startup` runs once the listeners are up,
    /// after the built-in services. Each `shutdown` runs in `stop`, before the listeners close.
    package struct Extension {
        package init(name: String, startup: @escaping @MainActor (HostApp) async throws -> Void = { _ in },
                     shutdown: @escaping @MainActor (HostApp) async -> Void = { _ in }) {
            self.name = name
            self.startup = startup
            self.shutdown = shutdown
        }

        package var name: String
        package var startup: @MainActor (HostApp) async throws -> Void
        package var shutdown: @MainActor (HostApp) async -> Void
    }

    package private(set) var extensions: [Extension] = []

    package func add(_ extension: Extension) { extensions.append(`extension`) }
    package let reviewer: InboxReviewer
    /// Background jobs. The first-run pet drawing runs as one.
    package let jobs: JobService
    /// The first-run helpers the desktop app reaches through `/v1/onboarding/...`.
    package let firstRun: FirstRunHost
    /// The jobs the Mac app runs on a schedule: memory learning, inbox scan, journal, brief, welcome back (`HostApp+Jobs.swift`).
    package let hostJobs: HostJobs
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

    /// The Composio account, whose credential stays in this process: agents reach Composio's tools through `agentListener` and never hold it.
    package let composio: ComposioAPI
    /// Direct and custom MCP connections.
    package let connections: ConnectionsAPI
    /// The three app tools (`apps_search`, `apps_describe`, `apps_call`) over the connections and Composio.
    #if os(macOS)
    private lazy var apps = AppsService(connections: connections, composio: composio, approver: api.appsApprover())
    #else
    private lazy var apps = AppsService(connections: connections, composio: composio, approver: api.appsApprover(), calendarHint: true)
    #endif
    /// The loopback listener behind `ironpet mcp`, running while the host does.
    private var agentListener: AgentListener?
    /// The speech helper once `start` has wired it. Nil on a host that has none, such as the Mac's.
    package internal(set) var speechHelper: SpeechHelperTransport?
    /// The coding agents' hooks and sessions.
    let hooks = HostHooks()
    /// The port this host wrote to `Paths.portFile`, nil when it left a running app's file alone.
    private var publishedPort: Int?
    /// The token a request to `agentListener` carries. Also in `Paths.tokenFile`, readable by this user only.
    private let agentToken: String
    /// The host's secret store: the peer tokens of the sync clients are in it, next to the voice key and the Composio account.
    package let secretStore: any SecretStore
    /// The change log of the files (threads, meetings, dashboards). `SyncFiles.shared` while this host runs.
    private let syncLog: SyncFiles
    /// The saved API keys (Settings, API keys). Their values are in `secretStore`, and the features read them through this list.
    package let apiKeys: APIKeys
    /// Drafts replies for a window another computer read (`POST /v1/reply-draft/compose`). The Mac's capture extension gives it the capture store.
    package let replyComposer: ReplyComposer

    package init(settings: HostSettings = HostSettings(), spawner: ProcessSpawner? = nil, petCreator: PetCreator? = nil,
                 secrets injectedSecrets: (any SecretStore)? = nil,
                 composioTransport: @escaping ComposioOAuth.Transport = { request in
                     let (data, response) = try await URLSession.shared.data(for: request)
                     return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
                 },
                 now: @escaping () -> Date = Date.init) throws {
        self.settings = settings
        try Paths.ensureRoot()
        // A host that was killed leaves the groups it started. They are stopped before this one starts any.
        let groups = AgentGroups(file: Paths.root.appendingPathComponent("agent-groups.json"))
        groups.sweep()
        self.groups = groups
        let spawner = GroupRecordingSpawner(inner: spawner ?? Self.defaultSpawner, groups: groups)
        self.spawner = spawner
        let events = APIEventBus()
        let clients = ClientRegistry()
        database = Database.open(path: Paths.root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all).database
        database.compactHistoryInBackground { try SyncLog.pruneReplacedDashboards($0, limit: 5000) }
        UsageStore.shared = UsageStore(database: database)
        let chatState = ChatStateStore(database: database)
        ChatStateStore.shared = chatState
        let writingStyle = WritingStyleStore(database: database)
        WritingStyleStore.shared = writingStyle
        ThreadStore.database = database
        MeetingStore.database = database
        // The change log of the files, as in the Mac app. It is set before `DashboardStore()` below, whose `assignHosts` reads the node
        // id from it, and the dashboard views, threads and meetings the host saves are logged for the phones that sync. The catch-up of
        // files saved before this launch is not scheduled here.
        let syncFiles = SyncFiles(database: database)
        syncLog = syncFiles
        SyncFiles.shared = syncFiles
        // Scripts that came from another computer name its home folder. Fix them before the stores read the files (`DataFolderPaths`).
        DataFolderPaths.rewrite(database: database)
        let config = ConfigStore.shared
        let migration = StorageMigration.run(appSupport: Self.legacyAppSupport, defaults: nil, database: database, chatState: chatState, writingStyle: writingStyle)
        if migration.migratedDesktopSettings { config.reload() }
        config.events = events
        // `restore` stays false because the host keeps nothing in `UserDefaults`, which every host on the computer shares whatever its
        // `IRONPET_ROOT`. The open chat is kept in `ironpet.db`.
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput(), openThreads: chatState)
        chat.spawner = spawner
        let registry = AgentRegistry(database: database)
        registry.adoptLegacySettings(pet: config.config.pet)
        chat.attach(registry: registry)
        // The desktop shell's first-run screen lists these, so the user picks an agent that is installed.
        chat.listInstalledAgents()
        let tasks = TaskStore(database: database)
        let bubbleStore = BubbleStore()
        bubbles = bubbleStore
        let approvals = Self.makeDesktopApprovals(on: bubbleStore)
        desktopApprovals = approvals
        let signals = SignalStore()
        // Permission requests from background jobs. They wait for an answer for as long as the Mac app lets them.
        let permissions = BackgroundPermissions(signals: signals, timeout: { TimeInterval(ConfigStore.shared.config.jobs.permissionTimeoutMinutes * 60) })
        let sessions = SessionStore()
        let store = AutomationStore()
        let engine = AutomationEngine(env: .init(spawner: spawner))
        let automations = AutomationService(store: store, engine: engine, database: database)
        automationService = automations
        let executableFolder = Bundle.main.executableURL?.deletingLastPathComponent()
        let meetingLibrary = MeetingLibrary(root: Paths.meetings)
        api = IronPetAPI(stores: .init(
            tasks: tasks, automations: automations, signals: signals, bubbles: bubbleStore,
            notifications: NotificationStore(database: database), sessions: sessions, chat: chat,
            meeting: UnsupportedMeetingRecorder(), meetingLibrary: meetingLibrary, config: config,
            speech: chat.speech, petAssets: HostPetAssets(root: Paths.root, executableFolder: executableFolder),
            usage: UsageStore.shared, permissions: permissions, nodeID: NodeIdentity.nodeID(in: database), agents: registry, dashboards: DashboardStore(),
            spawner: spawner, writingStyle: writingStyle), events: events, clients: clients)
        api.chats.makeSession = { [spawner, chatState] id in
            let session = ChatSession(restore: false, agentID: id, openThreads: chatState)
            session.spawner = spawner
            return session
        }
        // One chat per enabled agent, as the Mac app's `AppDelegate+Agents.swift` does. Without it, a second pet the desktop app enables
        // has no chat to serve and its sidebar row disappears.
        let supervisor = AgentSupervisor(registry: registry, launcher: api.chats)
        self.supervisor = supervisor
        supervisor.reconcile()
        // The server has no pet window. A trick goes to the desktop apps that show the pet, as a `pet.trick` event.
        api.pet.trickNames = { PetTrick.allCases.map(\.rawValue) }
        api.pet.tricksPlayOnClients = true
        api.session.serverVersion = Self.releaseVersion(bundle: .main, executableFolder: executableFolder)
        api.attach(sync: database)
        // The parts of the Mac's app that are data and agent work, so the desktop app's Memory, Timeline and inbox review have a host to ask.
        let memoryStore = EntityMemoryStore(database: database)
        EntityMemoryStore.shared = memoryStore
        meetingLibrary.onSpeakerNamed = { [memoryStore] name, folder in
            _ = memoryStore.noteMention(EntityMemoryStore.SeenEntity(name: name, type: .person),
                                        source: "meeting:" + folder.lastPathComponent)
            memoryStore.index.indexMeeting(folder)
        }
        api.attach(memory: { MemoryMCP.Services(store: memoryStore, index: memoryStore.index) })
        let reviewer = InboxReviewer(store: tasks, reviews: ReviewStore(database: database), spawner: spawner)
        reviewer.automatic = false
        reviewer.config = { config.config.tasks }
        reviewer.agent = { [weak chat] in chat?.agent.id }
        reviewer.post = { [weak chat] text in chat?.postSystemNotice(kind: "inbox-review", text: text, title: "Inbox review", triggersTurn: false) }
        self.reviewer = reviewer
        let jobService = JobService(database: database)
        jobService.spawner = spawner
        jobService.permissions = permissions
        jobService.currentAgent = { [weak chat] in chat.map { ($0.agent, $0.model) } }
        jobs = jobService
        let name = settings.name ?? HostName.resolve(saved: config.config.remote.machineName)
        api.attach(jobHost: database, thisName: { name })
        // Keep recordings is a logged setting, so it needs the database even where nothing records yet.
        api.meetings.settingsDatabase = database
        clients.registerLocal(name: name, kind: Self.kind, capabilities: [])

        self.registry = registry
        service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: FileKeyStorage()), now: now)
        service.hostName = { name }
        server = RemoteServer(api: api, service: service, transport: HostTransport.make())
        Self.installTerminalSpawner(on: server)
        let channels = server.toolChannels
        let paired = service
        let tools = DeviceTools(asker: { [paired] in paired.store.nodeID }, approver: { title, detail, runsOn in await approvals.ask(DesktopApproval(title: title, detail: detail, runsOn: runsOn.isEmpty ? nil : runsOn)) }, paired: { [paired] in
            paired.store.devices().map { (id: $0.id, name: $0.name) }
        }, targets: {
            channels.reachable.map { DeviceToolTarget(id: $0.id, name: $0.name, remote: ChannelDeviceRemote(channels: channels, device: $0)) }
        })
        deviceTools = tools
        ChatDevices.connectedDesktops = { Set(channels.reachable.map(\.id)) }
        automations.deviceCommands = DeviceCommands(channels: { channels }, devices: { paired.store.devices() })
        ChatSession.deviceRanNode = { [weak tools] name in tools?.ranNode(forToolNamed: name) }
        ChatSession.deviceRanName = { [weak tools] name in tools?.ranName(forToolNamed: name) }
        // The desktop app's voice key and Composio account. The secrets stay in the host's own store.
        let secrets = injectedSecrets ?? FileSecretStore.host()
        secretStore = secrets
        let apiKeys = APIKeys(secrets: secrets, config: config)
        self.apiKeys = apiKeys
        let replyComposer = ReplyComposer(api: api, spawner: spawner)
        self.replyComposer = replyComposer
        server.replyComposer = replyComposer
        api.apiKeys = apiKeys
        // The voice server's key. Without it a host sends transcription and speech requests to the online service with no key.
        api.voice.voiceKey = VoiceKey(store: secrets, keys: apiKeys)
        APIKeys.live = apiKeys
        server.secrets = secrets
        server.permissionProbe = HostServerPermissionProbe.make()
        server.skills = SkillManager(home: settings.skillsHome ?? RemoteSkills.home())
        #if os(macOS)
        server.keyImporter = HostMacSecrets.shared.importer
        #endif
        let composio = ComposioAPI(store: ComposioCredentialStore(store: secrets, keys: apiKeys), transport: composioTransport, known: ComposioKnownApps.standard())
        self.composio = composio
        connections = ConnectionsAPI(store: ConnectionStore.standard(), secrets: ConnectionSecrets(store: secrets), composio: composio)
        agentToken = try Self.loadAgentToken()
        // The built-in agent: its keys stay in the host's secret store, and its download runs on this host's spawner.
        BuiltinAgent.keys = BuiltinAgentKeys(store: secrets, registry: apiKeys)
        BuiltinAgentSetup.shared.spawner = spawner
        Task { await BuiltinAgentSetup.shared.updateIfDue() }
        // Claude Code's download and sign-in run on this host's spawner, and a ChatGPT sign-in keeps its tokens in the host's secret store.
        ClaudeAgentSetup.shared.spawner = spawner
        Task { await ClaudeAgentSetup.shared.updateIfDue() }
        ChatGPTAccount.shared.configure(store: ChatGPTCredentialStore(store: secrets), browser: { HostChatGPTBrowser.browser() })
        Task { await ChatGPTAccount.shared.loadCredential() }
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
        api.attach(agentSetup: LiveAgentSetup(spawner: spawner, browser: { HostChatGPTBrowser.browser() }))
        hostJobs = HostJobs(.init(api: api, database: database, spawner: spawner, chat: chat, memory: memoryStore, tasks: tasks, signals: signals,
                                  sessions: sessions, bubbles: bubbleStore, automations: automations, clients: clients, meetings: meetingLibrary,
                                  config: config, now: now))
        server.identityRotated = { [weak self] in try? self?.writeIdentity() }
        server.serveFront = true
        let nodeID = NodeIdentity.nodeID(in: database)
        server.serverControl = RemoteServerControl.Hooks(
            info: { [weak self] in
                let remote = ConfigStore.shared.config.remote
                let build = Self.releaseBuild(bundle: .main, executableFolder: executableFolder)
                return ["version": self?.api.session.serverVersion ?? "dev", "build": build, "schema": AppMigrations.latestVersion,
                        "pid": Int(ProcessInfo.processInfo.processIdentifier), "phone": await HostPhone.current(remote: remote),
                        // What the Bonjour announcement carries, so the phone matches this server to the Mac it paired with.
                        "machineName": name, "nodeId": nodeID]
            },
            quit: { [weak self] in
                // The answer goes out first, then the host stops its agents and exits.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    self?.onQuit?()
                }
            })
        server.composio = composio
        server.connections = connections
        server.composioRedirect = { HostComposioRedirect() }
        server.reviewInbox = { [reviewer] in reviewer.reviewAllNow() }
        // Telegram runs on this host too. A pairing request shows as a bubble the desktop app can answer, and the Integrations page lists it too.
        let telegramTokens = TelegramToken(secrets: secrets, keys: apiKeys)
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
        // A key that is replaced or picked changes what Composio signs in with and what Telegram polls with, so both read it again.
        apiKeys.didChange = { [weak telegram] in
            Task { await composio.reloadCredential() }
            telegram?.refreshToken()
        }
        // Moves the keys of earlier versions into the list before Composio reads its credential.
        Task { _ = await apiKeys.migrate(); await composio.loadCredential(); composio.scheduleRenewal() }
        // Every agent session gets ironpet's own entry, and Composio's tools come through it, so no session holds the credential.
        if let executable = Bundle.main.executablePath {
            let servers = MCPEndpoint.defaultServers(executable: executable, isolatedRoot: Paths.isIsolated ? Paths.root.path : nil)
            ACPBackend.defaultMCPServers = { servers }
        }
        showPairingBubbles(on: bubbleStore)
        raiseBubbles(on: bubbleStore, signals: signals, sessions: sessions, permissions: permissions)
        wireAutomationReports(permissions: permissions)
        if settings.autoAllowPairing {
            service.onPairingRequest = { [service] request in service.decide(request.id, allow: true) }
        }
    }

    /// The folder the Swift app and the Windows desktop app keep their old files in (`~/Library/Application Support/IronPet`,
    /// `%APPDATA%\IronPet`). The host never reads it: the migration would delete `desktop-pairing.json` and `desktop-settings.json`
    /// there and add a `sync_peers` row, and the desktop app would then ask for a pairing link.
    package nonisolated static let legacyAppSupport: URL? = nil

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
        wireSpeech()
        wireMeetings()
        try await bind(port: port)
        startAutomationClock()
        hostJobs.start()
        do { try await startAgentListener() } catch {
            hostJobs.stop()
            await server.stop()
            throw error
        }
        startSync()
        startSkillsPass()
        do { for item in extensions { try await item.startup(self) } } catch {
            await stop()
            throw error
        }
        return server.port ?? port
    }

    /// Starts the automations and ticks their clock every `settings.automationTick` seconds, the first tick after five seconds at most.
    /// An automation due while the host was down is caught up by the first tick, like the Mac app's.
    private func startAutomationClock() {
        guard automationClock == nil else { return }
        automationService.start()
        let interval = settings.automationTick
        automationClock = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(5, interval) * 1_000_000_000))
            while !Task.isCancelled, let self {
                self.automationService.engine.tick()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    /// Binds `port`, trying again every quarter second for `settings.bindTimeout` seconds while another process holds it.
    private func bind(port: Int) async throws {
        let deadline = Date().addingTimeInterval(settings.bindTimeout)
        while true {
            do {
                try await server.start(port: port, secureAddress: nil)
                return
            } catch {
                guard port != 0, Date() < deadline else {
                    throw HostError.portBusy(port, settings.bindTimeout, error.localizedDescription)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Starts the listener `ironpet mcp` posts to, on a free loopback port, and writes the port where the bridge looks for it.
    private func startAgentListener() async throws {
        let listener = AgentListener(token: agentToken, transport: HostTransport.make(), events: hookEventHandler, status: hookStatusProvider) { [weak self] path, body, caller, agent in
            await self?.agentRequest(path: path, body: body, caller: caller, agent: agent) ?? ("503 Service Unavailable", Data())
        }
        let port = try await listener.start()
        agentListener = listener
        if await Self.publishPort(port, in: Paths.portFile) { publishedPort = port }
        hooks.start(api: api, settings: settings)
    }

    /// Writes `port` to `file`, unless the file names a port that answers: a Mac app sharing this data folder is running there, and its
    /// bridge must keep finding it. Returns whether it wrote.
    static func publishPort(_ port: Int, in file: URL) async -> Bool {
        if let existing = Self.port(in: file), await answers(existing) { return false }
        return (try? String(port).write(to: file, atomically: true, encoding: .utf8)) != nil
    }

    /// Removes `file` only while it still holds `port`, the host's own.
    static func retirePort(_ port: Int, in file: URL) {
        if Self.port(in: file) == port { try? FileManager.default.removeItem(at: file) }
    }

    private static func port(in file: URL) -> Int? {
        (try? String(contentsOf: file, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Whether something accepts a connection on 127.0.0.1:`port`.
    private static func answers(_ port: Int) async -> Bool {
        guard let channel = try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connect(host: "127.0.0.1", port: port).get() else { return false }
        try? await channel.close().get()
        return true
    }

    /// Runs one MCP request from an agent's bridge, with Composio's tools next to ironpet's own.
    private func agentRequest(path: String, body: Data, caller: String?, agent: String?) async -> (status: String, body: Data) {
        var headers: [String: String] = [:]
        if let caller { headers[MCPEndpoint.callerHeader] = caller }
        if let agent { headers[MCPEndpoint.agentHeader] = agent }
        let request = HTTPRequest(method: "POST", path: path, headers: headers, body: body)
        let api = api, composio = composio, apps = apps, devices = deviceTools, approvals = desktopApprovals
        return await withCheckedContinuation { continuation in
            MCPEndpoint.route(request, automations: { api.automations }, tasks: { api.tasks }, screen: { api.screen },
                              desktop: { api.desktop }, memory: { api.memory }, assistant: { api.assistant },
                              notifications: { api.notifications }, records: { api.records }, agentRecords: { api.agentRecords },
                              chat: { api.chat }, dashboards: { api.dashboards }, journal: { api.journal }, devices: { devices }, composio: { composio },
                              apps: { apps }, settings: {
                                  SettingsMCP.Services(api: api, composio: composio) { approval in
                                      if let override = DesktopService.approver { return await override(approval) }
                                      return await approvals.ask(approval)
                                  }
                              },
                              respond: { continuation.resume(returning: ($0, $1)) })
        }
    }

    /// The token in `Paths.tokenFile`, made with mode 0600 when it does not exist yet. On Windows the file inherits the access list of
    /// `%LOCALAPPDATA%\IronPet`, which belongs to the current user (the folder of every other secret the host keeps).
    static func loadAgentToken() throws -> String {
        let file = Paths.tokenFile
        // A file that others could read is replaced, since its token may already be known.
        #if os(Windows)
        let mode = 0o600  // Windows reports a synthetic mode (0o666), so it says nothing about who can read the file.
        #else
        let mode = (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0o600
        #endif
        if mode & 0o077 == 0, let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), existing.count >= 32 {
            return existing
        }
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try? FileManager.default.removeItem(at: file)
        // The file exists with mode 0600 before the token goes in, so no other user can read it, not even briefly.
        // A platform that ignores POSIX modes (Windows) still creates the file, in the user's own folder.
        if !FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
           !FileManager.default.createFile(atPath: file.path, contents: nil) {
            throw CocoaError(.fileWriteUnknown)
        }
        try Data(token.utf8).write(to: file)
        return token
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

    deinit {
        if ThreadStore.database === database { ThreadStore.database = nil }
        if MeetingStore.database === database { MeetingStore.database = nil }
        if SyncFiles.shared === syncLog { SyncFiles.shared = nil }
    }

    /// Ends the polls of the automations file and the dashboard folders, which the host's stores start when they open.
    package func stopFileWatching() {
        automationService.store.stopWatching()
        api.dashboards.store.stopWatching()
    }

    package func stop() async {
        stopFileWatching()
        hostJobs.stop()
        skillsPass?.cancel()
        supervisor?.stopAll()
        supervisor = nil
        for id in api.chats.runningAgents { api.chats.session(for: id)?.persistForRelaunch() }
        hooks.stop()
        stopSync()
        await agentListener?.stop()
        agentListener = nil
        if let port = publishedPort { Self.retirePort(port, in: Paths.portFile) }
        publishedPort = nil
        for item in extensions.reversed() { await item.shutdown(self) }
        automationClock?.cancel()
        automationClock = nil
        automationService.stop()
        await server.stop()
        stopSpeech()
        if OnDeviceSpeech.shared.engine is HelperSpeechEngine { OnDeviceSpeech.shared.engine = nil }
        let groups = groups
        await Task.detached { groups.stopAll() }.value
        if ThreadStore.database === database { ThreadStore.database = nil }
        if MeetingStore.database === database { MeetingStore.database = nil }
        syncLog.waitForDashboardViews()
        if SyncFiles.shared === syncLog { SyncFiles.shared = nil }
    }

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
    case portBusy(Int, TimeInterval, String)

    package var errorDescription: String? {
        switch self {
        case .autoAllowOnNetwork(let address):
            return "--auto-allow would let any device on the network pair without an Allow, and \(address) is on the network. The host listens on 127.0.0.1 only."
        case .portBusy(let port, let seconds, let reason):
            return "could not listen on port \(port) for \(Int(seconds)) s: \(reason)"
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
