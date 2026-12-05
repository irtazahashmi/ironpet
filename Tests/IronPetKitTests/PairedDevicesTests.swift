import XCTest
@testable import IronPetKit

/// The phone's list of paired Macs (#664): what the Keychain holds instead of one `PairedDevice`.
final class PairedDevicesTests: XCTestCase {
    private func mac(_ id: String, node: String?, host: String = "192.168.1.2") -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://\(host):47380")!), token: "ipt_\(id)", deviceID: id, nodeID: node)
    }

    func testAPairingSavedBeforeTheListDecodesWithNoNodeID() throws {
        let old = Data(#"{"endpoint":{"baseURL":"https:\/\/192.168.1.2:47380","pin":"ab"},"token":"ipt_x","deviceID":"d1"}"#.utf8)
        let device = try JSONDecoder().decode(PairedDevice.self, from: old)
        XCTAssertEqual(device.deviceID, "d1")
        XCTAssertEqual(device.token, "ipt_x")
        XCTAssertNil(device.nodeID)
        XCTAssertNil(device.peerRecord, "not a peer until its node id is known")
    }

    func testTheCurrentMacIsTheMarkedOneOrTheFirst() {
        var list = PairedDevices()
        XCTAssertNil(list.current)
        list.add(mac("a", node: "node_a"))
        list.add(mac("b", node: "node_b", host: "192.168.1.3"), makeCurrent: false)
        XCTAssertEqual(list.current?.deviceID, "a")
        list.currentID = "b"
        XCTAssertEqual(list.current?.deviceID, "b")
        list.remove(deviceID: "b")
        XCTAssertEqual(list.current?.deviceID, "a")
        list.currentID = "gone"
        XCTAssertEqual(list.current?.deviceID, "a", "an unknown current falls back to the first")
    }

    func testPairingTheSameMacAgainReplacesItInPlace() {
        var list = PairedDevices([mac("a", node: "node_a"), mac("b", node: "node_b", host: "192.168.1.3")], currentID: "a")
        list.add(mac("a2", node: "node_a", host: "10.0.0.2"))
        XCTAssertEqual(list.devices.map(\.deviceID), ["a2", "b"], "the same node at a new address is the same Mac")
        XCTAssertEqual(list.currentID, "a2")

        // Without a node id on either side, the address decides.
        var legacy = PairedDevices([mac("old", node: nil)])
        legacy.add(mac("new", node: "node_n"))
        XCTAssertEqual(legacy.devices.map(\.deviceID), ["new"])
    }

    func testUpdateChangesOnlyTheSameDevice() {
        var list = PairedDevices([mac("a", node: nil)])
        XCTAssertTrue(list.update(mac("a", node: "node_a")))
        XCTAssertEqual(list.devices.first?.nodeID, "node_a")
        XCTAssertFalse(list.update(mac("z", node: "node_z")))
        XCTAssertEqual(list.devices.count, 1)
    }

    func testTheListRoundTripsThroughJSON() throws {
        let list = PairedDevices([mac("a", node: "node_a"), mac("b", node: nil, host: "192.168.1.3")], currentID: "b")
        XCTAssertEqual(try JSONDecoder().decode(PairedDevices.self, from: JSONEncoder().encode(list)), list)
    }
}
