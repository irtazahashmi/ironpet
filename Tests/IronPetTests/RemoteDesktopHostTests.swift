import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// The routes only the desktop app on this machine writes: prompts, writing rules, the settings of the Mac's pages and the path of
/// `automations.json`. A phone reads some of them and writes none.
@MainActor
final class RemoteDesktopHostTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var desktop = ""
    private var phone = ""

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        try await h.start()
        // The controller closes a listener the settings do not ask for, and every settings change makes it look. Ask for this one.
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testAPhoneCannotWriteAPrompt() async throws {
        let phoneWrite = try await call("PUT", "/v1/prompts/chat-preamble", as: phone, ["text": "x"])
        XCTAssertEqual(phoneWrite.status, 403)
        XCTAssertEqual((phoneWrite.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        let reset = try await call("POST", "/v1/prompts/chat-preamble/reset", as: phone)
        XCTAssertEqual(reset.status, 403)
    }

    func testThePromptsReadAndTheDesktopSavesAndResetsOne() async throws {
        let list = try await call("GET", "/v1/prompts", as: phone)
        XCTAssertEqual(list.status, 200)
        let prompts = try XCTUnwrap(list.json["prompts"] as? [[String: Any]])
        XCTAssertTrue(prompts.contains { $0["id"] as? String == "chat-preamble" })
        let saved = try await call("PUT", "/v1/prompts/memory-instructions", as: desktop, ["text": "Remember little."])
        XCTAssertEqual(saved.status, 200)
        XCTAssertEqual(saved.json["state"] as? String, "edited")
        let empty = try await call("PUT", "/v1/prompts/memory-instructions", as: desktop, ["text": "   "])
        XCTAssertEqual(empty.status, 400)
        let reset = try await call("POST", "/v1/prompts/memory-instructions/reset", as: desktop)
        XCTAssertEqual(reset.json["state"] as? String, "standard")
        let missing = try await call("GET", "/v1/prompts/nope", as: phone)
        XCTAssertEqual(missing.status, 404)
    }

    func testWritingRulesAreAddedEditedSwitchedAndDeletedByTheDesktopOnly() async throws {
        let denied = try await call("POST", "/v1/writing-style", as: phone, ["text": "Be brief."])
        XCTAssertEqual(denied.status, 403)
        let added = try await call("POST", "/v1/writing-style", as: desktop, ["text": "Be brief.", "scope": "site:example.com"])
        XCTAssertEqual(added.status, 200)
        XCTAssertEqual(added.json["scope"] as? String, "site:example.com")
        let id = try XCTUnwrap(added.json["id"] as? String)
        let again = try await call("POST", "/v1/writing-style", as: desktop, ["text": "Be brief.", "scope": "site:example.com"])
        XCTAssertEqual(again.status, 409)
        let badScope = try await call("POST", "/v1/writing-style", as: desktop, ["text": "x", "scope": "everywhere"])
        XCTAssertEqual(badScope.status, 400)
        let edited = try await call("PATCH", "/v1/writing-style/\(id)", as: desktop, ["text": "Be very brief.", "enabled": false])
        XCTAssertEqual(edited.json["text"] as? String, "Be very brief.")
        XCTAssertEqual(edited.json["enabled"] as? Bool, false)
        let listed = try await call("GET", "/v1/writing-style", as: phone)
        XCTAssertEqual((listed.json["rules"] as? [[String: Any]])?.count, 1)
        let phoneDelete = try await call("DELETE", "/v1/writing-style/\(id)", as: phone)
        XCTAssertEqual(phoneDelete.status, 403)
        let deleted = try await call("DELETE", "/v1/writing-style/\(id)", as: desktop)
        XCTAssertEqual(deleted.status, 200)
        let unknown = try await call("DELETE", "/v1/writing-style/\(id)", as: desktop)
        XCTAssertEqual(unknown.status, 404)
    }

    func testTheJournalReadsEmptyWithoutAStoreAndRejectsABadDay() async throws {
        let days = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(days.status, 200)
        XCTAssertEqual((days.json["days"] as? [Any])?.count, 0)
        let bad = try await call("GET", "/v1/journal/yesterday", as: phone)
        XCTAssertEqual(bad.status, 400)
        let missing = try await call("GET", "/v1/journal/2026-12-01", as: phone)
        XCTAssertEqual(missing.status, 404)
    }

    func testTheJournalListsDaysWithoutTextAndOpensOneWithIt() async throws {
        let store = JournalStore(database: h.database)
        store.save(JournalEntry(day: "2026-12-12", body: "- Fixed the login test", finalized: true, updated: Date(timeIntervalSince1970: 1_800_000_000),
                                screenRecorded: false, topApps: [JournalApp(bundleId: "com.apple.Terminal", name: "Terminal")]))
        store.save(JournalEntry(day: "2026-12-13", body: "- Wrote the report", finalized: false, updated: Date(), screenRecorded: true))
        h.api.attach(journal: JournalAPI(store: store))
        let days = try await call("GET", "/v1/journal/days", as: desktop)
        let list = try XCTUnwrap(days.json["days"] as? [[String: Any]])
        XCTAssertEqual(list.map { $0["day"] as? String }, ["2026-12-13", "2026-12-12"])
        XCTAssertNil(list[0]["body"])
        XCTAssertEqual((list[1]["top_apps"] as? [[String: Any]])?.first?["name"] as? String, "Terminal")
        let day = try await call("GET", "/v1/journal/2026-12-12", as: desktop)
        XCTAssertEqual(day.json["body"] as? String, "- Fixed the login test")
        XCTAssertEqual(day.json["finalized"] as? Bool, true)
    }

    func testOnlyTheDesktopLearnsWhereAutomationsJsonIs() async throws {
        let denied = try await call("GET", "/v1/automations/file", as: phone)
        XCTAssertEqual(denied.status, 403)
        let found = try await call("GET", "/v1/automations/file", as: desktop)
        XCTAssertEqual(found.status, 200)
        XCTAssertTrue((found.json["path"] as? String)?.hasSuffix("automations.json") == true)
        XCTAssertTrue((found.json["path"] as? String)?.hasPrefix("/") == true)
    }

    private func patch(_ object: [String: Any], as token: String) async throws -> RemoteReply {
        try await call("PATCH", "/v1/settings", as: token, object)
    }

    func testThePhoneKeepsItsShortListOfSettings() async throws {
        let reply = try await patch(["memory": ["reflect": true]], as: phone)
        XCTAssertEqual(reply.status, 403)
        let read = try await call("GET", "/v1/settings", as: phone)
        XCTAssertNil(read.json["memory"])
    }

    func testTheDesktopSetsTheKeysOfTheMacsPagesAndSeesThem() async throws {
        let ok = try await patch(["memory": ["digestMinutes": 60, "reflect": true], "tasks": ["inboxScanMinutes": 30], "voice": ["provider": "onDevice"]], as: desktop)
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual((ok.json["memory"] as? [String: Any])?["digestMinutes"] as? Int, 60)
        let read = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((read.json["tasks"] as? [String: Any])?["inboxScanMinutes"] as? Int, 30)
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["provider"] as? String, "onDevice")
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["key_set"] as? Bool, false)
    }

    func testABadValueOrKeyChangesNothing() async throws {
        let before = h.api.settings.config
        for bad: [String: Any] in [
            ["memory": ["digestMinutes": 5]],
            ["tasks": ["inboxScan": "yes"]],
            ["journal": ["retentionDays": 1.5]],
            ["voice": ["baseUrl": "file:///etc/passwd"]],
            ["voice": ["provider": "cloud"]],
            ["memory": ["reflect": true, "digestMinutes": 99_999]],
        ] {
            let reply = try await patch(bad, as: desktop)
            XCTAssertEqual(reply.status, 400, "\(bad)")
        }
        for forbidden: [String: Any] in [["remote": ["port": 2000]], ["integrations": ["trackAgents": false]], ["telegram": ["enabled": true]]] {
            let reply = try await patch(forbidden, as: desktop)
            XCTAssertEqual(reply.status, 403, "\(forbidden)")
        }
        XCTAssertEqual(h.api.settings.config, before)
    }

    func testNoSettingsAnswerCarriesASecret() async throws {
        let text = String(decoding: try await call("GET", "/v1/settings", as: desktop).data, as: UTF8.self).lowercased()
        for word in ["apikey", "api_key", "token", "password", "secret"] { XCTAssertFalse(text.contains(word), word) }
    }
}
