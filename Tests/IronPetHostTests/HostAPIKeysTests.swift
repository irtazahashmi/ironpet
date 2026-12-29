import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// The host builds the list of saved API keys over its own secret store, moves a key an earlier host saved into it, and hands it to every
/// feature that reads a key.
@MainActor
final class HostAPIKeysTests: XCTestCase {
    private var host: HostApp?
    private var savedConfig: Config?
    private var savedRegistry: AgentRegistry?

    override func setUp() async throws {
        savedConfig = ConfigStore.shared.config
        savedRegistry = AgentRegistry.live
        ConfigStore.shared.update { $0.apiKeys = Config.APIKeyList() }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        // The host sets the process-wide registry. In one test process it would reach the tests that run after this class.
        AgentRegistry.live = savedRegistry
        if let savedConfig { ConfigStore.shared.update { $0 = savedConfig } }
    }

    private func wait(seconds: Double = 30, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 25_000_000) }
    }

    private func pair(_ app: HostApp) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: "Keys client \(UUID().uuidString.prefix(8))", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
    }

    // S6
    func testAVoiceKeyAnEarlierHostSavedIsStillFoundAndListedForVoice() async throws {
        let store = InMemorySecretStore()
        try store.set(Data("sk-earlier-host".utf8), service: VoiceKey.service, account: VoiceKey.account)
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Keys host", autoAllowPairing: true), secrets: store)
        host = app
        // Before the move finishes, the feature falls back to the earlier item, so voice never loses its key.
        XCTAssertEqual(VoiceKey(store: store, keys: app.apiKeys).load(), "sk-earlier-host")
        await wait { app.apiKeys.selectedTitle(for: .voice) != nil }
        XCTAssertEqual(app.apiKeys.selectedTitle(for: .voice), "Voice server")
        XCTAssertEqual(VoiceKey(store: store, keys: app.apiKeys).load(), "sk-earlier-host")
        XCTAssertNil(store.text(service: VoiceKey.service, account: VoiceKey.account), "the earlier item moved")
        XCTAssertTrue(app.api.apiKeys === app.apiKeys, "the routes read the same list")
        XCTAssertTrue(APIKeys.live === app.apiKeys)

        try await app.start()
        let device = try await pair(app)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(app.server.port))/v1/api-keys")))
        request.setValue("Bearer \(device.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("sk-earlier-host"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let keys = try XCTUnwrap(json["keys"] as? [[String: Any]])
        XCTAssertEqual(keys.map { $0["title"] as? String }, ["Voice server"])
        let voice = try XCTUnwrap((json["features"] as? [[String: Any]])?.first { $0["use"] as? String == "voice" })
        XCTAssertEqual(voice["selected"] as? String, keys.first?["id"] as? String)
    }

    func testAKeySavedThroughTheOlderRoutesGoesThroughTheList() async throws {
        let store = InMemorySecretStore()
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Keys host", autoAllowPairing: true), secrets: store)
        host = app
        await wait { true }
        XCTAssertTrue(BuiltinAgent.keys.registry === app.apiKeys)
        XCTAssertTrue(BuiltinAgent.keys.save("sk-ant-test", for: .anthropic))
        XCTAssertEqual(app.apiKeys.selectedTitle(for: .builtinAnthropic), "Anthropic (built-in agent)")
    }
}
