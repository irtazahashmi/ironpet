import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The jobs only the Mac app ran before: memory learning, the inbox scan, the journal, the brief and welcome back bubbles, the today and
/// alert logs, record links and the word list. Each test starts a host on a fake clock and a spawner that counts, with the stub agent
/// installed as `cursor-agent` and answering from a file the test writes.
@MainActor
final class HostJobsTests: XCTestCase {
    /// Counts the processes the host starts and runs them.
    private final class CountingSpawner: ProcessSpawner, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let inner = POSIXProcessSpawner()
        var spawned: Int { lock.withLock { count } }

        func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
            lock.withLock { count += 1 }
            return try inner.spawn(spec)
        }

        func shell(command: String, environment: [String: String]?) throws -> RunningProcess {
            lock.withLock { count += 1 }
            return try inner.shell(command: command, environment: environment)
        }
    }

    private final class Clock: @unchecked Sendable {
        var date: Date
        init(_ date: Date) { self.date = date }
    }

    private static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-jobs-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setEnvironment("IRONPET_ROOT", folder.appendingPathComponent("data").path) }
        return folder
    }()

    private var host: HostApp?
    private var spawner = CountingSpawner()
    private var clock = Clock(Date())
    private var savedConfig: Config?
    private var answerFile: URL { Self.folder.appendingPathComponent("answer.txt") }
    private var promptLog: URL { Self.folder.appendingPathComponent("prompts.log") }

    override func setUp() async throws {
        let bin = Self.folder.appendingPathComponent("bin")
        #if os(Windows)
        let name = "cursor-agent.exe", stubName = "IronPetStubAgent.exe"
        #else
        let name = "cursor-agent", stubName = "IronPetStubAgent"
        #endif
        let beside = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let candidates = [beside, beside.appendingPathComponent("debug"), beside.appendingPathComponent("release")].map { $0.appendingPathComponent(stubName) }
        let stub = try XCTUnwrap(candidates.first { FileManager.default.fileExists(atPath: $0.path) }, "build IronPetStubAgent first: \(candidates.map(\.path))")
        let target = bin.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: stub, to: target) }
        // The folder goes first on the login PATH. Another test class may have set one with the same stub, which stays on it.
        setEnvironment("IRONPET_LOGIN_PATH", bin.path + String(LoginShell.pathSeparator) + LoginShell.processPath())
        setEnvironment("IRONPET_STUB_ANSWER_FILE", answerFile.path)
        setEnvironment("IRONPET_STUB_PROMPT_LOG", promptLog.path)
        try? FileManager.default.removeItem(at: promptLog)
        spawner = CountingSpawner()
        clock = Clock(Date())
        savedConfig = ConfigStore.shared.config
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        if let savedConfig { ConfigStore.shared.update { $0 = savedConfig } }
        setEnvironment("IRONPET_STUB_ANSWER_FILE", "")
    }

    private func startHost() async throws -> HostApp {
        let clock = clock
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Jobs host", autoAllowPairing: true),
                              spawner: spawner, secrets: HostVoiceSyncTests.secrets, now: { clock.date })
        try await app.start()
        // The tests tick the jobs themselves on the fake clock, so the real timers stay off.
        app.hostJobs.stop()
        _ = try app.registry.update(AgentRegistry.chatAgentID, AgentRecordPatch(agentCli: "cursor"))
        app.api.chat.chatSession.attach(registry: app.registry)
        host = app
        return app
    }

    private func answer(_ text: String) throws { try text.write(to: answerFile, atomically: true, encoding: .utf8) }

    /// How many prompts the stub agent got that hold `text`.
    private func prompts(containing text: String) -> Int {
        let log = (try? String(contentsOf: promptLog, encoding: .utf8)) ?? ""
        return log.components(separatedBy: "\n<<<end>>>\n").filter { $0.contains(text) }.count
    }

    private func wait(seconds: Double = 30, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 25_000_000) }
    }

    private var savedItems: [String: [ChatSession.Item]] = [:]

    /// Saves the thread with these user messages. A line that an earlier call saved keeps its item, so the jobs' cursors still find it.
    private func saveThread(_ id: String, _ lines: String...) {
        // Dated by the real clock, two seconds ahead: a saved date has whole-second precision, and the jobs' first read starts after the
        // moment the host seeded its cursors, which was just now.
        var items = savedItems[id] ?? []
        for line in lines.dropFirst(items.count) { items.append(ChatSession.Item(kind: .user(line), date: Date().addingTimeInterval(2))) }
        savedItems[id] = items
        ThreadStore.save(ChatThread(id: id, title: "t", workspace: Paths.root.path, updatedAt: Date(), items: items, agent: "cursor"))
    }

    private func pair(_ app: HostApp) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: "Jobs client \(UUID().uuidString.prefix(8))", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
    }

    private func get(_ app: HostApp, _ token: String, _ path: String) async throws -> (status: Int, text: String) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(app.server.port))\(path)")))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    // MARK: S1 memory

    func testTheMemoryDigestRunsOnceThroughTheServersSpawnerAndWritesItsPage() async throws {
        let marker = "tool\(UUID().uuidString.prefix(8).lowercased())"
        try answer(#"{"notes":[{"scope":"me","text":"Prefers \#(marker) over npm.","replaces":[]}],"links":[]}"#)
        let app = try await startHost()
        let memory = try XCTUnwrap(app.api.memory)
        // The notes go in the data folder that the other host tests share, so they are forgotten at the end.
        defer { for claim in memory.claims(of: "me") where claim.text.contains(marker) { _ = memory.forgetClaim(claim.id) } }
        saveThread("jobs-memory-\(marker)", "I always use \(marker), never npm")
        app.hostJobs.reflector.tick()
        await wait { memory.claims(of: "me").contains { $0.text.contains(marker) } }
        XCTAssertTrue(memory.claims(of: "me").contains { $0.text == "Prefers \(marker) over npm." })
        await wait(seconds: 5) { prompts(containing: "User: I always use \(marker)") > 0 }
        XCTAssertEqual(prompts(containing: "User: I always use \(marker)"), 1, (try? String(contentsOf: promptLog, encoding: .utf8)) ?? "no log")
        XCTAssertGreaterThan(spawner.spawned, 0, "the digest starts its agent through the host's spawner")
        // `memory.digestMinutes` have not passed, and later an hour has passed with nothing new in the chat.
        app.hostJobs.reflector.tick()
        clock.date = clock.date.addingTimeInterval(2 * 3600)
        app.hostJobs.reflector.tick()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(prompts(containing: "User: I always use \(marker)"), 1)
    }

    // MARK: S2 inbox scan

    func testTheInboxScanRunsOnItsScheduleAndFilesTheAgentsItems() async throws {
        ConfigStore.shared.update { $0.tasks.inboxScan = true; $0.tasks.inboxScanMinutes = 5 }
        let marker = "report\(UUID().uuidString.prefix(8).lowercased())"
        let title = "Send the \(marker) to Dana"
        try answer(#"{"items":[{"title":"\#(title)"}]}"#)
        let app = try await startHost()
        let id = "jobs-scan-\(marker)"
        saveThread(id, "I will send the \(marker) to Dana tomorrow")
        app.hostJobs.scanner.tick()
        await wait(seconds: 10) { app.api.tasks.suggestions.contains { $0.title == title } }
        XCTAssertTrue(app.api.tasks.suggestions.contains { $0.title == title }, "outcome: \(String(describing: app.hostJobs.scanner.lastOutcome?.error)) skipped: \(String(describing: app.hostJobs.scanner.lastOutcome?.skipped))")
        XCTAssertEqual(prompts(containing: "User: I will send the \(marker)"), 1)
        XCTAssertGreaterThan(spawner.spawned, 0)

        // A new message waits for the next scan, which comes `tasks.inboxScanMinutes` later.
        saveThread(id, "I will send the \(marker) to Dana tomorrow", "Also the \(marker)-two")
        clock.date = clock.date.addingTimeInterval(60)
        app.hostJobs.scanner.tick()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(prompts(containing: "\(marker)-two"), 0)
        clock.date = clock.date.addingTimeInterval(6 * 60)
        app.hostJobs.scanner.tick()
        await wait { prompts(containing: "\(marker)-two") > 0 }
        XCTAssertEqual(prompts(containing: "\(marker)-two"), 1)

        // Off, it reads nothing.
        ConfigStore.shared.update { $0.tasks.inboxScan = false }
        saveThread(id, "I will send the \(marker) to Dana tomorrow", "Also the \(marker)-two", "And the \(marker)-three")
        clock.date = clock.date.addingTimeInterval(10 * 60)
        app.hostJobs.scanner.tick()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(prompts(containing: "\(marker)-three"), 0)
    }

    // MARK: S3 journal

    func testTheJournalWritesTodaysEntryFromTheChatAndTheRouteListsIt() async throws {
        let marker = "ship\(UUID().uuidString.prefix(8).lowercased())"
        try answer("**IronPet**\n- Worked on \(marker) with the agent.\n")
        let app = try await startHost()
        let paired = try await pair(app)
        saveThread("jobs-journal-\(marker)", "Let us finish \(marker) today")
        await app.hostJobs.journal.maintain()
        let today = JournalDay.key(clock.date, calendar: .current)
        let entry = try XCTUnwrap(app.api.journal?.entry(day: today), "the journal wrote no entry for \(today): \(app.api.journal?.lastError ?? "no error")")
        XCTAssertTrue(entry.body.contains(marker))
        XCTAssertGreaterThan(prompts(containing: "Let us finish \(marker)"), 0, "the journal prompt did not hold the chat line")
        XCTAssertFalse(entry.screenRecorded, "no screen text while capture is off")
        XCTAssertGreaterThan(spawner.spawned, 0)
        let days = try await get(app, paired.token, "/v1/journal/days")
        XCTAssertEqual(days.status, 200, days.text)
        XCTAssertTrue(days.text.contains(today), days.text)
    }

    // MARK: S4 bubbles, logs and record links

    func testTheBriefAndWelcomeBackBubblesAppearAndTheLogsAndRecordLinksAnswer() async throws {
        let app = try await startHost()
        let paired = try await pair(app)

        // Welcome back comes first: it stays quiet for 30 minutes after a brief. An event while the user was away makes the summary bubble.
        let suggestions = app.api.tasks.suggest(SuggestTaskRequest(
            draft: TaskSuggestion.Draft(key: "k-\(UUID().uuidString.prefix(6))", title: "Call Dana back"), kind: .chat, sourceRef: "jobs-welcome"))
        app.hostJobs.offerSuggestions(suggestions, bubble: false)
        let window = DateInterval(start: clock.date.addingTimeInterval(-3600), end: clock.date.addingTimeInterval(60))
        app.hostJobs.welcomeBack.summarize(window)
        let shown = try await get(app, paired.token, "/v1/bubbles")
        XCTAssertTrue(shown.text.contains(WelcomeBack.bubbleID), shown.text)

        // The brief automation shows its bubble, and the entry it stored is named by the bubble.
        let created = try app.api.automations.create(CreateAutomationRequest(
            definition: #"{"name":"Jobs brief \#(UUID().uuidString.prefix(6))","trigger":{"type":"daily","times":["09:00"]},"action":{"type":"digest","digest":"brief"}}"#))
        _ = try await app.api.automations.runNow(created.id)
        let bubbles = try await get(app, paired.token, "/v1/bubbles")
        XCTAssertEqual(bubbles.status, 200)
        XCTAssertTrue(bubbles.text.contains("digest:brief"), bubbles.text)

        // The today log writes the brief for a paired phone, and the route answers.
        // The tests stopped the timers, so the pass runs now.
        app.hostJobs.todayLog.flush()
        let node = try XCTUnwrap(NodeIdentity.nodeID(in: app.database))
        XCTAssertNotNil(try app.database.read { try SyncLog.todayList($0, node: node, kind: "brief") })
        let today = try await get(app, paired.token, "/v1/today?kind=brief")
        XCTAssertEqual(today.status, 200, today.text)

        // A record link resolves.
        let item = try app.api.tasks.add(title: "Water the plants \(UUID().uuidString.prefix(6))")
        let ref = try XCTUnwrap(app.api.tasks.ref(.inbox, item.id), "the task has no public id")
        let record = try await get(app, paired.token, "/v1/records/\(ref)")
        XCTAssertEqual(record.status, 200, record.text)
        XCTAssertTrue(record.text.contains(item.title), record.text)
    }

    func testTheWordListIsTheHostsOwnAndKeptInItsDatabase() async throws {
        let app = try await startHost()
        let term = "Ironpet\(UUID().uuidString.prefix(6))"
        VoiceVocabulary.shared.wordList.add(term, misheard: ["iron pet"])
        XCTAssertTrue(app.hostJobs.words === VoiceVocabulary.shared.wordList)
        let stored = try app.database.read { try WordTerms.all($0) }
        XCTAssertTrue(stored.contains { $0.term == term })
    }

    // MARK: S5 the job host gate

    /// With the job host on another node, no job starts: the ticks read nothing and no agent is spawned.
    func testNoJobStartsWhenAnotherNodeIsTheJobHost() async throws {
        ConfigStore.shared.update { $0.tasks.inboxScan = true; $0.tasks.inboxScanMinutes = 5 }
        let marker = "away\(UUID().uuidString.prefix(8).lowercased())"
        try answer(#"{"items":[{"title":"Never filed \#(marker)"}]}"#)
        let app = try await startHost()
        let ownNode = try XCTUnwrap(NodeIdentity.nodeID(in: app.database))
        // A host this server does not know would be ignored, so the other computer is a known peer.
        try SyncPeerStore(database: app.database).recordSuccess(
            SyncPeerRecord(nodeID: "node_00000000000000ee", name: "Other Mac", kind: .mac, direction: .inbound, deviceID: "dev-other"), at: Date())
        try app.database.write { try JobHost.record($0, node: "node_00000000000000ee") }
        defer { _ = try? app.database.write { try JobHost.record($0, node: ownNode) } }
        XCTAssertFalse(app.api.runsJobs)

        saveThread("jobs-gate-\(marker)", "I will do \(marker) later")
        let before = spawner.spawned
        app.hostJobs.reflector.tick()
        app.hostJobs.scanner.tick()
        app.hostJobs.journal.tick()
        clock.date = clock.date.addingTimeInterval(3 * 3600)
        app.hostJobs.reflector.tick()
        app.hostJobs.scanner.tick()
        app.hostJobs.journal.tick()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(spawner.spawned, before)
        XCTAssertEqual(prompts(containing: marker), 0)
        XCTAssertFalse(app.api.tasks.suggestions.contains { $0.title.contains(marker) })
    }
}
