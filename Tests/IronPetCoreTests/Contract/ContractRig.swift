import Foundation
import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// An `IronPetAPI` over in-memory stores and unsupported adapters, with a dispatcher on top. Every contract test builds one,
/// so the golden files run against the same code a client reaches.
@MainActor
final class ContractRig {
    /// Fixed so a golden file never holds a wall-clock time.
    static let epoch = Date(timeIntervalSince1970: 1_794_000_000)
    /// Fixed so `session.hello` in a golden file never holds a random id.
    static let nodeID = "node_0123456789abcdef"

    let api: IronPetAPI
    /// The store behind `api.notifications`, for a test that needs a notification in it.
    let notificationStore: NotificationStore
    let dispatcher: RPCDispatcher
    let directory: URL
    /// Values the golden file captured from earlier responses, by name.
    var variables: [String: String] = [:]

    /// What the transport knows about the caller. A fixture is a client that connected over stdio, so `session.hello` has a connection.
    let connection = RPCConnection(deviceID: "contract-cli", name: "Contract test", kind: .cli, connection: .inProcess)

    /// The agent id `agentTwo` adds.
    static let secondAgentID = "agent_two"

    private let threadsBefore: URL

    /// `seed` names the state a fixture starts from: `alerts`, `agents`, `memory`, `asks`, `screen`, `screenUnsupported`, and `agentTwo`,
    /// which adds a second agent with a thread and a session of its own beside agent 1's.
    init(seed: [String] = []) throws {
        TestMemory.isolate()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The chat reads threads when it is built, so they are the rig's own and never the user's.
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = directory.appendingPathComponent("threads")
        if seed.contains("agentTwo") {
            ThreadStore.save(ChatThread(id: "thread-one", title: "Agent one's chat", workspace: "/tmp", updatedAt: Self.epoch, items: [], agent: "cursor"))
            ThreadStore.save(ChatThread(id: "thread-two", title: "Agent two's chat", workspace: "/tmp", updatedAt: Self.epoch.addingTimeInterval(-60),
                                        items: [], agent: "claude", agentId: Self.secondAgentID))
        }
        let now = { ContractRig.epoch }
        let tasks = TaskStore(database: Self.memoryDatabase(), now: now)
        let paths = AutomationPaths(file: directory.appendingPathComponent("automations.json"), directory: directory.appendingPathComponent("automations"))
        let store = AutomationStore(paths: paths, defaults: { [] }, watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: now, calendar: Self.calendar))
        let service = AutomationService(store: store, engine: engine)
        service.runShell = { _, _ in CommandResult(code: 0, stdout: "ok") }
        let registryDatabase = Self.memoryDatabase()
        let registry = AgentRegistry(database: registryDatabase, now: now)
        if seed.contains("agentTwo") { try Self.addAgent(Self.secondAgentID, number: 2, cli: "claude", model: "opus", to: registryDatabase) }
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
        let signals = SignalStore()
        let sessions = SessionStore()
        notificationStore = NotificationStore(database: Self.memoryDatabase(), now: now)
        api = IronPetAPI(stores: .init(
            tasks: tasks, automations: service, signals: signals, bubbles: BubbleStore(),
            notifications: notificationStore, sessions: sessions, chat: chat,
            meeting: UnsupportedMeetingRecorder(), meetingLibrary: MeetingLibrary(root: directory.appendingPathComponent("meetings")),
            config: ConfigStore(memory: Config()), speech: chat.speech,
            files: FolderFileIntake(directory: directory.appendingPathComponent("attachments")), nodeID: ContractRig.nodeID,
            agents: registry))
        api.today.now = now
        api.today.calendar = Self.calendar
        dispatcher = RPCDispatcher(api: api)

        if seed.contains("alerts") {
            signals.add(Signal(id: "alert-ci", title: "CI failed", subtitle: "main", url: nil, date: Self.epoch, label: "CI",
                               symbol: "xmark.circle", mood: .failed, ask: "Why did CI fail?"), notify: false)
        }
        if seed.contains("agents") {
            sessions.loadPreview([AgentSession(id: "session-1", source: .claude, status: .needsInput, prompt: "Fix the build",
                                               updatedAt: Self.epoch, turnStartedAt: Self.epoch)])
        }
        if seed.contains("agentTwo") {
            sessions.loadPreview([AgentSession(id: "session-1", source: .claude, status: .needsInput, prompt: "Agent one's session",
                                               updatedAt: Self.epoch, turnStartedAt: Self.epoch),
                                  AgentSession(id: "session-2", source: .codex, status: .running, prompt: "Agent two's session",
                                               updatedAt: Self.epoch, turnStartedAt: Self.epoch, agentId: Self.secondAgentID)])
        }
        if seed.contains("asks") {
            api.alerts.askHandler = { _ in }
            api.agents.askHandler = { _ in }
        }
        if seed.contains("screen") { api.attach(capture: ContractCaptureControl(supported: true)) }
        if seed.contains("screenUnsupported") { api.attach(capture: ContractCaptureControl(supported: false)) }
        if seed.contains("memory") {
            let memory = MemoryMCP.Services(store: EntityMemoryStore(database: Self.memoryDatabase()), index: nil)
            api.attach(memory: { memory })
        }
    }

    deinit {
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: directory)
    }

    /// Adds a second agent to the registry's database. No API creates one yet, so tests write the row.
    static func addAgent(_ id: String, number: Int, cli: String, model: String?, permissions: String = "{}", to database: Database) throws {
        try database.write { db in
            try db.execute("INSERT INTO agents(id, number, name, agent_cli, model, permissions, created, updated) VALUES(?, ?, ?, ?, ?, ?, 0, 0)",
                           [id, number, "Agent \(number)", cli, model, permissions])
        }
    }

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func memoryDatabase() -> Database {
        Database.open(path: nil, migrations: AppMigrations.all).database
    }

    // MARK: Running a request

    /// Sends one request line through the stdio path and returns the decoded response, normalised for comparison.
    func send(_ request: RemoteJSON, captures: [String: String] = [:]) async throws -> RemoteJSON {
        let line = try JSONEncoder().encode(substitute(request))
        let raw = await dispatcher.handle(line: line, connection: connection)
        let response = try JSONDecoder().decode(RemoteJSON.self, from: raw)
        for (name, path) in captures {
            if case .string(let value)? = Self.value(at: path, in: response) { variables[name] = value }
        }
        return normalize(response)
    }

    /// Replaces `"$name"` with what an earlier response captured.
    private func substitute(_ value: RemoteJSON) -> RemoteJSON {
        switch value {
        case .string(let text) where text.hasPrefix("$") && variables[String(text.dropFirst())] != nil:
            return .string(variables[String(text.dropFirst())]!)
        case .array(let items): return .array(items.map(substitute))
        case .object(let fields): return .object(fields.mapValues(substitute))
        default: return value
        }
    }

    /// Hides what changes between runs: captured ids become `$name`, other UUIDs `<uuid>`, ISO 8601 times `<date>`, and the
    /// rig's temp folder `<tmp>`.
    func normalize(_ value: RemoteJSON) -> RemoteJSON {
        switch value {
        case .string(let text):
            for (name, captured) in variables where text == captured { return .string("$" + name) }
            if text.range(of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil {
                return .string("<uuid>")
            }
            if text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#, options: .regularExpression) != nil {
                return .string("<date>")
            }
            return .string(text.replacingOccurrences(of: directory.resolvingSymlinksInPath().path, with: "<tmp>")
                .replacingOccurrences(of: directory.path, with: "<tmp>"))
        case .array(let items): return .array(items.map(normalize))
        case .object(let fields): return .object(fields.mapValues(normalize))
        default: return value
        }
    }

    /// `result.id` or `result[0].id`: a dotted path into a response.
    static func value(at path: String, in value: RemoteJSON) -> RemoteJSON? {
        var current: RemoteJSON? = value
        for part in path.split(separator: ".") {
            var name = String(part)
            var indexes: [Int] = []
            while name.hasSuffix("]"), let open = name.lastIndex(of: "["), let index = Int(name[name.index(after: open)..<name.index(before: name.endIndex)]) {
                indexes.insert(index, at: 0)
                name = String(name[..<open])
            }
            if !name.isEmpty {
                guard case .object(let fields)? = current else { return nil }
                current = fields[name]
            }
            for index in indexes {
                guard case .array(let items)? = current, items.indices.contains(index) else { return nil }
                current = items[index]
            }
        }
        return current
    }
}

/// A capture adapter for the contract tests. It stores nothing: it counts what `screen.ingest` sends and says what it did, so a golden
/// file does not depend on the platform the test runs on.
final class ContractCaptureControl: CaptureControl, @unchecked Sendable { // Touched from one test at a time.
    let supported: Bool
    @MainActor let model = CaptureStatusModel()

    init(supported: Bool) { self.supported = supported }

    var isSupported: Bool { supported }
    func refreshModel() {}
    func pause(for seconds: TimeInterval) throws {}
    func pauseUntilTomorrow() throws {}
    func resume() throws {}
    func clearCaptures() throws {}
    func recentCaptures(limit: Int) -> [StoredCapture] { [] }
    func searchCaptures(_ query: String, app: String?, since: Date?, until: Date?, limit: Int) -> [CaptureHit] { [] }
    func captureText(_ id: Int64) -> String? { nil }
    func seenApps() -> [(bundleId: String, name: String, captures: Int)] { [] }
    func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> { .failure(ScreenMCP.Failure(message: "not used")) }

    /// Captures with no lines count as skipped, as a real store reports an empty one. The rest are stored.
    func ingest(_ captures: [ClientCapture], device: String?) throws -> ScreenIngestResult {
        guard supported else { throw CapabilityError.unsupported(capability: "CaptureControl.ingest", platform: "contract-test") }
        let empty = captures.filter { $0.lines.isEmpty }.count
        return ScreenIngestResult(stored: captures.count - empty, unchanged: 0, skipped: empty)
    }
}
