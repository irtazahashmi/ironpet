import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetMacServer
@testable import IronPetCore
@testable import IronPetServer

/// `POST /v1/screen/captures`: text a desktop app on another computer read on its own screen, over a real listener and a real store.
@MainActor
final class RemoteScreenIngestTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var captures: CaptureStore!
    private var far = ""
    private var phone = ""
    private var phoneID = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]

    override func setUp() async throws {
        h = RemoteServerHarness()
        captures = CaptureFixtures.store()
        h.api.attach(capture: CaptureService(store: captures, config: { Config().screenCapture }))
        h.controller.server!.serveFront = true
        try await h.start()
        far = try await h.pairDevice(name: "Studio PC", extra: ["device_kind": "windows"], headers: network).token
        let ph = try await h.pairDevice(name: "Test phone")
        phone = ph.token
        phoneID = ph.deviceID
    }

    override func tearDown() async throws { await h.stop() }

    private func capture(_ lines: [String], app: String = "com.example.notes", title: String = "Budget", url: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
        var item: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "app_id": app, "app_name": "Notes", "title": title,
                                   "trigger": "idle", "lines": lines, "input_lines": [String]()]
        if let url { item["url"] = url }
        return item.merging(extra) { _, new in new }
    }

    private func post(_ items: [[String: Any]], token: String? = nil, headers: [String: String]? = nil) async throws -> RemoteReply {
        try await h.request("POST", "/v1/screen/captures", token: token ?? far, body: ["captures": items], headers: headers ?? network)
    }

    // S1
    func testASearchOnTheServerFindsTheTextAndNamesTheComputer() async throws {
        let reply = try await post([capture(["Quarterly marmalade budget"])])
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        XCTAssertEqual(reply.json["stored"] as? Int, 1)
        let search = try await h.request("GET", "/v1/screen/search?q=marmalade", token: far, headers: network)
        XCTAssertEqual(search.status, 200)
        let hits = try XCTUnwrap(search.json["hits"] as? [[String: Any]])
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?["device"] as? String, "Studio PC")
        let decoded = try WireJSON.makeDecoder().decode(RemoteScreenSearch.self, from: search.data)
        XCTAssertEqual(decoded.hits.first?.device, "Studio PC")
        let filtered = try await h.request("GET", "/v1/screen/search?q=marmalade&device=Other", token: far, headers: network)
        XCTAssertEqual((filtered.json["hits"] as? [Any])?.count, 0)
        let recent = try await h.request("GET", "/v1/screen/recent?device=Studio%20PC", token: far, headers: network)
        XCTAssertEqual((recent.json["captures"] as? [[String: Any]])?.first?["device"] as? String, "Studio PC")
    }

    func testTheNameComesFromTheServersRecordNotFromTheBody() async throws {
        let reply = try await post([capture(["Quarterly marmalade budget"], extra: ["device": "Somebody else", "device_name": "Somebody else"])])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(captures.search("marmalade").first?.device, "Studio PC")
    }

    func testAComputerNamedLikeTheServersOwnIsStillLabelledAsAnother() async throws {
        let odd = try await h.pairDevice(name: "This Computer", extra: ["device_kind": "windows"], headers: network).token
        let reply = try await h.request("POST", "/v1/screen/captures", token: odd, body: ["captures": [capture(["Quarterly marmalade budget"])]], headers: network)
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        XCTAssertEqual(captures.search("marmalade").first?.device, "Another computer")
        XCTAssertEqual(captures.search("marmalade", device: CaptureStore.thisComputer).count, 0)
    }

    // S2
    func testTheServerRefusesTheSameEntriesTheClientLeavesOut() async throws {
        let reply = try await post([
            capture(["made-up vault text"], app: "com.1password.1password", title: "Vault"),
            capture(["made-up private page"], app: "com.google.chrome", title: "Shopping - Incognito", url: "https://example.com"),
            capture(["made-up host text"], app: "com.apple.safari", title: "Vault", url: "https://my.bitwarden.com/vault"),
            capture(["made-up local file"], app: "com.apple.safari", title: "Notes", url: "file:///tmp/a.txt"),
            capture(["Visible marmalade line"]),
        ])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["stored"] as? Int, 1)
        XCTAssertEqual(reply.json["skipped"] as? Int, 4)
        XCTAssertEqual(captures.search("made-up").count, 0)
        XCTAssertEqual(captures.search("marmalade").count, 1)
    }

    // S8
    func testAPhoneIsRefused() async throws {
        let reply = try await post([capture(["Quarterly marmalade budget"])], token: phone, headers: [:])
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(captures.search("marmalade").count, 0)
        // Not even with the Screen text scope a phone may post, only read.
        XCTAssertTrue(h.service.setScreenAccess(phoneID, granted: true))
        let again = try await post([capture(["Quarterly marmalade budget"])], token: phone, headers: [:])
        XCTAssertEqual(again.status, 403)
        let nobody = try await h.request("POST", "/v1/screen/captures", token: nil, body: ["captures": [capture(["x"])]])
        XCTAssertEqual(nobody.status, 401)
    }

    func testABadBatchIsRefused() async throws {
        let empty = try await post([])
        XCTAssertEqual(empty.status, 400)
        let tooMany = try await post(Array(repeating: capture(["line"]), count: ScreenAPI.maxIngestCaptures + 1))
        XCTAssertEqual(tooMany.status, 400)
        let noApp = try await post([["lines": ["x"], "trigger": "idle"]])
        XCTAssertEqual(noApp.status, 400)
        let badTrigger = try await post([capture(["x"], extra: ["trigger": "whenever"])])
        XCTAssertEqual(badTrigger.status, 400)
    }

    func testTheHourlyCountOfBatchesIsBounded() async throws {
        for _ in 0..<RemoteService.screenIngestPerHour { XCTAssertEqual(h.service.authorizeScreenIngest(try XCTUnwrap(h.service.store.devices().first { $0.name == "Studio PC" })), .allowed) }
        let limited = try await post([capture(["Quarterly marmalade budget"])])
        XCTAssertEqual(limited.status, 429)
        // The reads of the Screen page count apart.
        let read = try await h.request("GET", "/v1/screen/status", token: far, headers: network)
        XCTAssertEqual(read.status, 200)
    }
}
