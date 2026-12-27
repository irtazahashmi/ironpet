import XCTest
import IronPetKit
@testable import IronPetCore

/// The control switch's store side (#1250): the scope, the call log and the Devices row it writes for.
final class RemoteMacControlTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_500_000)

    private func service() throws -> RemoteService {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        return RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()))
    }

    private func add(_ service: RemoteService, _ id: String, kind: SyncPeerKind, node: String? = nil, scopes: Set<String> = []) throws {
        try service.store.add(RemoteDevice(id: id, name: id, created: now, scopes: scopes, nodeID: node, kind: kind), tokenHash: RemoteHash.hex(id))
    }

    // MARK: S6

    func testOnlyAMacOrAPhoneCanHoldTheControlScope() throws {
        let service = try service()
        try add(service, "phone", kind: .phone)
        try add(service, "watch", kind: .watch)
        try add(service, "mac", kind: .mac)
        XCTAssertFalse(service.setControlAccess("watch", granted: true))
        XCTAssertFalse(service.setControlAccess("gone", granted: true))
        XCTAssertTrue(service.store.devices().allSatisfy { !$0.has(RemoteScope.control) })
        XCTAssertTrue(service.setControlAccess("mac", granted: true))
        let mac = try XCTUnwrap(service.store.devices().first { $0.id == "mac" })
        XCTAssertTrue(RemoteMacControl.allowed(mac))
        // Each has its own switch.
        let phoneBefore = try XCTUnwrap(service.store.devices().first { $0.id == "phone" })
        XCTAssertFalse(RemoteMacControl.allowed(phoneBefore))
        XCTAssertTrue(service.setControlAccess("phone", granted: true))
        XCTAssertTrue(RemoteMacControl.allowed(try XCTUnwrap(service.store.devices().first { $0.id == "phone" })))
        // A watch with the scope written straight to the store is still not allowed.
        let watch = RemoteDevice(id: "w", name: "w", created: now, scopes: [RemoteScope.control], kind: .watch)
        XCTAssertFalse(RemoteMacControl.allowed(watch))
    }

    func testRevokingTheSwitchTellsTheListenerAndTheActivityFeed() throws {
        let service = try service()
        try add(service, "mac", kind: .mac)
        let revoked = Box<[String]>([])
        let titles = Box<[String]>([])
        service.onControlRevoked = { id in revoked.value.append(id) }
        service.activity = { titles.value.append($0.title) }
        XCTAssertTrue(service.setControlAccess("mac", granted: true))
        XCTAssertTrue(service.setControlAccess("mac", granted: false))
        XCTAssertEqual(revoked.value, ["mac"])
        XCTAssertEqual(titles.value, ["Allowed commands and files for mac", "Stopped commands and files for mac"])
        XCTAssertFalse(try XCTUnwrap(service.store.devices().first).has(RemoteScope.control))
    }

    /// S6: a removed device, one by one or through Revoke all, is announced so its commands can stop.
    func testRevokingADeviceAndRevokeAllAnnounceEachRemovedDevice() throws {
        let service = try service()
        for id in ["a", "b", "c"] { try add(service, id, kind: .mac) }
        let removed = Box<[String]>([])
        service.onDeviceRemoved = { id in removed.value.append(id) }
        XCTAssertTrue(service.revoke("a"))
        XCTAssertFalse(service.revoke("a"))
        XCTAssertEqual(removed.value, ["a"])
        service.revokeAllAndRotate()
        XCTAssertEqual(Set(removed.value), ["a", "b", "c"])
        XCTAssertEqual(removed.value.count, 3)
    }

    // MARK: S7

    func testAnOutboundRowWritesTheHiddenTokenRowOfThatMac() throws {
        let hidden = RemoteDevice(id: "tok-b", name: "Mac B", created: now, nodeID: "node_b", kind: .mac)
        let inbound = RemoteDevice(id: "mac-a", name: "Mac A", created: now, nodeID: "node_a", kind: .mac)
        let phone = RemoteDevice(id: "phone", name: "phone", created: now, nodeID: "node_p", kind: .phone)
        let outbound = SyncPeerRecord(nodeID: "node_b", name: "Mac B", kind: .mac, direction: .outbound, deviceID: "x", endpoint: URL(string: "https://b.local:1"))
        let lonely = SyncPeerRecord(nodeID: "node_c", name: "Mac C", kind: .mac, direction: .outbound, deviceID: "y", endpoint: URL(string: "https://c.local:1"))
        let devices = [hidden, inbound, phone]
        let rows = PairedDevices.rows(devices: devices, peers: [outbound, lonely], now: now)
        XCTAssertEqual(rows.map(\.id), ["mac-a", "phone", "peer:node_b", "peer:node_c"])
        XCTAssertEqual(rows.map { PairedDevices.controlDeviceID(for: $0, devices: devices) }, ["mac-a", "phone", "tok-b", nil])
    }

    // MARK: S8

    func testToolLogRowsAreWrittenReadBackAndPrunedAfterThirtyDays() throws {
        let store = try service().store
        let fresh = RemoteToolLogRow(at: now, deviceID: "mac", deviceName: "Mac A", agent: "claude", tool: "files_write", path: "/tmp/x", ok: true)
        let stale = RemoteToolLogRow(at: now.addingTimeInterval(-31 * 86_400), deviceID: "mac", deviceName: "Mac A", agent: "claude", tool: "files_read", path: nil, ok: false)
        store.logTool(stale)
        store.logTool(fresh)
        XCTAssertEqual(store.toolLog(), [fresh, stale])
        store.pruneToolLog(now: now)
        XCTAssertEqual(store.toolLog(), [fresh])
        XCTAssertTrue(store.accessLog().isEmpty)
    }

    func testTheLedgerOnlyTrustsWhatThatDeviceRead() {
        let ledger = RemoteReadLedger()
        ledger.record(device: "a", path: "/x", hash: "h")
        XCTAssertEqual(ledger.hash(device: "a", path: "/x"), "h")
        XCTAssertNil(ledger.hash(device: "b", path: "/x"))
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
