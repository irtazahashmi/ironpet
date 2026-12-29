import XCTest
import IronPetKit
@testable import IronPetCore

/// The peer registry (#664): `sync_peers` on the Mac, the node ids pairing exchanges, and the sync routes' record of each peer's last
/// success. The routes themselves are in `RemoteSyncTests` (macOS only); this covers the rules, which run on Linux too.
final class SyncPeerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let phoneNode = "node_00000000000000ab"

    private func database() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func service(_ database: Database) -> RemoteService {
        let service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()), now: { [unowned self] in clock })
        service.hostName = { "Studio\nMac" }
        return service
    }

    /// Pairs through the service the way the routes do: a code, the request, Allow for a Mac, and the poll that hands out the token.
    private func pair(_ service: RemoteService, nodeID: String?, kind: String? = nil) throws -> (deviceID: String, poll: RemotePollResult) {
        let code = service.newPairingCode().code
        guard case .accepted(let accepted) = service.pair(code: code, deviceName: "Ana's phone", publicKey: nil, nodeID: nodeID, kind: kind) else {
            XCTFail("pairing was refused")
            throw CancellationError()
        }
        // A phone is in at once with a valid code. Only a Mac waits for Allow.
        if kind == "mac" { service.decide(accepted.pairingID, allow: true) }
        let poll = service.poll(id: accepted.pairingID, secret: accepted.secret)
        guard case .allowed(_, let deviceID, _, _) = poll else { XCTFail("not allowed: \(poll)"); return ("", poll) }
        return (deviceID, poll)
    }

    // MARK: The store

    func testStateIsReachableForTwoMinutesAfterTheLastSuccess() {
        var record = SyncPeerRecord(nodeID: phoneNode, name: "Phone", kind: .phone, direction: .inbound)
        XCTAssertEqual(record.state(now: start), .unreachable(since: nil), "never synced")
        record.lastSuccess = start
        XCTAssertEqual(record.state(now: start.addingTimeInterval(120)), .reachable)
        XCTAssertEqual(record.state(now: start.addingTimeInterval(121)), .unreachable(since: start))
    }

    func testSuccessAndFailureAreRecordedPerPeer() throws {
        let peers = SyncPeerStore(database: try database())
        let mac = SyncPeerRecord(nodeID: "node_00000000000000cd", name: "Studio", kind: .mac, direction: .outbound, deviceID: "d1",
                                 endpoint: URL(string: "https://192.168.1.2:47380"), pin: String(repeating: "a", count: 64))
        try peers.recordFailure(mac, at: start)
        XCTAssertEqual(peers.all(), [mac], "a peer that never synced keeps no time")

        try peers.recordSuccess(mac, at: start.addingTimeInterval(10))
        try peers.recordFailure(mac, at: start.addingTimeInterval(200))
        try peers.recordFailure(mac, at: start.addingTimeInterval(300))
        let failed = try XCTUnwrap(peers.peer(nodeID: mac.nodeID))
        XCTAssertEqual(failed.lastSuccess, start.addingTimeInterval(10))
        XCTAssertEqual(failed.unreachableSince, start.addingTimeInterval(10), "unreachable since the last success, not the latest failure")
        XCTAssertEqual(failed.endpoint, mac.endpoint)
        XCTAssertEqual(failed.pin, mac.pin)

        try peers.recordSuccess(mac, at: start.addingTimeInterval(400))
        XCTAssertNil(peers.peer(nodeID: mac.nodeID)?.unreachableSince)
        XCTAssertTrue(peers.remove(nodeID: mac.nodeID))
        XCTAssertTrue(peers.all().isEmpty)
    }

    func testANewNodeForTheSameTokenReplacesTheOldRow() throws {
        let peers = SyncPeerStore(database: try database())
        try peers.recordSuccess(SyncPeerRecord(nodeID: phoneNode, name: "Phone", kind: .phone, direction: .inbound, deviceID: "d1"), at: start)
        try peers.upsert(SyncPeerRecord(nodeID: "node_00000000000000ff", name: "Phone", kind: .phone, direction: .inbound, deviceID: "d1"))
        XCTAssertEqual(peers.all().map(\.nodeID), ["node_00000000000000ff"])
        try peers.upsert(SyncPeerRecord(nodeID: phoneNode, name: "Other", kind: .phone, direction: .inbound, deviceID: "d2"))
        XCTAssertEqual(peers.all().count, 2)
    }

    func testNodeIDsFromOtherDevicesAreChecked() {
        XCTAssertTrue(SyncPeerStore.isValidNodeID("node_0123456789abcdef"))
        for bad in ["", "node_", "phone_1", "node_a b", "node_é", "node_" + String(repeating: "a", count: 60), "node_a;DROP"] {
            XCTAssertFalse(SyncPeerStore.isValidNodeID(bad), bad)
        }
    }

    // MARK: Pairing

    func testPairingRecordsThePhonesNodeAndHandsOutTheMacs() throws {
        let database = try database()
        let service = service(database)
        let (deviceID, poll) = try pair(service, nodeID: phoneNode)

        let device = try XCTUnwrap(service.devices.first)
        XCTAssertEqual(device.nodeID, phoneNode)
        XCTAssertEqual(device.kind, .phone)
        XCTAssertEqual(service.store.peers.all(), [SyncPeerRecord(nodeID: phoneNode, name: "Ana's phone", kind: .phone, direction: .inbound, deviceID: deviceID)])
        guard case .allowed(_, _, let macNode, let name) = poll else { return XCTFail("\(poll)") }
        XCTAssertEqual(macNode, NodeIdentity.nodeID(in: database))
        XCTAssertNotNil(macNode)
        XCTAssertEqual(name, "StudioMac", "the name is one clean line")
    }

    func testAPairingWithABadNodeIDOrKindIsRefusedBeforeItUsesTheCode() throws {
        let service = service(try database())
        let code = service.newPairingCode().code
        XCTAssertEqual(service.pair(code: code, deviceName: "Phone", publicKey: nil, nodeID: "phone 1"), .invalid("node_id must be a node id"))
        XCTAssertEqual(service.pair(code: code, deviceName: "Phone", publicKey: nil, nodeID: phoneNode, kind: "tablet"), .invalid("device_kind must be phone, mac or windows"))
        guard case .accepted = service.pair(code: code, deviceName: "Mac B", publicKey: nil, nodeID: phoneNode, kind: "mac") else {
            return XCTFail("the code was used up by a refused request")
        }
    }

    func testAWindowsPairingIsAcceptedAndRecordedAsWindows() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: phoneNode, kind: "windows")
        XCTAssertEqual(service.devices.first?.kind, .windows)
        XCTAssertEqual(service.store.peers.all().first?.kind, .windows)
    }

    func testAMacPairingIsRecordedAsAMac() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: phoneNode, kind: "mac")
        XCTAssertEqual(service.devices.first?.kind, .mac)
        XCTAssertEqual(service.store.peers.all().first?.kind, .mac)
    }

    /// A Mac that pastes its own link names its own node: refused before Allow, so it gets no device or peer row for itself.
    func testAPairingFromThisMacsOwnNodeIsRefused() throws {
        let database = try database()
        let service = service(database)
        let own = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        let code = service.newPairingCode().code
        XCTAssertEqual(service.pair(code: code, deviceName: "Studio Mac", publicKey: nil, nodeID: own, kind: "mac"),
                       .invalid("That is this Mac's own pairing link. Copy the link from the other Mac."))
        XCTAssertTrue(service.devices.isEmpty)
        XCTAssertTrue(service.store.peers.all().isEmpty)
    }

    /// Two Macs that paste each other's links at once: this Mac paired out to the other while its Allow bubble waited, so Allow is
    /// refused and the pair keeps one connection.
    func testAllowIsRefusedForAMacThisOnePairedToMeanwhile() throws {
        let service = service(try database())
        let code = service.newPairingCode().code
        guard case .accepted(let accepted) = service.pair(code: code, deviceName: "Mac B", publicKey: nil, nodeID: phoneNode, kind: "mac") else {
            return XCTFail("pairing was refused")
        }
        let outbound = SyncPeerRecord(nodeID: phoneNode, name: "Mac B", kind: .mac, direction: .outbound, deviceID: "theirs",
                                      endpoint: URL(string: "https://mac-b.local:8443"))
        try service.store.peers.upsert(outbound)
        service.decide(accepted.pairingID, allow: true)
        XCTAssertEqual(service.poll(id: accepted.pairingID, secret: accepted.secret), .denied)
        XCTAssertTrue(service.devices.isEmpty)
        XCTAssertEqual(service.store.peers.all().map(\.direction), [.outbound])
    }

    // MARK: Sync

    /// A phone paired before node ids were exchanged: no node and no peer until it names its node on a sync.
    func testAPhonePairedBeforeNodeIDsIsLearnedOnItsNextSync() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: nil)
        XCTAssertNil(service.devices.first?.nodeID)
        XCTAssertTrue(service.store.peers.all().isEmpty)

        // An old build sends no header: nothing to record yet.
        service.syncSucceeded(device: try XCTUnwrap(service.devices.first), reportedNode: nil)
        XCTAssertTrue(service.store.peers.all().isEmpty)

        clock = start.addingTimeInterval(30)
        service.syncSucceeded(device: try XCTUnwrap(service.devices.first), reportedNode: phoneNode)
        XCTAssertEqual(service.devices.first?.nodeID, phoneNode)
        let peer = try XCTUnwrap(service.store.peers.all().first)
        XCTAssertEqual(peer.nodeID, phoneNode)
        XCTAssertEqual(peer.lastSuccess, clock)
        XCTAssertEqual(peer.state(now: clock.addingTimeInterval(60)), .reachable)
        XCTAssertEqual(peer.state(now: clock.addingTimeInterval(180)), .unreachable(since: clock))
    }

    func testEachSyncMovesTheLastSuccess() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: phoneNode)
        let device = try XCTUnwrap(service.devices.first)
        service.syncSucceeded(device: device, reportedNode: phoneNode)
        clock = start.addingTimeInterval(90)
        service.syncSucceeded(device: device, reportedNode: nil)
        XCTAssertEqual(service.store.peers.peer(nodeID: phoneNode)?.lastSuccess, clock, "the node from pairing is enough")
    }

    func testRevokingADeviceDropsItsPeer() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: phoneNode)
        _ = try pair(service, nodeID: "node_00000000000000ee")
        XCTAssertEqual(service.store.peers.all().count, 2)
        XCTAssertTrue(service.revoke(try XCTUnwrap(service.devices.first { $0.nodeID == phoneNode }).id))
        XCTAssertEqual(service.store.peers.all().map(\.nodeID), ["node_00000000000000ee"])
        service.revokeAllAndRotate()
        XCTAssertTrue(service.store.peers.all().isEmpty)
    }

    /// #668: a device that syncs forgets this Mac on a 401, so a token check whose read of `remote_devices` fails is `unavailable`
    /// (503), not `unauthorized`. A token the table does not hold is still `unauthorized`.
    func testATokenCheckThatCannotReadTheDevicesIsUnavailableNotUnauthorized() throws {
        let database = try database()
        let service = service(database)
        let (_, poll) = try pair(service, nodeID: phoneNode)
        guard case .allowed(let token, _, _, _) = poll else { return XCTFail("not allowed") }
        guard case .device = service.authenticate(authorization: "Bearer \(token)", origin: nil) else { return XCTFail("the token does not work") }
        XCTAssertEqual(service.authenticate(authorization: "Bearer ipt_wrong", origin: nil), .unauthorized)

        try database.write { try $0.execute("DROP TABLE remote_devices") }
        XCTAssertEqual(service.authenticate(authorization: "Bearer \(token)", origin: nil), .unavailable)
    }

    /// A sync that was on its way when the device was revoked does not add it back.
    func testASyncThatEndsAfterRevokeRecordsNothing() throws {
        let service = service(try database())
        _ = try pair(service, nodeID: phoneNode)
        let device = try XCTUnwrap(service.devices.first)
        XCTAssertTrue(service.revoke(device.id))
        service.syncSucceeded(device: device, reportedNode: phoneNode)
        XCTAssertTrue(service.store.peers.all().isEmpty)
    }

    /// A Mac database from before this step: its paired phone keeps working, counts as a phone, and has no node id yet.
    func testAnUpgradedDatabaseKeepsItsDevicesAsPhonesWithNoNodeID() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-peers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("ironpet.db")
        let before = try Database(path: file, migrations: AppMigrations.all.filter { $0.version <= 616 })
        try before.write {
            try $0.execute("INSERT INTO remote_devices(id, name, token_hash, created) VALUES('d1', 'Old phone', ?, 1)", [RemoteHash.hex("ipt_old")])
        }
        let after = try Database(path: file, migrations: AppMigrations.all)
        let store = RemoteStore(database: after)
        let device = try XCTUnwrap(store.device(tokenHash: RemoteHash.hex("ipt_old")))
        XCTAssertEqual(device.kind, .phone)
        XCTAssertNil(device.nodeID)
        XCTAssertTrue(store.peers.all().isEmpty)
    }
}
