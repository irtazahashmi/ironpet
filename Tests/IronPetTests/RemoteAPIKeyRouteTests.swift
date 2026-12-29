import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// The saved API keys over the desktop routes: a value goes in and is never answered, and every feature that picked a key uses what the
/// key holds now.
@MainActor
final class RemoteAPIKeyRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var secrets: InMemorySecretStore!
    private var keys: APIKeys!
    private var desktop = ""
    private var phone = ""
    private var composioRequests = 0
    private let secret = "sk-secret-value-123456"

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        secrets = InMemorySecretStore()
        keys = APIKeys(secrets: secrets, config: config)
        h.api.apiKeys = keys
        h.controller.server!.secrets = secrets
        h.controller.server!.composio = ComposioAPI(store: ComposioCredentialStore(store: secrets, keys: keys), transport: { [unowned self] _ in
            await MainActor.run { composioRequests += 1 }
            return (Data("{}".utf8), 200)
        })
        try await h.start()
        // The controller reconciles the server with `remote` on every config change, so the saved list must not stop it.
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String? = nil, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token ?? desktop, body: body)
    }

    private func text(_ reply: RemoteReply) -> String { String(decoding: reply.data, as: UTF8.self) }

    private func rows(_ reply: RemoteReply) -> [[String: Any]] { reply.json["keys"] as? [[String: Any]] ?? [] }

    private func feature(_ reply: RemoteReply, _ use: String) -> [String: Any]? {
        (reply.json["features"] as? [[String: Any]])?.first { $0["use"] as? String == use }
    }

    @discardableResult
    private func add(_ title: String, _ value: String? = nil, use: String? = nil) async throws -> String {
        var body: [String: Any] = ["title": title, "value": value ?? secret]
        if let use { body["use"] = use }
        let reply = try await call("POST", "/v1/api-keys", body)
        XCTAssertEqual(reply.status, 200, text(reply))
        return try XCTUnwrap(rows(reply).first { $0["title"] as? String == title }?["id"] as? String)
    }

    func testEveryRouteRefusesAPhoneAndTouchesNothing() async throws {
        for (method, path) in [("GET", "/v1/api-keys"), ("POST", "/v1/api-keys"), ("PATCH", "/v1/api-keys/x"), ("PUT", "/v1/api-keys/x/value"),
                               ("DELETE", "/v1/api-keys/x"), ("PUT", "/v1/api-keys/selected/voice")] {
            let reply = try await call(method, path, as: phone, ["GET", "DELETE"].contains(method) ? nil : ["title": "t", "value": "v", "id": NSNull()])
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        }
        XCTAssertTrue(keys.keys.isEmpty)
    }

    func testAServerWithNoSecretStoreAnswers503() async throws {
        h.controller.server!.secrets = nil
        for (method, path) in [("GET", "/v1/api-keys"), ("POST", "/v1/api-keys"), ("DELETE", "/v1/api-keys/x")] {
            let reply = try await call(method, path, method == "POST" ? ["title": "t", "value": "v"] : nil)
            XCTAssertEqual(reply.status, 503, "\(method) \(path)")
        }
    }

    // S2
    func testASavedKeyIsListedByTitleAndItsValueIsInNoAnswer() async throws {
        let empty = try await call("GET", "/v1/api-keys")
        XCTAssertEqual(empty.status, 200)
        XCTAssertTrue(rows(empty).isEmpty)
        XCTAssertEqual((empty.json["features"] as? [[String: Any]])?.count, APIKeyUse.allCases.count)
        var bodies = [text(empty)]
        let added = try await call("POST", "/v1/api-keys", ["title": "OpenAI work", "value": secret])
        bodies.append(text(added))
        let id = try XCTUnwrap(rows(added).first?["id"] as? String)
        XCTAssertEqual(rows(added).first?["title"] as? String, "OpenAI work")
        XCTAssertEqual((rows(added).first?["used_by"] as? [Any])?.count, 0)
        bodies.append(text(try await call("GET", "/v1/api-keys")))
        bodies.append(text(try await call("PATCH", "/v1/api-keys/\(id)", ["title": "OpenAI personal"])))
        bodies.append(text(try await call("GET", "/v1/settings")))
        for body in bodies { XCTAssertFalse(body.contains(secret), "a response holds the value") }
        XCTAssertEqual(secrets.text(service: "ironpet.api-keys", account: id), secret, "the value is in the secret store")
        let saved = String(decoding: try JSONEncoder().encode(config.config.apiKeys), as: UTF8.self)
        XCTAssertFalse(saved.contains(secret), "config.json holds no value")
    }

    func testABadTitleOrValueIsRefusedWithoutTheValueInTheMessage() async throws {
        try await add("One")
        for body: [String: Any] in [["title": "  ", "value": secret], ["title": "Two", "value": "   "], ["title": "one", "value": secret],
                                     ["title": String(repeating: "t", count: 101), "value": secret], ["title": "Two", "value": String(repeating: "v", count: 4097)],
                                     ["title": "Two", "value": secret, "use": "nope"], ["title": 3, "value": secret], ["title": "Two"]] {
            let reply = try await call("POST", "/v1/api-keys", body)
            XCTAssertEqual(reply.status, 400, "\(body.keys.sorted())")
            XCTAssertFalse(text(reply).contains(secret))
        }
        XCTAssertEqual(keys.keys.count, 1)
    }

    func testRenameAnUnknownKeyAnswers404AndADuplicateTitle400() async throws {
        let id = try await add("One")
        try await add("Two", "other-secret")
        let renamed = try await call("PATCH", "/v1/api-keys/\(id)", ["title": "Uno"])
        XCTAssertEqual(rows(renamed).first { $0["id"] as? String == id }?["title"] as? String, "Uno")
        let same = try await call("PATCH", "/v1/api-keys/\(id)", ["title": "two"])
        XCTAssertEqual(same.status, 400)
        let unknown = try await call("PATCH", "/v1/api-keys/nope", ["title": "Three"])
        XCTAssertEqual(unknown.status, 404)
        let value = try await call("PUT", "/v1/api-keys/nope/value", ["value": "x"])
        XCTAssertEqual(value.status, 404)
        let gone = try await call("DELETE", "/v1/api-keys/nope")
        XCTAssertEqual(gone.status, 404)
    }

    // S3
    func testPickingAKeyForVoiceMakesVoiceUseItAndTheRowNamesTheFeature() async throws {
        let id = try await add("Voice work")
        let before = try await call("GET", "/v1/api-keys")
        XCTAssertEqual(feature(before, "voice")?["choices"] as? [String], [id])
        XCTAssertTrue(feature(before, "voice")?["selected"] is NSNull)
        let picked = try await call("PUT", "/v1/api-keys/selected/voice", ["id": id])
        XCTAssertEqual(picked.status, 200)
        XCTAssertEqual(feature(picked, "voice")?["selected"] as? String, id)
        let used = try XCTUnwrap(rows(picked).first?["used_by"] as? [[String: String]])
        XCTAssertEqual(used, [["use": "voice", "name": "Voice transcription and spoken replies"]])
        XCTAssertEqual(VoiceKey(store: secrets, keys: keys).load(), secret)
        let settings = try await call("GET", "/v1/settings")
        XCTAssertEqual((settings.json["voice"] as? [String: Any])?["key_set"] as? Bool, true)
        let none = try await call("PUT", "/v1/api-keys/selected/voice", ["id": NSNull()])
        XCTAssertTrue(feature(none, "voice")?["selected"] is NSNull)
        XCTAssertNil(VoiceKey(store: secrets, keys: keys).load())
    }

    func testASelectionNeedsAKnownFeatureAndAKeyItMayPick() async throws {
        let id = try await add("One")
        let unknownUse = try await call("PUT", "/v1/api-keys/selected/nope", ["id": id])
        XCTAssertEqual(unknownUse.status, 400)
        let unknownKey = try await call("PUT", "/v1/api-keys/selected/voice", ["id": "nope"])
        XCTAssertEqual(unknownKey.status, 400)
        let missing = try await call("PUT", "/v1/api-keys/selected/voice", [:])
        XCTAssertEqual(missing.status, 400)
        // A key Telegram uses is private to Telegram: no other feature may pick it.
        let telegram = try await add("Bot", "123:abc", use: "telegram")
        let other = try await call("PUT", "/v1/api-keys/selected/voice", ["id": telegram])
        XCTAssertEqual(other.status, 400)
        let list = try await call("GET", "/v1/api-keys")
        XCTAssertEqual(feature(list, "voice")?["choices"] as? [String], [id])
        XCTAssertEqual(Set(feature(list, "telegram")?["choices"] as? [String] ?? []), [id, telegram])
        // A key another feature uses is no choice for Telegram.
        _ = try await call("PUT", "/v1/api-keys/selected/voice", ["id": id])
        let shared = try await call("PUT", "/v1/api-keys/selected/telegram", ["id": id])
        XCTAssertEqual(shared.status, 400)
    }

    // S4
    func testRemovingAKeyClearsEveryFeatureThatUsedItAndNamesThem() async throws {
        let id = try await add("Shared", use: "voice")
        _ = try await call("PUT", "/v1/api-keys/selected/composio", ["id": id])
        let removed = try await call("DELETE", "/v1/api-keys/\(id)")
        XCTAssertEqual(removed.status, 200)
        XCTAssertEqual(Set(removed.json["affected"] as? [String] ?? []), ["Voice transcription and spoken replies", "Composio"])
        XCTAssertTrue(rows(removed).isEmpty)
        XCTAssertTrue(feature(removed, "voice")?["selected"] is NSNull)
        XCTAssertTrue(feature(removed, "composio")?["selected"] is NSNull)
        XCTAssertNil(keys.selectedID(for: .voice))
        XCTAssertNil(secrets.text(service: "ironpet.api-keys", account: id), "the value is gone from the store")
        XCTAssertNil(VoiceKey(store: secrets, keys: keys).load())
    }

    // S5
    func testReplacingAValueSwitchesEveryFeatureThatUsesTheKeyAndComposioReloads() async throws {
        let id = try await add("Shared", "ck_old_value", use: "voice")
        _ = try await call("PUT", "/v1/api-keys/selected/composio", ["id": id])
        XCTAssertEqual(keys.value(for: .composio), "ck_old_value")
        var reloaded = 0
        keys.didChange = { reloaded += 1 }
        let replaced = try await call("PUT", "/v1/api-keys/\(id)/value", ["value": "  ck_new_value  "])
        XCTAssertEqual(replaced.status, 200)
        XCTAssertFalse(text(replaced).contains("ck_new_value"))
        XCTAssertEqual(keys.value(for: .voice), "ck_new_value")
        XCTAssertEqual(keys.value(for: .composio), "ck_new_value")
        XCTAssertEqual(ComposioCredentialStore(store: secrets, keys: keys).load()?.secret, "ck_new_value")
        XCTAssertEqual(reloaded, 1, "the owner that caches a value is told")
        let blank = try await call("PUT", "/v1/api-keys/\(id)/value", ["value": " "])
        XCTAssertEqual(blank.status, 400)
        XCTAssertEqual(keys.value(for: .voice), "ck_new_value")
    }

    /// The trap of this change: the older save routes call `saveOnMain`, which does nothing off the main thread.
    func testTheOlderSaveRoutesStillSaveThroughTheList() async throws {
        let voice = try await call("PUT", "/v1/settings/voice-key", ["key": "sk-voice-old-route"])
        XCTAssertEqual(voice.json["key_set"] as? Bool, true)
        let list = try await call("GET", "/v1/api-keys")
        XCTAssertEqual(rows(list).first?["title"] as? String, "Voice server")
        XCTAssertEqual(keys.value(for: .voice), "sk-voice-old-route")
        let cleared = try await call("PUT", "/v1/settings/voice-key", ["key": ""])
        XCTAssertEqual(cleared.json["key_set"] as? Bool, false)
        XCTAssertTrue(keys.keys.isEmpty)
    }
}
