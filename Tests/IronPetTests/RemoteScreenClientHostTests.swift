import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// `POST /v1/screen/captures` on a server that does not read its own screen (the Windows and Linux server): the core
/// `ClientCaptureService` is attached where the Mac server attaches `CaptureService`. Text and spans are made up.
@MainActor
final class RemoteScreenClientHostTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var service: ClientCaptureService!
    private var config = Config.ScreenCapture(enabled: true)
    private var far = ""
    private var farID = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]

    override func setUp() async throws {
        h = RemoteServerHarness()
        config = Config.ScreenCapture(enabled: true)
        let database = Database.open(path: nil, migrations: AppMigrations.all).database
        service = ClientCaptureService(store: CaptureStore(database: database), config: { [unowned self] in config })
        h.api.attach(capture: service)
        h.controller.server!.serveFront = true
        try await h.start()
        let paired = try await h.pairDevice(name: "Work laptop", extra: ["device_kind": "windows"], headers: network)
        far = paired.token
        farID = paired.deviceID
    }

    override func tearDown() async throws { await h.stop() }

    private func iso(_ offset: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(offset)) }

    private func capture(_ lines: [String], app: String = "com.example.notes", title: String = "Budget") -> [String: Any] {
        ["at": iso(0), "app_id": app, "app_name": "Notes", "title": title, "trigger": "idle", "lines": lines, "input_lines": [String]()]
    }

    private func span(_ id: String, from: TimeInterval = -600, to: TimeInterval = -60, app: String = "com.example.notes") -> [String: Any] {
        ["id": id, "start": iso(from), "end": iso(to), "app_id": app, "app_name": "Notes", "title": "Budget"]
    }

    private func post(captures: [[String: Any]]? = nil, spans: [[String: Any]]? = nil, token: String? = nil) async throws -> RemoteReply {
        var body: [String: Any] = [:]
        if let captures { body["captures"] = captures }
        if let spans { body["spans"] = spans }
        return try await h.request("POST", "/v1/screen/captures", token: token ?? far, body: body, headers: network)
    }

    // S1
    func testAWindowsOrLinuxHostStoresTheTextAndTheSearchNamesTheComputer() async throws {
        let reply = try await post(captures: [capture(["Hotel Aurora 184 EUR per night"])])
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        XCTAssertEqual(reply.json["stored"] as? Int, 1)
        XCTAssertEqual(reply.json["spans_stored"] as? Int, 0)
        XCTAssertNil(reply.json["enabled"])
        let search = try await h.request("GET", "/v1/screen/search?q=Aurora", token: far, headers: network)
        XCTAssertEqual(search.status, 200)
        let hit = try XCTUnwrap((search.json["hits"] as? [[String: Any]])?.first)
        XCTAssertEqual(hit["device"] as? String, "Work laptop")
        XCTAssertEqual(hit["app"] as? String ?? hit["app_name"] as? String, "Notes")
        XCTAssertNotNil(hit["time"] ?? hit["at"])
        guard case .success(let mcp) = try XCTUnwrap(h.api.screen).callTool("screen_search", ["query": "Aurora"]) else { return XCTFail("screen_search failed") }
        XCTAssertTrue(String(decoding: try JSONSerialization.data(withJSONObject: mcp), as: UTF8.self).contains("Aurora"))
    }

    // S2
    func testWithCaptureOffTheAnswerSaysSoAndNothingIsStored() async throws {
        config.enabled = false
        let reply = try await post(captures: [capture(["Hotel Aurora"])], spans: [span("s1")])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["enabled"] as? Bool, false)
        XCTAssertEqual(reply.json["stored"] as? Int, 0)
        XCTAssertEqual(reply.json["skipped"] as? Int, 1)
        XCTAssertEqual(reply.json["spans_stored"] as? Int, 0)
        XCTAssertEqual(service.store.captureCount, 0)
        XCTAssertTrue(service.ledger.spans(since: .distantPast, until: Date()).isEmpty)
        let status = try await h.request("GET", "/v1/screen/status", token: far, headers: network)
        XCTAssertEqual(status.json["running"] as? Bool, false)
        config.enabled = true
        let on = try await h.request("GET", "/v1/screen/status", token: far, headers: network)
        XCTAssertEqual(on.json["running"] as? Bool, true)
    }

    // S3
    func testTheServerSkipsWhatItsDenyListsRefuseForCapturesAndSpans() async throws {
        config.excludedApps = ["com.example.secretchat"]
        let reply = try await post(captures: [capture(["made-up chat"], app: "com.example.secretchat"), capture(["made-up vault"], app: "com.1password.1password"),
                                              capture(["Visible marmalade line"])],
                                   spans: [span("a", app: "com.example.secretchat"), span("b", app: "com.1password.1password"), span("c")])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["stored"] as? Int, 1)
        XCTAssertEqual(reply.json["skipped"] as? Int, 2)
        XCTAssertEqual(reply.json["spans_stored"] as? Int, 1)
        XCTAssertEqual(service.store.search("made-up").count, 0)
    }

    // S5 and S7
    func testSpansAreStoredUnderTheDeviceIdAndTheNameOfTheRecord() async throws {
        let first = try await post(spans: [span("s1", from: -600, to: -300)])
        XCTAssertEqual(first.status, 200, String(decoding: first.data, as: UTF8.self))
        XCTAssertEqual(first.json["spans_stored"] as? Int, 1)
        let again = try await post(spans: [span("s1", from: -600, to: -120)])
        XCTAssertEqual(again.json["spans_stored"] as? Int, 1)
        let rows = service.ledger.spans(since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertEqual(rows.count, 1, "the same id with a later end rewrites its row")
        XCTAssertEqual(rows.first?.id, "\(farID):s1")
        XCTAssertEqual(rows.first?.device, "Work laptop")
        XCTAssertEqual(rows.first?.seconds ?? 0, 480, accuracy: 1)

        let other = try await h.pairDevice(name: "Home PC", extra: ["device_kind": "windows"], headers: network)
        let reply = try await post(spans: [span("s1", from: -900, to: -700)], token: other.token)
        XCTAssertEqual(reply.json["spans_stored"] as? Int, 1)
        let both = service.ledger.spans(since: Date().addingTimeInterval(-3600), until: Date())
        XCTAssertEqual(Set(both.map(\.id)), ["\(farID):s1", "\(other.deviceID):s1"], "two computers cannot overwrite each other's spans")
        XCTAssertEqual(Set(both.compactMap(\.device)), ["Work laptop", "Home PC"])
    }

    func testSpansWithTimesThatCannotBeAreDroppedOrClamped() async throws {
        let reply = try await post(spans: [span("future", from: 3600, to: 7200), span("backwards", from: -60, to: -300), span("old", from: -200_000, to: -190_000),
                                           span("long", from: -100_000, to: -60), span("late", from: -300, to: 30)])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["spans_stored"] as? Int, 2)
        let rows = service.ledger.spans(since: Date().addingTimeInterval(-200_000), until: Date().addingTimeInterval(7200))
        XCTAssertEqual(Set(rows.map(\.id)), ["\(farID):long", "\(farID):late"])
        XCTAssertTrue(rows.allSatisfy { $0.end <= Date().addingTimeInterval(1) && $0.start >= Date().addingTimeInterval(-86_401) })
    }

    func testABadSpanOrAnEmptyCallIsRefused() async throws {
        let noID = try await post(spans: [["start": iso(-60), "end": iso(0), "app_id": "a"]])
        XCTAssertEqual(noID.status, 400)
        let noTime = try await post(spans: [["id": "x", "start": "yesterday", "end": iso(0), "app_id": "a"]])
        XCTAssertEqual(noTime.status, 400)
        let tooMany = try await post(spans: (0...ScreenAPI.maxIngestSpans).map { span("s\($0)") })
        XCTAssertEqual(tooMany.status, 400)
        let empty = try await post(captures: [], spans: [])
        XCTAssertEqual(empty.status, 400)
        let nothing = try await post()
        XCTAssertEqual(nothing.status, 400)
    }

    func testAPhoneIsStillRefusedAndTheOldBodyStillWorks() async throws {
        let phone = try await h.pairDevice(name: "Test phone")
        let refused = try await h.request("POST", "/v1/screen/captures", token: phone.token, body: ["spans": [span("s1")]])
        XCTAssertEqual(refused.status, 403)
        XCTAssertTrue(service.ledger.spans(since: .distantPast, until: Date()).isEmpty)
        let old = try await post(captures: [capture(["Quarterly marmalade budget"])])
        XCTAssertEqual(old.status, 200)
        XCTAssertEqual(old.json["stored"] as? Int, 1)
    }
}
