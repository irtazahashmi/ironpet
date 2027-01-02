import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// Sync step 6f (#755): automation hosts and the job host with two Macs and a phone, one test per scenario S1 to S8 of #699.
///
/// Mac A and Mac B each have their own database, change log, thread folder, automations file, automation runner and memory digest.
/// The phone is a `PhoneCacheDatabase`. They exchange changes with `PeerSync` over `SyncAPI` behind a JSON round trip, as the sync
/// loops do, and write what came in with the stores' own `applySynced`. `SyncFiles.shared` and `ThreadStore.directory` belong to
/// one Mac in a real process, so each step switches them to the Mac it runs on. Time is a clock the test moves.
@MainActor
final class HostMultiDeviceTests: XCTestCase {
    /// One Mac: everything a running ironpet has that these scenarios touch.
    @MainActor
    private final class Mac {
        let name: String
        let database: Database
        let files: SyncFiles
        let threads: URL
        let paths: AutomationPaths
        let api: SyncAPI
        let jobs: JobHostAPI
        var store: AutomationStore!
        var service: AutomationService!
        /// The automations this Mac's runner fired, in order.
        var fired: [String] = []
        var node: String { NodeIdentity.nodeID(in: database)! }
        var engine: AutomationEngine { service.engine }

        init(_ name: String, root: URL) throws {
            self.name = name
            database = try Database(path: nil, migrations: AppMigrations.all)
            files = SyncFiles(database: database)
            threads = root.appendingPathComponent("threads-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
            paths = AutomationPaths(file: root.appendingPathComponent("\(name)/automations.json"),
                                    directory: root.appendingPathComponent("\(name)/automations"))
            api = SyncAPI(database: database)
            jobs = JobHostAPI(database: database, thisName: { name })
        }
    }

    private var dir: URL!
    private var threadsBefore: URL!
    private var a: Mac!
    private var b: Mac!
    private var phone: PhoneCacheDatabase!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("host-multi-device-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        a = try Mac("Mac A", root: dir)
        b = try Mac("Mac B", root: dir)
        phone = PhoneCacheDatabase(directory: dir.appendingPathComponent("phone", isDirectory: true))
        for mac in [a!, b!] { start(mac) }
        // The two Macs paired, and each knows the other's name.
        try SyncPeerStore(database: a.database).recordSuccess(
            SyncPeerRecord(nodeID: b.node, name: "Mac B", kind: .mac, direction: .inbound, deviceID: "dev-b"), at: clock)
        try SyncPeerStore(database: b.database).recordSuccess(
            SyncPeerRecord(nodeID: a.node, name: "Mac A", kind: .mac, direction: .outbound, deviceID: "dev-a",
                           endpoint: URL(string: "https://a.local:8443")), at: clock)
        for (mac, other) in [(a!, b!), (b!, a!)] {
            let peer = SyncPeerRecord(nodeID: other.node, name: other.name, kind: .mac, direction: .outbound, lastSuccess: clock)
            let node = mac.node, name = mac.name
            // The peers' last contact is the test clock, so "now" is too: with the real date a peer is reachable or not by the day the test runs.
            mac.service.devices = { [unowned self] in
                SessionDevices(thisNode: node, thisName: name, devices: [], peers: [peer], tokens: [], named: [], now: clock)
            }
        }
        on(a)
    }

    override func tearDown() async throws {
        // The Macs go with the test, so the next test starts from nothing of this one.
        a = nil
        b = nil
        phone = nil
        SyncFiles.shared = nil
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func on(_ mac: Mac) {
        SyncFiles.shared = mac.files
        ThreadStore.directory = mac.threads
    }

    /// Opens the stores of `mac` as the app does at launch: the automations store on its log, and the runner over it. The runner counts
    /// what it fires and then handles the fire as usual.
    private func start(_ mac: Mac) {
        on(mac)
        mac.store = AutomationStore(paths: mac.paths, watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: { [unowned self] in clock }, calendar: Calendar(identifier: .gregorian)))
        mac.service = AutomationService(store: mac.store, engine: engine, database: mac.database)
        let handle = engine.onFire
        engine.onFire = { [unowned mac] fire in
            mac.fired += fire.automations.map(\.id)
            handle(fire)
        }
    }

    private var phoneNode: String { phone.nodeID! }

    /// `local` and `remote` exchange changes, then each Mac writes what came in into its files.
    private func exchange(_ local: any SyncLocal, with remote: Mac) async throws {
        _ = try await PeerSync.run(local: local, peer: Serving(remote.api))
        await applySynced()
    }

    /// Mac B syncs with Mac A, as B's loop to A does.
    private func syncBWithA() async throws { try await exchange(MacSyncLocal(database: b.database), with: a) }

    /// The phone syncs with `mac`.
    private func syncPhone(with mac: Mac) async throws { try await exchange(phone, with: mac) }

    private func applySynced() async {
        for mac in [a!, b!] {
            on(mac)
            await mac.store.applySynced()
            ThreadStore.applySynced()
        }
        on(a)
    }

    private func definition(_ id: String, host: String? = nil, minutes: Double = 45) -> [String: Any] {
        var raw: [String: Any] = ["id": id, "name": "Stretch \(id)", "trigger": ["type": "interval", "minutes": minutes, "clock": "wall"],
                                  "action": ["type": "bubble", "title": "Stretch", "body": "Stand up."]]
        raw["host"] = host
        return raw
    }

    /// An automation the user made on `mac`: no host named, so it gets that Mac.
    private func create(_ id: String, on mac: Mac, minutes: Double = 45) throws {
        on(mac)
        try mac.store.replace(mac.store.automations + [Automation(id: id, name: "Stretch \(id)", enabled: true,
                              trigger: .init(type: "interval", minutes: minutes, clock: "wall"),
                              action: .init(type: "bubble", title: "Stretch", body: "Stand up."), createdBy: "user", agentId: "agent_default")],
                              agent: .default)
    }

    /// Moves the clock and ticks the runner of every Mac that is on.
    private func tick(after minutes: Double, _ macs: [Mac]) {
        clock = clock.addingTimeInterval(minutes * 60)
        for mac in macs {
            on(mac)
            mac.engine.tick()
        }
        on(a)
    }

    private func history(_ mac: Mac, _ id: String) -> [AutomationState.Run] { mac.engine.state.history(id, limit: 20) }

    // MARK: S1

    /// S1: an automation made on Mac A shows on the phone with Mac A as host, and the phone does not run it.
    func testThePhoneListsAnAutomationOfMacAWithItsHostAndDoesNotRunIt() async throws {
        try create("stretch", on: a)
        XCTAssertEqual(a.store.automations.first?.host, a.node, "a new automation is hosted on the device that made it")

        try await syncPhone(with: a)
        let listed = try CachedAutomations(database: phone).list(names: [a.node: "Mac A"])
        XCTAssertEqual(listed.map(\.id), ["stretch"])
        XCTAssertEqual(listed.first?.host, a.node)
        XCTAssertEqual(listed.first?.hostName, "Mac A")
        XCTAssertEqual(listed.first?.runsHere, false, "the phone never runs an automation hosted on a Mac")
        XCTAssertFalse(listed.first?.definition.contains("shell") ?? true)

        let phoneChanges = try phone.changes().filter { $0.nodeID == phoneNode && $0.recordType == SyncLog.automation }
        XCTAssertTrue(phoneChanges.isEmpty, "the phone edits and runs nothing, so it logs nothing for the automation")
        tick(after: 50, [a])
        XCTAssertEqual(a.fired, ["stretch"], "Mac A runs it")
    }

    // MARK: S2

    /// S2: the user edits the schedule on Mac B. After sync Mac A runs the automation on the new schedule, and Mac B shows the run.
    func testAnEditOnMacBRunsOnMacAOnTheNewScheduleAndMacBShowsTheRun() async throws {
        try create("stretch", on: a, minutes: 45)
        try await syncBWithA()
        XCTAssertEqual(b.store.automations.first?.host, a.node)
        XCTAssertTrue(b.engine.automations.isEmpty, "Mac B does not schedule it")

        on(b)
        let result = await b.service.call("update", ["id": "stretch", "changes": ["trigger": ["type": "interval", "minutes": 10, "clock": "wall"]]],
                                         by: "user")
        guard case .success = result else { return XCTFail("\(result)") }
        tick(after: 11, [a])
        XCTAssertEqual(a.fired, [], "the old 45 minute schedule has not come yet")

        try await syncBWithA()
        XCTAssertEqual(a.store.automations.first?.trigger.minutes, 10)
        XCTAssertEqual(a.engine.automations.first?.trigger.minutes, 10, "Mac A runs the edited version")
        tick(after: 11, [a, b])
        XCTAssertEqual(a.fired, ["stretch"])
        XCTAssertEqual(b.fired, [])

        try await syncBWithA()
        let seen = try XCTUnwrap(history(b, "stretch").last, "Mac B shows the run")
        XCTAssertEqual(seen.node, a.node, "and says Mac A ran it")
        XCTAssertEqual(seen.outcome, history(a, "stretch").last?.outcome)
        XCTAssertEqual(history(b, "stretch").count, history(a, "stretch").count)
    }

    // MARK: S3

    /// S3: an automation hosted on Mac B fires while Mac A is off. It runs on Mac B, and its run reaches Mac A when Mac A is back.
    func testAnAutomationHostedOnMacBRunsWhileMacAIsOffAndItsRunReachesMacA() async throws {
        try create("tea", on: b)
        try await syncBWithA()
        XCTAssertTrue(a.engine.automations.isEmpty)

        // Mac A is off: only Mac B ticks, and nothing syncs.
        tick(after: 50, [b])
        XCTAssertEqual(b.fired, ["tea"])
        XCTAssertEqual(history(b, "tea").count, 1)
        XCTAssertTrue(history(a, "tea").isEmpty)

        // Mac A comes back, and its own runner does not run it.
        tick(after: 1, [a, b])
        try await syncBWithA()
        XCTAssertEqual(a.fired, [])
        let run = try XCTUnwrap(history(a, "tea").first, "the run is on Mac A")
        XCTAssertEqual(run.node, b.node)
        XCTAssertEqual(history(a, "tea").count, 1, "the sync brought it once")
    }

    // MARK: S4

    /// S4: the user moves the host from Mac A to Mac B. At the next trigger only Mac B runs it.
    func testChangingTheHostFromMacAToMacBMakesOnlyMacBRunIt() async throws {
        try create("stretch", on: a, minutes: 10)
        try await syncBWithA()
        tick(after: 11, [a, b])
        XCTAssertEqual(a.fired, ["stretch"])
        XCTAssertEqual(b.fired, [])

        on(a)
        let result = await a.service.call("update", ["id": "stretch", "changes": ["host": b.node]], by: "user")
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertTrue(a.engine.automations.isEmpty, "Mac A stops at once")
        try await syncBWithA()
        XCTAssertEqual(b.store.automations.first?.host, b.node)
        XCTAssertEqual(b.engine.automations.map(\.id), ["stretch"])

        tick(after: 11, [a, b])
        XCTAssertEqual(a.fired, ["stretch"], "Mac A fired only before the move")
        XCTAssertEqual(b.fired, ["stretch"], "Mac B fires at the next trigger")
    }

    // MARK: S5

    /// S5: the job host is Mac A. A chat message the phone adds while Mac A is off reaches Mac A through Mac B. The memory digest on
    /// Mac A reads it after that sync. Mac B, which is not the host, reads nothing, and the phone has no digest.
    func testAPhoneChatAddedWhileMacAIsOffIsDigestedOnMacAAfterTheNextSync() async throws {
        XCTAssertTrue(a.jobs.setHost(a.node))
        try await syncBWithA()
        XCTAssertEqual(b.jobs.hostNode, a.node)

        var prompts: [String: [String]] = [:]
        func reflector(_ mac: Mac) -> MemoryReflector {
            let store = EntityMemoryStore(database: mac.database)
            let reflector = MemoryReflector(store: store, index: store.index) { prompt, _ in
                prompts[mac.name, default: []].append(prompt)
                return .success(#"{"notes":[],"links":[]}"#)
            }
            reflector.now = { [unowned self] in clock }
            reflector.runsJobs = { mac.jobs.runsJobs }
            reflector.digestAgent = { "claude" }
            return reflector
        }
        let digestA = reflector(a), digestB = reflector(b)
        func digest(_ mac: Mac, _ reflector: MemoryReflector) async {
            on(mac)
            clock = clock.addingTimeInterval(7200)
            reflector.digest()
            for _ in 0..<200 where reflector.running != nil || !reflector.queue.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        await digest(a, digestA)
        await digest(b, digestB)
        XCTAssertEqual(prompts, [:], "nothing to read yet")

        // The phone writes a message and syncs with Mac B only, as Mac A is off.
        CachedChatStore(database: phone).save(StoredConversation(id: "phone-chat", messages: [.init(role: .user, text: "I moved to Lisbon last week")]))
        try await syncPhone(with: b)
        on(b)
        XCTAssertNotNil(ThreadStore.load("phone-chat"), "Mac B holds the phone's chat")
        await digest(b, digestB)
        XCTAssertNil(prompts["Mac B"], "Mac B is not the job host, so it digests nothing from the phone")
        on(a)
        XCTAssertNil(ThreadStore.load("phone-chat"), "Mac A is off")

        // Mac A is back and syncs with Mac B.
        try await syncBWithA()
        on(a)
        XCTAssertNotNil(ThreadStore.load("phone-chat"))
        await digest(a, digestA)
        XCTAssertEqual(prompts["Mac A"]?.count, 1)
        XCTAssertTrue(prompts["Mac A"]?.first?.contains("I moved to Lisbon last week") ?? false)
        XCTAssertNil(prompts["Mac B"])

        XCTAssertFalse(JobHost.isHost(phoneNode, recorded: try a.database.read { try JobHost.recorded($0) },
                                      macs: JobHost.macs(a.database, thisNode: a.node)), "the phone is no job host")
    }

    // MARK: S6

    /// S6: both Macs online. Each automation runs once per trigger on its host, and each background job runs once on the job host.
    func testEachAutomationAndJobRunsOnceOnItsHostOnly() async throws {
        try create("on-a", on: a, minutes: 10)
        try create("on-b", on: b, minutes: 10)
        XCTAssertTrue(a.jobs.setHost(b.node))
        try await syncBWithA()

        var prompts: [String: Int] = [:]
        func reflector(_ mac: Mac) -> MemoryReflector {
            let store = EntityMemoryStore(database: mac.database)
            let reflector = MemoryReflector(store: store, index: store.index) { _, _ in
                prompts[mac.name, default: 0] += 1
                return .success(#"{"notes":[],"links":[]}"#)
            }
            reflector.now = { [unowned self] in clock }
            reflector.runsJobs = { mac.jobs.runsJobs }
            reflector.digestAgent = { "claude" }
            reflector.config = { var memory = Config.Memory(); memory.learnFromScreen = true; return memory }
            reflector.captures = { [unowned self] in
                [StoredCapture(id: 1, at: clock, app: "com.apple.dt.Xcode", appName: "Xcode", window: "w", trigger: "typingPause", text: "Reading the spec")]
            }
            return reflector
        }
        let digests = [a.name: reflector(a), b.name: reflector(b)]

        for _ in 0..<2 {
            tick(after: 11, [a, b])
            for mac in [a!, b!] {
                on(mac)
                digests[mac.name]?.tick()
            }
            for _ in 0..<100 { try? await Task.sleep(nanoseconds: 5_000_000) }
            try await syncBWithA()
        }

        XCTAssertEqual(a.fired, ["on-a", "on-a"], "each trigger fired once, on the host")
        XCTAssertEqual(b.fired, ["on-b", "on-b"])
        XCTAssertEqual(history(a, "on-a").count, 2, "and each Mac shows the two runs once")
        XCTAssertEqual(history(b, "on-a").count, 2)
        XCTAssertEqual(history(a, "on-b").count, 2)
        XCTAssertEqual(history(b, "on-b").count, 2)
        XCTAssertEqual(prompts["Mac A"] ?? 0, 0, "Mac A is not the job host")
        XCTAssertGreaterThan(prompts["Mac B"] ?? 0, 0, "Mac B ran the memory digest")
        XCTAssertEqual([a.jobs.runsJobs, b.jobs.runsJobs], [false, true])

        // The other background jobs ask the same gate: the writing style learning is due on the host only.
        XCTAssertFalse(WritingStyleLearning.isDue(lastRun: nil, runsJobs: a.jobs.runsJobs))
        XCTAssertTrue(WritingStyleLearning.isDue(lastRun: nil, runsJobs: b.jobs.runsJobs))
    }

    // MARK: S7

    /// S7: an install from before hosts has an automations file with no host. On start every automation has this Mac as host and
    /// keeps its schedule, and the phone and the other Mac then list it under this Mac.
    func testAnUpgradedInstallHostsEveryExistingAutomationOnThisMacAndKeepsItsSchedule() async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let old = ["water", "eyes"].map { id in
            Automation(id: id, name: id, enabled: true, trigger: .init(type: "interval", minutes: 20, clock: "wall"),
                       action: .init(type: "bubble", title: id, body: "Now."), createdBy: "user", agentId: "agent_default")
        }
        try FileManager.default.createDirectory(at: a.paths.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(AutomationFile(automations: old)).write(to: a.paths.file)

        // The app launches: the store reads the old file before the log is open, then the log opens and the file is read again.
        SyncFiles.shared = nil
        let store = AutomationStore(paths: a.paths, watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: { [unowned self] in clock }, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: store, engine: engine, database: a.database)
        XCTAssertEqual(store.automations.map(\.host), [nil, nil])
        let before = old.map { engine.nextRun($0) }
        on(a)
        store.reload(force: true)

        XCTAssertEqual(store.automations.map(\.host), [a.node, a.node])
        XCTAssertEqual(service.engine.automations.map(\.id), ["water", "eyes"], "both still run on this Mac")
        XCTAssertEqual(store.automations.map { $0.trigger.minutes }, [20, 20])
        XCTAssertEqual(store.automations.map { engine.nextRun($0) }, before, "the next runs did not move")

        try await syncPhone(with: a)
        let listed = try CachedAutomations(database: phone).list()
        XCTAssertEqual(listed.map(\.host), [a.node, a.node])
        XCTAssertEqual(listed.map(\.runsHere), [false, false])
        a.store = store
        a.service = service
        try await syncBWithA()
        XCTAssertEqual(b.store.automations.map(\.host), [a.node, a.node])
        XCTAssertTrue(b.engine.automations.isEmpty)
    }

    // MARK: S8

    /// S8: the agent on Mac A creates an automation and names Mac B as host: the host is Mac B, and Mac B runs it. With no host
    /// named, the host is Mac A.
    func testTheAgentOnMacANamesMacBAsHostOrDefaultsToMacA() async throws {
        on(a)
        let named = await a.service.call("create", definition("on-b", host: b.node, minutes: 10), by: "agent:chat", agent: "agent_default")
        guard case .success = named else { return XCTFail("\(named)") }
        let unnamed = await a.service.call("create", definition("on-a", minutes: 10), by: "agent:chat", agent: "agent_default")
        guard case .success = unnamed else { return XCTFail("\(unnamed)") }
        XCTAssertEqual(a.store.automations.first { $0.id == "on-b" }?.host, b.node)
        XCTAssertEqual(a.store.automations.first { $0.id == "on-a" }?.host, a.node)
        XCTAssertEqual(a.engine.automations.map(\.id), ["on-a"])

        // A device that is not a paired Mac is refused, with the Macs the agent can name.
        let phoneHost = await a.service.call("create", definition("on-phone", host: phoneNode, minutes: 10), by: "agent:chat", agent: "agent_default")
        guard case .failure(let refusal) = phoneHost else { return XCTFail("the phone was accepted as host") }
        XCTAssertTrue(refusal.message.contains(b.node) && refusal.message.contains(a.node), refusal.message)

        try await syncBWithA()
        XCTAssertEqual(b.store.automations.first { $0.id == "on-b" }?.host, b.node)
        XCTAssertEqual(b.engine.automations.map(\.id), ["on-b"], "Mac B runs the one the agent gave it")
        tick(after: 11, [a, b])
        XCTAssertEqual(a.fired, ["on-a"])
        XCTAssertEqual(b.fired, ["on-b"])
    }
}

/// A Mac as its peers see it: `SyncAPI` behind a JSON round trip of each page and push.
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
        return try Self.wire(try await api.push(sent))
    }
}
