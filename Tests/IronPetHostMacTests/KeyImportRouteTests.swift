import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit

/// S5: both import routes answer 403 to a caller that is not the desktop app on this computer.
@MainActor
final class KeyImportRouteTests: XCTestCase {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-mac-\(UUID().uuidString)")
        // `Paths.root` reads this once. An isolated root also keeps the host off the login keychain.
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1) }
        return root
    }()

    private struct FakeImporter: KeyImporting {
        func expectedPrompts() -> Int { 2 }
        func run() -> KeyImportReport { KeyImportReport(imported: ["ironpet.api-keys/openai"], refused: [], legacyPrompts: 1) }
    }

    private var host: HostApp?

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
    }

    private func call(_ app: HostApp, _ token: String?, _ method: String, _ path: String) async throws -> (status: Int, json: [String: Any]) {
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func start() async throws -> HostApp {
        _ = Self.root
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Route host", autoAllowPairing: true))
        try await app.start()
        app.server.keyImporter = FakeImporter()
        host = app
        return app
    }

    func testOnlyTheDesktopAppOnThisComputerMayAskForTheImport() async throws {
        let app = try await start()
        let phone = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "A phone", nodeID: nil, kind: .phone, pollInterval: .milliseconds(50)).run()
        let desktop = try await PairingFlow(link: try XCTUnwrap(app.pairingLink()), deviceName: "The desktop app", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()

        for method in ["GET", "POST"] {
            let refused = try await call(app, phone.token, method, "/v1/server/import-keys")
            XCTAssertEqual(refused.status, 403, "\(method) from a phone")
            let anonymous = try await call(app, nil, method, "/v1/server/import-keys")
            XCTAssertEqual(anonymous.status, 401, "\(method) with no token")
        }
        let expected = try await call(app, desktop.token, "GET", "/v1/server/import-keys")
        XCTAssertEqual(expected.status, 200)
        XCTAssertEqual(expected.json["expected_prompts"] as? Int, 2)
        let done = try await call(app, desktop.token, "POST", "/v1/server/import-keys")
        XCTAssertEqual(done.status, 200)
        XCTAssertEqual(done.json["imported"] as? [String], ["ironpet.api-keys/openai"])
        XCTAssertEqual(done.json["legacy_prompts"] as? Int, 1)
    }
}
