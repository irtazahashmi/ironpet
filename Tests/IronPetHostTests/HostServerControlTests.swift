import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// `GET /v1/server` and `POST /v1/server/quit` (S5), and the phone address rule (S6).
@MainActor
final class HostServerControlTests: XCTestCase {
    private var host: HostApp?
    private var quits = 0

    override func setUp() async throws {
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-control-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    private func start() async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Control host", autoAllowPairing: true))
        app.onQuit = { [unowned self] in quits += 1 }
        try await app.start()
        host = app
        return app
    }

    private func call(_ method: String, _ path: String, port: Int, token: String) async throws -> (status: Int, body: [String: Any]) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func pair(_ app: HostApp, kind: SyncPeerKind) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: "Control client \(kind.rawValue)", nodeID: nil, kind: kind, pollInterval: .milliseconds(50)).run()
    }

    func testTheDesktopAppOnThisComputerReadsTheServerAndAsksItToQuit() async throws {
        let app = try await start()
        let port = try XCTUnwrap(app.server.port)
        let device = try await pair(app, kind: .windows)
        let info = try await call("GET", "/v1/server", port: port, token: device.token)
        XCTAssertEqual(info.status, 200)
        XCTAssertEqual(info.body["pid"] as? Int, Int(ProcessInfo.processInfo.processIdentifier))
        XCTAssertEqual(info.body["schema"] as? Int, AppMigrations.latestVersion)
        XCTAssertNotNil(info.body["version"] as? String)
        XCTAssertNotNil(info.body["build"] as? String)
        let phone = try XCTUnwrap(info.body["phone"] as? [String: Any])
        XCTAssertNotNil(phone["enabled"] as? Bool)
        XCTAssertEqual(phone["port"] as? Int, ConfigStore.shared.config.remote.port)
        // The name and node id the phone matches the Bonjour announcement with.
        XCTAssertEqual(info.body["machineName"] as? String, app.settings.name ?? HostName.resolve(saved: ConfigStore.shared.config.remote.machineName))
        XCTAssertEqual(info.body["nodeId"] as? String, NodeIdentity.nodeID(in: app.database))
        XCTAssertFalse((info.body["nodeId"] as? String ?? "").isEmpty)

        let quit = try await call("POST", "/v1/server/quit", port: port, token: device.token)
        XCTAssertEqual(quit.status, 202)
        for _ in 0..<50 where quits == 0 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(quits, 1)
    }

    func testAnyOtherCallerGets403() async throws {
        let app = try await start()
        let port = try XCTUnwrap(app.server.port)
        let phone = try await pair(app, kind: .phone)
        let info = try await call("GET", "/v1/server", port: port, token: phone.token)
        XCTAssertEqual(info.status, 403)
        let quit = try await call("POST", "/v1/server/quit", port: port, token: phone.token)
        XCTAssertEqual(quit.status, 403)
        XCTAssertEqual(quits, 0)
        let none = try await call("GET", "/v1/server", port: port, token: "not-a-token")
        XCTAssertEqual(none.status, 401)
    }

    // MARK: S6 (the same cases as RemoteNetworkTests)

    #if !os(Windows)
    private let lan = [(name: "en0", ip: "192.168.1.20"), (name: "utun3", ip: "100.101.102.103")]

    private func phone(_ address: String, enabled: Bool = true) -> (Bool, String, Int) {
        let remote = Config.Remote(enabled: enabled, port: 47380, address: address)
        let result = HostPhone.describe(remote: remote, interfaces: lan)
        return (result["enabled"] as? Bool ?? false, result["address"] as? String ?? "?", result["port"] as? Int ?? 0)
    }

    func testAnEmptyAddressBindsTheFirstLineOfThePicker() async {
        // Tailscale addresses come first.
        XCTAssertTrue(phone("") == (true, "100.101.102.103", 47380))
    }

    func testATailscaleAddressAndAnIPv4AddressBindThemselves() {
        XCTAssertTrue(phone("100.101.102.103") == (true, "100.101.102.103", 47380))
        XCTAssertTrue(phone("192.168.1.20") == (true, "192.168.1.20", 47380))
        XCTAssertTrue(phone("10.0.0.7") == (true, "10.0.0.7", 47380), "an address the picker does not list still binds")
    }

    func testAFrontURLAndAnAddressOfNoUseAreNotEnabled() async {
        XCTAssertTrue(phone("https://mac.tail1234.ts.net") == (false, "", 47380))
        XCTAssertTrue(phone("0.0.0.0") == (false, "", 47380))
        XCTAssertTrue(phone("127.0.0.1") == (false, "", 47380))
    }

    func testATailscaleNameThatIsNotAnAddressYetIsNotEnabled() {
        XCTAssertTrue(phone("mac-test.example-tail.ts.net") == (false, "", 47380))
    }

    func testPhoneIsNotEnabledWhileRemoteIsOff() async {
        XCTAssertTrue(phone("192.168.1.20", enabled: false) == (false, "192.168.1.20", 47380))
        let none = HostPhone.describe(remote: Config.Remote(enabled: true), interfaces: [])
        XCTAssertEqual(none["enabled"] as? Bool, false)
    }
    #endif
}
