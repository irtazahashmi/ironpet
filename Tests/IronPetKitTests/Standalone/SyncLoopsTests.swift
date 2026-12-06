import XCTest
@testable import IronPetKit

/// The standalone phone with several Macs (#666): a loop per pairing, each recording its own Mac in `sync_peers`, removal that stops
/// one loop and keeps the data, and the status line the Devices section shows.
final class SyncLoopsTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func database() throws -> StandaloneDatabase {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-loops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return StandaloneDatabase(directory: directory)
    }

    private func add(_ database: StandaloneDatabase, _ id: String) async throws {
        try await LocalInboxRemote(database: database).deliver(QueuedInboxItem(id: id, title: "Item \(id)"))
    }

    private func titles(_ database: StandaloneDatabase) async throws -> [String] {
        try await LocalInboxRemote(database: database).items().map(\.title).sorted()
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: () async throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func pairing(_ mac: StandaloneDatabase, id: String, token: String = "ipt_x") throws -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://\(id).local:47380")!, pin: String(repeating: "a", count: 64)),
                     token: token, deviceID: id, nodeID: try XCTUnwrap(mac.nodeID), name: "Mac \(id)")
    }

    /// Loops over `macs`, keyed by device id, with the peer each loop calls and how many loops were made.
    @MainActor
    private final class Fixture {
        let phone: StandaloneDatabase
        var peers: [String: DatabasePeer] = [:]
        var made: [String] = []
        lazy var loops = SyncLoops { [unowned self] device in
            made.append(device.deviceID)
            let peer = peers[device.deviceID]!
            return SyncLoop(local: phone, peer: peer, interval: .milliseconds(150), debounce: .milliseconds(30),
                            registration: SyncLoop.Registration(store: phone.peers, device: device))
        }
        init(phone: StandaloneDatabase) { self.phone = phone }
    }

    @MainActor
    func testThePhoneSyncsWithEachPairedMacAndRelaysBetweenThem() async throws {
        let phone = try database(), macA = try database(), macB = try database()
        try await add(macA, "a-1")
        try await add(macB, "b-1")
        let fixture = Fixture(phone: phone)
        fixture.peers = ["A": DatabasePeer(macA), "B": DatabasePeer(macB)]
        let a = try pairing(macA, id: "A"), b = try pairing(macB, id: "B")

        fixture.loops.update([a])
        fixture.loops.start()
        try await poll { try await titles(phone) == ["Item a-1"] }

        // Paired with B later, from Settings: its loop starts at once, since the set is started.
        fixture.loops.update([a, b])
        XCTAssertEqual(fixture.loops.deviceIDs, ["A", "B"])
        try await poll {
            let onA = try await titles(macA), onB = try await titles(macB)
            return onA.contains("Item b-1") && onB.contains("Item a-1")
        }
        let onA = try await titles(macA), onB = try await titles(macB), onPhone = try await titles(phone)
        XCTAssertEqual(onPhone, ["Item a-1", "Item b-1"])
        XCTAssertEqual(onA, onPhone, "B's item reaches A through the phone")
        XCTAssertEqual(onB, onPhone)

        try await add(phone, "phone-1")
        try await poll {
            let onA = try await titles(macA), onB = try await titles(macB)
            return onA.contains("Item phone-1") && onB.contains("Item phone-1")
        }

        await poll { phone.peers.all().filter { $0.lastSuccess != nil }.count == 2 }
        XCTAssertEqual(Set(phone.peers.all().map(\.nodeID)), Set([macA.nodeID, macB.nodeID].compactMap { $0 }))
        XCTAssertEqual(phone.peers.all().map { $0.state() }, [.reachable, .reachable])
        fixture.loops.stop()
    }

    @MainActor
    func testUpdateKeepsALoopWhenOnlyTheNodeIsLearnedAndReplacesItOnANewToken() throws {
        let phone = try database(), mac = try database()
        let fixture = Fixture(phone: phone)
        fixture.peers = ["A": DatabasePeer(mac)]
        var device = try pairing(mac, id: "A")
        device.nodeID = nil
        fixture.loops.update([device])
        let first = fixture.loops.loop(deviceID: "A")

        device.nodeID = mac.nodeID
        fixture.loops.update([device])
        XCTAssertTrue(fixture.loops.loop(deviceID: "A") === first, "a learned node id does not restart the loop")

        device.token = "ipt_new"
        fixture.loops.update([device])
        XCTAssertFalse(fixture.loops.loop(deviceID: "A") === first, "a new token makes a new loop")
        XCTAssertEqual(fixture.made, ["A", "A"])

        fixture.loops.update([])
        XCTAssertNil(fixture.loops.loop(deviceID: "A"))
        XCTAssertEqual(fixture.loops.deviceIDs, [])
    }

    /// Removing a Mac stops its loop for good and keeps what it synced; the other Mac keeps syncing.
    @MainActor
    func testRemovingAMacStopsItsLoopAndKeepsTheData() async throws {
        let phone = try database(), macA = try database(), macB = try database()
        try await add(macA, "a-1")
        let fixture = Fixture(phone: phone)
        let peerA = DatabasePeer(macA), peerB = DatabasePeer(macB)
        fixture.peers = ["A": peerA, "B": peerB]
        fixture.loops.update([try pairing(macA, id: "A"), try pairing(macB, id: "B")])
        fixture.loops.start()
        try await poll { try await titles(macB).contains("Item a-1") }

        await fixture.loops.removeAndWait(deviceID: "A")
        XCTAssertTrue(phone.peers.remove(nodeID: try XCTUnwrap(macA.nodeID)))
        let calls = peerA.calls
        try await add(phone, "after")
        try await poll { try await titles(macB).contains("Item after") }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(peerA.calls, calls, "a removed Mac gets no more requests")
        XCTAssertNil(phone.peers.peer(nodeID: try XCTUnwrap(macA.nodeID)), "nothing records the removed Mac again")
        let kept = try await titles(phone)
        XCTAssertTrue(kept.contains("Item a-1"), "data synced from the removed Mac stays")
        fixture.loops.stop()
    }

    // MARK: Status line

    func testTheStatusLineNamesReachableOrTheLastSuccess() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let locale = Locale(identifier: "en_GB")
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 15, minute: 0)))
        let at = { (day: Int, hour: Int, minute: Int) in calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }

        let record = SyncPeerRecord(nodeID: "node_a", name: "Studio", kind: .mac, direction: .outbound, lastSuccess: now.addingTimeInterval(-119))
        XCTAssertEqual(record.state(now: now).label(now: now, calendar: calendar, locale: locale), "Reachable")
        var stale = record
        stale.lastSuccess = now.addingTimeInterval(-121)
        XCTAssertEqual(stale.state(now: now).label(now: now, calendar: calendar, locale: locale), "Unreachable since today 14:57",
                       "over 2 minutes since the last success")
        XCTAssertEqual(SyncPeerState.unreachable(since: at(5, 9, 12)).label(now: now, calendar: calendar, locale: locale), "Unreachable since today 09:12")
        XCTAssertEqual(SyncPeerState.unreachable(since: at(4, 18, 40)).label(now: now, calendar: calendar, locale: locale), "Unreachable since yesterday 18:40")
        XCTAssertEqual(SyncPeerState.unreachable(since: at(1, 8, 5)).label(now: now, calendar: calendar, locale: locale), "Unreachable since 1 Dec 08:05")
        XCTAssertEqual(SyncPeerState.unreachable(since: nil).label(now: now, calendar: calendar, locale: locale), "Not synced yet")
    }
}
