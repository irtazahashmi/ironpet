import XCTest
import IronPetKit
@testable import IronPetRemote

/// The browse trigger and what a found service does to the pairing, with a fake browser, a fake certificate reader and a fake clock.
@MainActor
final class MacRediscovererTests: XCTestCase {
    private let old = URL(string: "https://192.168.1.5:47380")!
    private let new = URL(string: "https://192.168.1.9:47380")!
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    private func make(browse: @escaping () async -> [FoundService], fingerprint: String = "aa", browses: Counter = Counter()) -> (MacRediscoverer, MemoryCredentialStore, AppModel) {
        let device = PairedDevice(endpoint: ServerEndpoint(baseURL: old, pin: "aa"), token: "tok", deviceID: "dev1", nodeID: "node_a", name: "Studio")
        let store = MemoryCredentialStore(device)
        let defaults = UserDefaults(suiteName: "MacRediscovererTests-\(UUID().uuidString)")!
        let app = AppModel(store: store, resumeDefaults: defaults)
        let rediscoverer = MacRediscoverer(model: app, now: { self.clock }, browse: { browses.count += 1; return await browse() }, fingerprint: { _ in fingerprint })
        return (rediscoverer, store, app)
    }

    final class Counter { var count = 0 }

    func testAMatchingServiceMovesOnlyTheAddress() async {
        let (r, store, app) = make(browse: { [new] in [FoundService(name: "Studio", baseURL: new, nodeID: "node_a")] })
        let moved = await r.macUnanswered(deviceID: "dev1")
        XCTAssertTrue(moved)
        let device = store.loadAll().devices[0]
        XCTAssertEqual(device.endpoint, ServerEndpoint(baseURL: new, pin: "aa"))
        XCTAssertEqual([device.token, device.nodeID], ["tok", "node_a"])
        XCTAssertEqual(app.pairings.current?.endpoint.baseURL, new)
    }

    func testAWrongCertificateOrNodeChangesNothing() async {
        let (wrongPin, store, _) = make(browse: { [new] in [FoundService(name: "S", baseURL: new, nodeID: "node_a")] }, fingerprint: "bb")
        let a = await wrongPin.macUnanswered(deviceID: "dev1")
        XCTAssertFalse(a)
        XCTAssertEqual(store.loadAll().devices[0].endpoint.baseURL, old)
        let (wrongNode, store2, _) = make(browse: { [new] in [FoundService(name: "S", baseURL: new, nodeID: "node_z")] })
        let b = await wrongNode.macUnanswered(deviceID: "dev1")
        XCTAssertFalse(b)
        XCTAssertEqual(store2.loadAll().devices[0].endpoint.baseURL, old)
    }

    func testItBrowsesAtMostOnceAMinute() async {
        let browses = Counter()
        let (r, _, _) = make(browse: { [] }, browses: browses)
        _ = await r.macUnanswered(deviceID: "dev1")
        _ = await r.macUnanswered(deviceID: "dev1")
        XCTAssertEqual(browses.count, 1)
        clock = clock.addingTimeInterval(59)
        _ = await r.macUnanswered(deviceID: "dev1")
        XCTAssertEqual(browses.count, 1)
        clock = clock.addingTimeInterval(1)
        _ = await r.macUnanswered(deviceID: "dev1")
        XCTAssertEqual(browses.count, 2)
    }

    func testTheNetworkHealthCallsTheHookOnceTheMacHasBeenSilentForTheStripDelay() async {
        let gate = NetworkHealthTests.ManualClock()
        let network = NetworkHealth(stripDelay: .seconds(10), now: { gate.now }, sleep: { try await gate.sleep($0) })
        var calls = 0
        network.onUnanswered = { calls += 1 }
        network.reportUnreachable()
        while gate.sleepers < 1 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(calls, 0, "not before the delay")
        gate.fire()
        for _ in 0..<200 where calls == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(calls, 1)
    }

    func testAnAnswerBeforeTheDelayCallsNothing() async {
        let gate = NetworkHealthTests.ManualClock()
        let network = NetworkHealth(stripDelay: .seconds(10), now: { gate.now }, sleep: { try await gate.sleep($0) })
        var calls = 0
        network.onUnanswered = { calls += 1 }
        network.reportUnreachable()
        while gate.sleepers < 1 { try? await Task.sleep(for: .milliseconds(2)) }
        network.reportAnswered()
        gate.fire()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(calls, 0)
    }
}
