import XCTest
@testable import IronPet
@testable import IronPetCore

/// A password sent through the real listener reaches the command and is in no access row.
@MainActor
final class DashboardSecureFieldRemoteTests: XCTestCase {
    private var h: RemoteServerHarness!

    override func setUp() async throws {
        h = RemoteServerHarness()
        try await h.start()
    }

    override func tearDown() async throws { await h.stop() }

    private final class Stdin: @unchecked Sendable {
        private let lock = NSLock()
        private var data: [Data] = []
        var all: [Data] { lock.lock(); defer { lock.unlock() }; return data }
        func add(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    }

    private static func submit(in value: Any) -> String? {
        if let object = value as? [String: Any] {
            if object["type"] as? String == "securefield", let id = object["submit"] as? String { return id }
            for child in object.values { if let found = submit(in: child) { return found } }
        } else if let list = value as? [Any] {
            for child in list { if let found = submit(in: child) { return found } }
        }
        return nil
    }

    func testAPhoneSubmitReachesStdinAndLeavesNoRowWithThePassword() async throws {
        let seen = Stdin()
        h.api.dashboards.host = DashboardRuntime.Host(runWithInput: { _, _, _, data in seen.add(data); return CommandResult(code: 0) })
        let script = """
            export default { view() { return Column([SecureField({ onSubmit: (pw) => { ironpet.run("cat", [], { stdin: pw }); } })]); } };
            """
        let made = try h.api.dashboards.create(CreateDashboardRequest(title: "Vault", capabilities: DashboardCapabilities(run: ["cat"]), script: script))
        try? h.api.dashboards.store.approve(made.id)
        let paired = try await h.pairDevice()
        let view = try await h.request("GET", "/v1/dashboards/\(made.id)/view", token: paired.token)
        XCTAssertEqual(view.status, 200)
        let handler = try XCTUnwrap(Self.submit(in: view.json), "no securefield submit in the view")
        let secret = "hunter2-\(UUID().uuidString)-ü🙂"
        let click = try await h.request("POST", "/v1/dashboards/\(made.id)/click", token: paired.token, body: ["handler": handler, "secret": secret])
        XCTAssertEqual(click.status, 200, String(decoding: click.data, as: UTF8.self))
        XCTAssertEqual(seen.all, [Data(secret.utf8)])
        XCTAssertFalse(String(decoding: click.data, as: UTF8.self).contains(secret))
        let dump = try h.database.read { try $0.rows("SELECT * FROM remote_access_log") }.flatMap { $0 }.map { "\($0 ?? "")" }.joined(separator: "\n")
        XCTAssertTrue(dump.contains("/v1/dashboards/:id/click"))
        XCTAssertFalse(dump.contains(secret))
    }
}
