import XCTest
import IronPetKit
@testable import IronPetCore

/// The rows and status lines of "Devices paired with <Mac>" (sync step 3d).
final class PairedDevicesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_500_000)
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func device(_ id: String, lastSeen: TimeInterval? = nil, kind: SyncPeerKind = .phone) -> IronPetCore.RemoteDevice {
        IronPetCore.RemoteDevice(id: id, name: id, created: now.addingTimeInterval(-86_400), lastSeen: lastSeen.map { now.addingTimeInterval(-$0) }, kind: kind)
    }

    private func peer(_ node: String, _ direction: SyncPeerDirection, device: String? = nil, synced: TimeInterval?) -> SyncPeerRecord {
        SyncPeerRecord(nodeID: node, name: node, kind: .mac, direction: direction, deviceID: device,
                       endpoint: direction == .outbound ? URL(string: "https://mac-b.local:8443") : nil, lastSuccess: synced.map { now.addingTimeInterval(-$0) })
    }

    func testOnlyAnInboundMacRowHasTheCommandsSwitchAndNoRowHasAFullControlSwitch() {
        let phone = device("phone", kind: .phone), pc = device("pc", kind: .windows), watch = device("watch", kind: .watch), mac = device("mac", kind: .mac)
        let all = [phone, pc, watch, mac]
        let rows = PairedDevices.rows(devices: all, peers: [], now: now)
        XCTAssertEqual(rows.map { PairedDevices.controlDeviceID(for: $0, devices: all) }, [nil, nil, nil, "mac"])
    }

    /// A phone and a Mac that paired to this Mac, then a Mac this Mac paired to, each with its status.
    func testRowsListDevicesThatPairedHereThenMacsThisMacPairedTo() {
        let rows = PairedDevices.rows(
            devices: [device("phone", lastSeen: 30), device("mac-a", lastSeen: 600, kind: .mac)],
            peers: [peer("node_b", .outbound, device: "tok-b", synced: 3 * 3600), peer("node_phone", .inbound, device: "phone", synced: 30),
                    peer("node_a", .inbound, device: "mac-a", synced: 900)],
            now: now)
        XCTAssertEqual(rows.map(\.id), ["phone", "mac-a", "peer:node_b"])
        XCTAssertEqual(rows.map(\.state), [.reachable, .unreachable(since: now.addingTimeInterval(-600)),
                                           .unreachable(since: now.addingTimeInterval(-3 * 3600))])
    }

    /// #696, S2: the name a phone logged for itself replaces the one it gave at pairing, so a rename shows on the Devices page. A Mac
    /// keeps its own name, and a phone with no record keeps the pairing name.
    func testAPhoneShowsTheNameItSyncedInPlaceOfItsPairingName() {
        let renamed = IronPetCore.RemoteDevice(id: "phone", name: "iPhone", created: now, nodeID: "node_p", kind: .phone)
        let other = IronPetCore.RemoteDevice(id: "phone-2", name: "iPhone", created: now, nodeID: "node_q", kind: .phone)
        let named = [SyncedDevice(node: "node_p", name: "Work phone", kind: .phone), SyncedDevice(node: "node_a", name: "Studio", kind: .mac)]
        XCTAssertEqual(PairedDevices.rows(devices: [renamed, other], peers: [], named: named, now: now).map(\.name), ["Work phone", "iPhone"])
        XCTAssertEqual(PairedDevices.rows(devices: [renamed], peers: [], now: now).map(\.name), ["iPhone"])
    }

    /// Decision 5: the last contact within two minutes is reachable, one older is unreachable since that time. A phone in remote mode
    /// never syncs, so its last request counts.
    func testReachableIsTheLastContactWithinTwoMinutes() {
        XCTAssertEqual(PairedDevices.state(lastContact: now.addingTimeInterval(-120), now: now), .reachable)
        XCTAssertEqual(PairedDevices.state(lastContact: now.addingTimeInterval(-121), now: now), .unreachable(since: now.addingTimeInterval(-121)))
        XCTAssertEqual(PairedDevices.state(lastContact: nil, now: now), .unreachable(since: nil))
        let remoteMode = PairedDevices.rows(devices: [device("phone", lastSeen: 20)], peers: [], now: now)
        XCTAssertEqual(remoteMode.first?.state, .reachable)
        let synced = PairedDevices.rows(devices: [device("phone")], peers: [peer("node_p", .inbound, device: "phone", synced: 10)], now: now)
        XCTAssertEqual(synced.first?.state, .reachable)
    }

    /// An outbound row that is not in `sync_peers` as outbound is not listed, and an inbound peer row alone lists nothing: the
    /// device's token in `remote_devices` is what makes a device paired to this Mac.
    func testOnlyOutboundPeersAndPairedDevicesMakeRows() {
        let rows = PairedDevices.rows(devices: [], peers: [peer("node_gone", .inbound, device: "revoked", synced: 5)], now: now)
        XCTAssertTrue(rows.isEmpty)
    }

    func testStatusText() {
        XCTAssertEqual(PairedDevices.statusText(.reachable, now: now, calendar: calendar), "Reachable")
        XCTAssertEqual(PairedDevices.statusText(.unreachable(since: nil), now: now, calendar: calendar), "Not reached yet")
        let today = PairedDevices.statusText(.unreachable(since: now.addingTimeInterval(-600)), now: now, calendar: calendar)
        XCTAssertTrue(today.hasPrefix("Unreachable since today "), today)
        let startOfDay = calendar.startOfDay(for: now)
        let yesterday = PairedDevices.statusText(.unreachable(since: startOfDay.addingTimeInterval(-3600)), now: now, calendar: calendar)
        XCTAssertTrue(yesterday.hasPrefix("Unreachable since yesterday "), yesterday)
        let older = PairedDevices.moment(startOfDay.addingTimeInterval(-3 * 86_400), now: now, calendar: calendar)
        XCTAssertFalse(older.hasPrefix("today") || older.hasPrefix("yesterday"), older)
        XCTAssertTrue(older.contains("2026"), older)
    }
}
