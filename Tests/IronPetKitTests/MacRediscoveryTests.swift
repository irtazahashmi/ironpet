import XCTest
@testable import IronPetKit

final class MacRediscoveryTests: XCTestCase {
    private let old = URL(string: "https://192.168.1.5:47380")!
    private let new = URL(string: "https://192.168.1.9:47380")!

    private func paired(pin: String? = "aa", node: String? = "node_a") -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: old, pin: pin), token: "tok", deviceID: "dev1", nodeID: node, name: "Studio")
    }

    private func decide(_ paired: PairedDevice, _ found: [FoundService], fingerprint: String = "aa", throwing: Bool = false, log: @escaping (String) -> Void = { _ in }) async -> MacRediscovery.Decision {
        await MacRediscovery.decide(paired: paired, found: found, fingerprint: { _ in
            if throwing { throw ClientError.timedOut }
            return fingerprint
        }, log: log)
    }

    // S3
    func testSameNodeAndPinMovesTheMacAndChangesOnlyItsAddress() async {
        let service = FoundService(name: "Studio", baseURL: new, nodeID: "node_a")
        let decision = await decide(paired(), [service])
        XCTAssertEqual(decision, .move(new))
        var list = PairedDevices([paired(), PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://other:1")!), token: "t2", deviceID: "dev2")], currentID: "dev1")
        XCTAssertTrue(list.moveEndpoint(deviceID: "dev1", to: new))
        let moved = list.devices[0]
        XCTAssertEqual(moved.endpoint, ServerEndpoint(baseURL: new, pin: "aa"))
        XCTAssertEqual([moved.token, moved.deviceID, moved.nodeID, moved.name], ["tok", "dev1", "node_a", "Studio"])
        XCTAssertEqual(list.devices[1].endpoint.baseURL.absoluteString, "https://other:1")
        XCTAssertEqual(list.currentID, "dev1")
        XCTAssertFalse(list.moveEndpoint(deviceID: "dev1", to: new), "already there")
        XCTAssertFalse(list.moveEndpoint(deviceID: "nope", to: old))
    }

    // S4
    func testAnotherNodeKeeps() async {
        let decision = await decide(paired(), [FoundService(name: "X", baseURL: new, nodeID: "node_b")])
        XCTAssertEqual(decision, .keep)
    }

    // S5
    func testSameNodeWithAnotherCertificateKeepsAndLogsTheNodeNotAToken() async {
        var lines: [String] = []
        let decision = await decide(paired(), [FoundService(name: "X", baseURL: new, nodeID: "node_a")], fingerprint: "bb", log: { lines.append($0) })
        XCTAssertEqual(decision, .keep)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("node_a"))
        XCTAssertFalse(lines[0].contains("tok"))
    }

    // S6
    func testNoNodeKeyAFingerprintErrorOrNoPinKeep() async {
        let noKey = await decide(paired(), [FoundService(name: "X", baseURL: new, nodeID: nil)])
        XCTAssertEqual(noKey, .keep)
        let failing = await decide(paired(), [FoundService(name: "X", baseURL: new, nodeID: "node_a")], throwing: true)
        XCTAssertEqual(failing, .keep)
        let noPin = await decide(paired(pin: nil), [FoundService(name: "X", baseURL: new, nodeID: "node_a")])
        XCTAssertEqual(noPin, .keep)
        let noNode = await decide(paired(node: nil), [FoundService(name: "X", baseURL: new, nodeID: "node_a")])
        XCTAssertEqual(noNode, .keep)
    }

    func testTheFirstMatchingServiceWins() async {
        let a = FoundService(name: "A", baseURL: URL(string: "https://wrong:1")!, nodeID: "node_a")
        let b = FoundService(name: "B", baseURL: new, nodeID: "node_a")
        let decision = await MacRediscovery.decide(paired: paired(), found: [a, b], fingerprint: { $0.name == "A" ? "zz" : "aa" })
        XCTAssertEqual(decision, .move(new))
    }
}
