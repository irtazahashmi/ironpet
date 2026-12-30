import XCTest
@testable import IronPet
@testable import IronPetKit
@testable import IronPetCore
@testable import IronPetRemoteNetwork

/// The phone listener follows Tailscale and the network: it starts on the Tailscale address when Tailscale comes up after the app,
/// and it moves when the address changes (issue 1372).
@MainActor
final class RemoteTailscaleFollowTests: XCTestCase {
    private let host = "mac-test.example-tail.ts.net"
    private let ip = "100.101.102.103"
    private let fast = RemoteController.Timing(debounce: .milliseconds(10), retry: .milliseconds(20), slowRetry: .milliseconds(40), slowAfter: .seconds(60))
    private let slow = RemoteController.Timing(debounce: .milliseconds(10), retry: .seconds(60), slowRetry: .seconds(60), slowAfter: .seconds(120))

    private func harness(_ fakes: RemoteNetworkFakes, address: String, timing: RemoteController.Timing) async -> RemoteServerHarness {
        let h = RemoteServerHarness(fakes: fakes, timing: timing)
        h.api.settings.update { $0.remote.enabled = true; $0.remote.port = RemoteServerHarness.freePort(); $0.remote.address = address }
        await h.controller.settled()
        return h
    }

    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func tailscaleUp(_ fakes: RemoteNetworkFakes, ip: String, name: String) {
        fakes.interfaces = [.init(name: "en0", ip: "192.168.1.20"), .init(name: "utun4", ip: ip)]
        fakes.tailscale = TailscaleStatus(magicDNS: host, ips: [ip])
        fakes.owned = [ip, "192.168.1.20"]
    }

    /// Whether the token answers on the secure listener at `[::1]`, the stand-in for the Tailscale address.
    private func tokenWorks(_ h: RemoteServerHarness, _ token: String) async throws -> Bool {
        let reply = try await h.secureRequest("GET", address: "[::1]", port: h.port, "/v1/suggestions", fingerprint: h.service.identity.fingerprint, token: token)
        return reply.status == 200
    }

    // S1 (launch): Tailscale is running when the app starts. No page, no trigger, and a retry far longer than the wait.
    func testTheListenerStartsOnTheTailscaleAddressAtLaunchWithNoPageOpened() async throws {
        let fakes = RemoteNetworkFakes()
        tailscaleUp(fakes, ip: ip, name: host)
        let h = await harness(fakes, address: host, timing: slow)
        await until("the server listens on the Tailscale address") { h.controller.server?.secureAddress == self.ip }
        XCTAssertEqual(h.controller.endpoint, .direct(bindIP: ip, host: host))
        XCTAssertFalse(h.controller.needsRetry)
        await h.stop()
    }

    // S2
    func testTheListenerStartsOnTheTailscaleAddressWhenTheNetworkTriggerFires() async throws {
        let fakes = RemoteNetworkFakes()
        let h = await harness(fakes, address: host, timing: slow)
        XCTAssertEqual(h.controller.endpoint, .waiting(host: host))
        XCTAssertNil(h.controller.server?.secureAddress, "loopback only while Tailscale is missing")
        let paired = try await h.pairDevice()
        let devices = h.service.devices

        tailscaleUp(fakes, ip: ip, name: host)
        h.controller.pageAppeared()
        fakes.fire()
        await until("the server listens on the Tailscale address") { h.controller.server?.secureAddress == self.ip }
        XCTAssertEqual(h.controller.endpoint, .direct(bindIP: ip, host: host))
        XCTAssertEqual(h.service.devices, devices, "no pairing again")
        let tokenWorks = try await tokenWorks(h, paired.token)
        XCTAssertTrue(tokenWorks, "the old token authenticates on the new listener")
        XCTAssertNotNil(h.controller.pairingLink)
        h.controller.pageDisappeared()
        await h.stop()
    }

    // S1, the timer path
    func testTheRetryAloneStartsTheListenerWhenNothingFires() async throws {
        let fakes = RemoteNetworkFakes()
        let h = await harness(fakes, address: host, timing: fast)
        XCTAssertNil(h.controller.server?.secureAddress)
        tailscaleUp(fakes, ip: ip, name: host)
        await until("the retry finds Tailscale") { h.controller.server?.secureAddress == self.ip }
        XCTAssertEqual(h.controller.endpoint, .direct(bindIP: ip, host: host))
        await until("the retry stops") { !h.controller.needsRetry }
        let reads = fakes.reads
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fakes.reads, reads, "no read once the listener matches")
        await h.stop()
    }

    // S2
    func testAFailedStartOnTheSavedAddressIsTriedAgainWhenTheAddressCanBeBound() async throws {
        let fakes = RemoteNetworkFakes(interfaces: [.init(name: "utun4", ip: ip)])
        let h = await harness(fakes, address: ip, timing: fast)
        guard case .failed = h.controller.status else { return XCTFail("the first start fails: \(h.controller.status)") }
        XCTAssertTrue(h.controller.needsRetry)
        fakes.owned = [ip]
        await until("the second start works") { h.controller.server?.secureAddress == self.ip }
        if case .listening = h.controller.status {} else { XCTFail("status is \(h.controller.status)") }
        await until("the retry stops") { !h.controller.needsRetry }
        await h.stop()
    }

    // S3
    func testAWakeMovesTheListenerToTheNewFirstLine() async throws {
        let fakes = RemoteNetworkFakes(interfaces: [.init(name: "en0", ip: "192.168.1.20")])
        fakes.owned = ["192.168.1.20", "192.168.1.30"]
        let h = await harness(fakes, address: "", timing: slow)
        XCTAssertEqual(h.controller.server?.secureAddress, "192.168.1.20")
        let paired = try await h.pairDevice()
        let devices = h.service.devices

        fakes.interfaces = [.init(name: "en0", ip: "192.168.1.30")]
        fakes.fire()
        await until("the listener moves") { h.controller.server?.secureAddress == "192.168.1.30" }
        XCTAssertEqual(h.service.devices, devices)
        let tokenWorks = try await tokenWorks(h, paired.token)
        XCTAssertTrue(tokenWorks)
        await h.stop()
    }

    // S3
    func testAChangedTailscaleAddressMovesAListenerSavedByName() async throws {
        let fakes = RemoteNetworkFakes()
        tailscaleUp(fakes, ip: ip, name: host)
        fakes.owned.insert("100.101.102.104")
        let h = await harness(fakes, address: host, timing: slow)
        await until("the listener starts") { h.controller.server?.secureAddress == self.ip }
        let paired = try await h.pairDevice()

        tailscaleUp(fakes, ip: "100.101.102.104", name: host)
        fakes.fire()
        await until("the listener moves") { h.controller.server?.secureAddress == "100.101.102.104" }
        XCTAssertEqual(h.controller.endpoint, .direct(bindIP: "100.101.102.104", host: host))
        let tokenWorks = try await tokenWorks(h, paired.token)
        XCTAssertTrue(tokenWorks)
        await h.stop()
    }

    // S4
    func testAWaitingNameHasNoPairingLinkAndAnOrangeLine() async throws {
        let fakes = RemoteNetworkFakes(interfaces: [.init(name: "en0", ip: "192.168.1.20")])
        let h = await harness(fakes, address: host, timing: slow)
        h.controller.pageAppeared()
        defer { h.controller.pageDisappeared() }
        XCTAssertNotNil(h.controller.pairing)
        XCTAssertNil(h.controller.pairingLink)
        let line = RemoteController.listeningLine(endpoint: h.controller.endpoint, port: 47380)
        XCTAssertTrue(line.waiting)
        XCTAssertEqual(line.text, "\(host) is not an address of this Mac yet. ironpet waits for Tailscale and listens on 127.0.0.1:47380 until then. To use your own front at this name, enter https://\(host).")
        await h.stop()
    }

    func testTheListeningLinesOfTheOtherEndpoints() {
        XCTAssertEqual(RemoteController.listeningLine(endpoint: .direct(bindIP: ip, host: host), port: 47380).text, "Listening on \(ip):47380 (HTTPS)")
        XCTAssertEqual(RemoteController.listeningLine(endpoint: .front(url: "https://tunnel.example.com"), port: 47380).text, "Listening on 127.0.0.1:47380")
        XCTAssertFalse(RemoteController.listeningLine(endpoint: .none, port: 47380).waiting)
    }

    // S5
    func testAFrontAddressNeverStartsTheRetry() async throws {
        for address in ["https://mac.example-tail.ts.net", "https://tunnel.example.com", "tunnel.example.com"] {
            let fakes = RemoteNetworkFakes()
            let h = await harness(fakes, address: address, timing: fast)
            guard case .front = h.controller.endpoint else { return XCTFail("\(address) is a front") }
            XCTAssertNil(h.controller.server?.secureAddress)
            XCTAssertFalse(h.controller.needsRetry)
            let reads = fakes.reads
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(fakes.reads, reads, "\(address): no timer reads Tailscale")
            await h.stop()
        }
    }

    func testTheRetryStopsWhenRemoteIsSwitchedOff() async throws {
        let fakes = RemoteNetworkFakes()
        let h = await harness(fakes, address: host, timing: fast)
        XCTAssertTrue(h.controller.needsRetry)
        h.api.settings.update { $0.remote.enabled = false }
        await h.controller.settled()
        XCTAssertFalse(h.controller.needsRetry)
        try await Task.sleep(for: .milliseconds(100))
        let reads = fakes.reads
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fakes.reads, reads)
    }

    func testManyTriggersMakeOneRead() async throws {
        let fakes = RemoteNetworkFakes()
        let h = await harness(fakes, address: "", timing: slow)
        await h.controller.settled()
        try await Task.sleep(for: .milliseconds(50))
        let before = fakes.reads
        for _ in 0..<10 { fakes.fire() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fakes.reads, before + 1)
        await h.stop()
    }
}
