import XCTest
import IronPetKit
@testable import IronPetCore

/// Step 6a of the sync epic: every automation names its host, the Host picker offers this Mac and the paired Macs, a host change
/// moves the automation to another engine, and a synced edit that fails validation is written to the automation's log.
@MainActor
final class AutomationHostTests: XCTestCase {
    private var dir: URL!
    private let otherMac = "node_aaaa1111bbbb2222"
    private let phoneNode = "node_cccc3333dddd4444"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-automation-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func paths(_ name: String = "mac") -> AutomationPaths {
        AutomationPaths(file: dir.appendingPathComponent("\(name)/automations.json"), directory: dir.appendingPathComponent("\(name)/automations"))
    }

    private func automation(_ id: String, host: String? = nil) -> Automation {
        Automation(id: id, name: "Stretch \(id)", enabled: true, trigger: .init(type: "interval", minutes: 45, clock: "wall"),
                   action: .init(type: "bubble", title: "Stretch", body: "Stand up."), createdBy: "user", agentId: "agent_default", host: host)
    }

    private func service(_ store: AutomationStore, _ database: Database) -> AutomationService {
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        return AutomationService(store: store, engine: engine, database: database)
    }

    private func devices(this node: String?, paired: [SyncPeerRecord] = [], named: [SyncedDevice] = []) -> SessionDevices {
        SessionDevices(thisNode: node, thisName: "MacBook Pro", devices: [], peers: paired, tokens: [], named: named, now: Date())
    }

    private func macPeer(_ node: String, _ name: String) -> SyncPeerRecord {
        SyncPeerRecord(nodeID: node, name: name, kind: .mac, direction: .outbound, lastSuccess: Date())
    }

    // MARK: Validator

    func testAHostMustBeANodeId() async {
        XCTAssertEqual(AutomationValidator.validate(automation("tea", host: otherMac)), [])
        XCTAssertEqual(AutomationValidator.validate(automation("tea", host: nil)), [])
        for bad in ["MacBook Pro", "", "node_", "node_ab cd", "device_1234"] {
            XCTAssertTrue(AutomationValidator.validate(automation("tea", host: bad)).contains { $0.hasPrefix("host must be a node id") }, bad)
        }
    }

    // MARK: S2, the host moves

    func testPickingAnotherMacStopsThisMacScheduling() async throws {
        let mac = try fresh()
        SyncFiles.shared = SyncFiles(database: mac)
        let store = AutomationStore(paths: paths(), watch: false)
        let service = service(store, mac)
        let api = AutomationsAPI(service: service)
        try store.replace([automation("water")], agent: .default)
        let thisNode = try XCTUnwrap(NodeIdentity.nodeID(in: mac))
        XCTAssertEqual(service.engine.automations.map(\.id), ["water"])

        try api.setHost("water", otherMac)

        XCTAssertEqual(store.automations.first?.host, otherMac)
        XCTAssertEqual(service.engine.automations.map(\.id), [], "this Mac's engine no longer schedules it")
        let logged = try mac.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.automation && $0.field == "host" && $0.nodeID == thisNode }
        XCTAssertEqual(logged.last?.value, "\"\(otherMac)\"", "the host change is on the change log")

        XCTAssertThrowsError(try api.setHost("water", "MacBook Pro"), "a name is not a node id")
        XCTAssertEqual(store.automations.first?.host, otherMac)
    }

    func testThePickerWritesTheHostIntoTheEditedJson() async throws {
        let json = AutomationsAPI.settingHost(otherMac, in: #"{"id":"water","host":"node_old"}"#)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(object["host"] as? String, otherMac)
        XCTAssertEqual(AutomationsAPI.settingHost(otherMac, in: "not json"), "not json")
    }

    func testAnEditWithAHostThatIsNotANodeIsRefusedBeforeSaving() async throws {
        let mac = try fresh()
        SyncFiles.shared = SyncFiles(database: mac)
        let store = AutomationStore(paths: paths(), watch: false)
        let service = service(store, mac)
        try store.replace([automation("water")], agent: .default)
        let edited = AutomationsAPI.settingHost("MacBook Pro", in: service.json(for: store.automations[0]))
        let problem = service.saveEdited(id: "water", json: edited)
        XCTAssertEqual(problem?.contains("host must be a node id"), true)
        XCTAssertNotEqual(store.automations.first?.host, "MacBook Pro")
    }

    // MARK: S3, an old file

    func testAFileFromBeforeHostsGetsThisMacAsHostAndKeepsItsNextRun() async throws {
        let mac = try fresh()
        let file = paths()
        try FileManager.default.createDirectory(at: file.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(AutomationFile(automations: [automation("water")])).write(to: file.file)
        let store = AutomationStore(paths: file, watch: false)
        let service = service(store, mac)
        let before = service.engine.nextRun(store.automations[0])
        XCTAssertNil(store.automations[0].host)

        SyncFiles.shared = SyncFiles(database: mac)
        store.reload(force: true)

        XCTAssertEqual(store.automations[0].host, try XCTUnwrap(NodeIdentity.nodeID(in: mac)))
        XCTAssertEqual(service.engine.automations.map(\.id), ["water"])
        XCTAssertEqual(service.engine.nextRun(store.automations[0]), before)
    }

    // MARK: S4, a rejected synced edit

    func testASyncedEditThatFailsValidationIsWrittenToTheAutomationsLog() async throws {
        let mac = try fresh()
        SyncFiles.shared = SyncFiles(database: mac)
        let store = AutomationStore(paths: paths(), watch: false)
        let service = service(store, mac)
        try store.replace([automation("water")], agent: .default)
        _ = SyncFiles.shared?.pending(SyncLog.automation)

        let version = FieldVersion(wallMs: Int64(Date().timeIntervalSince1970 * 1000) + 60_000, counter: 0, node: otherMac)
        let edit = Change(id: Change.id(node: otherMac, sequence: 1), recordType: SyncLog.automation, recordID: "water", field: "host",
                          op: .set, value: "\"MacBook Pro\"", version: version, nodeID: otherMac, agentID: nil)
        try mac.write { try SyncLog.apply($0, [edit]) }
        store.applySynced()

        XCTAssertEqual(store.automations.first?.host, try XCTUnwrap(NodeIdentity.nodeID(in: mac)), "the edit did not apply")
        let log = service.engine.state.logs(automation: "water", limit: 10)
        let rejected = try XCTUnwrap(log.first { $0.summary.hasPrefix("Rejected a synced edit") })
        XCTAssertTrue(rejected.summary.contains(otherMac), rejected.summary)
        XCTAssertTrue(rejected.detail.contains("host must be a node id"), rejected.detail)
    }

    // MARK: Names and choices

    func testAHostIsNamedByItsDevice() async throws {
        let mac = try fresh()
        SyncFiles.shared = SyncFiles(database: mac)
        let store = AutomationStore(paths: paths(), watch: false)
        let service = service(store, mac)
        let thisNode = try XCTUnwrap(store.node)
        service.devices = { [self] in devices(this: thisNode, paired: [macPeer(otherMac, "agent-test")]) }
        XCTAssertEqual(service.hostName(thisNode), "MacBook Pro")
        XCTAssertEqual(service.hostName(otherMac), "agent-test")
        XCTAssertEqual(service.hostName("node_ffff"), "Another device", "a node with no known name")

        try store.replace([automation("water", host: otherMac)], agent: .default)
        let status = try AutomationsAPI(service: service).status("water")
        XCTAssertEqual(status.host, otherMac)
        XCTAssertEqual(status.hostName, "agent-test")
        XCTAssertEqual(service.summary(store.automations[0])["hostName"] as? String, "agent-test")
    }

    func testThePickerOffersThisMacAndThePairedMacsAndNoPhone() async throws {
        let mac = try fresh()
        SyncFiles.shared = SyncFiles(database: mac)
        let store = AutomationStore(paths: paths(), watch: false)
        let service = service(store, mac)
        let thisNode = try XCTUnwrap(store.node)
        let phone = SyncPeerRecord(nodeID: phoneNode, name: "iPhone", kind: .phone, direction: .inbound, lastSuccess: Date())
        service.devices = { [self] in devices(this: thisNode, paired: [macPeer(otherMac, "agent-test"), phone]) }

        let choices = service.hostChoices(current: thisNode)
        XCTAssertEqual(choices.map(\.name), ["MacBook Pro", "agent-test"])
        XCTAssertEqual(choices.map(\.isThisMac), [true, false])
        XCTAssertFalse(choices.contains { $0.node == phoneNode })

        // A host that is no longer paired stays in the list, so opening the sheet does not change it.
        XCTAssertEqual(service.hostChoices(current: "node_gone").map(\.node), [thisNode, otherMac, "node_gone"])
    }
}
