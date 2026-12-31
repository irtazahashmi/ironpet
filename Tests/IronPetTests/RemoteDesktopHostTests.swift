import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer
import HTTPTypes
import NIOCore

/// The routes only the desktop app on this machine writes: prompts, writing rules, the settings of the Mac's pages and the path of
/// `automations.json`. A phone reads some of them and writes none.
@MainActor
final class RemoteDesktopHostTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var usageStore: UsageStore!
    private var desktop = ""
    private var phone = ""
    private var desktopID = ""
    private var phoneID = ""

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        usageStore = UsageStore(database: APITestSupport.memoryDatabase())
        h = RemoteServerHarness(config: config, usage: usageStore)
        h.controller.server!.serveFront = true
        try await h.start()
        // The controller closes a listener the settings do not ask for, and every settings change makes it look. Ask for this one.
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        let pc = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"])
        desktop = pc.token
        desktopID = pc.deviceID
        let ph = try await h.pairDevice(name: "Phone")
        phone = ph.token
        phoneID = ph.deviceID
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil, headers: [String: String] = [:]) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body, headers: headers)
    }

    /// #1377 S2: `GET /v1/settings/job-host` names a recorded host this Mac no longer knows in `stale_host`, lists only named computers,
    /// and leaves the field out when the host is known.
    func testJobHostStateCarriesStaleHostAndNoUnknownNode() async throws {
        let database = APITestSupport.memoryDatabase()
        let api = APITestSupport.makeAPI(database: database)
        api.attach(jobHost: database, thisName: { "This Mac" })
        let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: true)
        let fresh = try host.jobHostState()
        XCTAssertNil(fresh["stale_host"])
        let gone = "node_0000000000000fff"
        try database.write { try JobHost.record($0, node: gone) }
        let old = FieldVersion(wallMs: Int64(Date().addingTimeInterval(-2 * 3600).timeIntervalSince1970 * 1000), counter: 0, node: gone)
        try database.write { try $0.execute("UPDATE sync_versions SET version = ? WHERE record_type = ? AND record_id = ?", [old.description, SyncLog.setting, JobHost.recordID]) }
        let state = try host.jobHostState()
        XCTAssertEqual(state["stale_host"] as? String, gone)
        let choices = try XCTUnwrap(state["choices"] as? [[String: Any]])
        XCTAssertFalse(choices.contains { $0["node"] as? String == gone })
        XCTAssertTrue(choices.allSatisfy { !(($0["name"] as? String) ?? "").hasPrefix("node_") })
        XCTAssertEqual(choices.filter { $0["host"] as? Bool == true }.count, 1)
    }

    func testUsageCarriesTheTurnLengthTheTokenSplitTheBucketsAndTheUncostedCount() async throws {
        usageStore.record(UsageEvent(at: Date(), feature: .chat, model: "claude-opus", duration: 20, inputTokens: 4000, outputTokens: 600, cost: 0.9))
        usageStore.record(UsageEvent(at: Date(), feature: .automations, model: "claude-sonnet", duration: 40, inputTokens: 8000, outputTokens: 1200))
        let week = try await call("GET", "/v1/usage?range=7d", as: desktop)
        XCTAssertEqual(week.status, 200)
        let rows = try XCTUnwrap(week.json["rows"] as? [[String: Any]])
        let chat = try XCTUnwrap(rows.first { $0["feature"] as? String == "chat" })
        XCTAssertEqual(chat["seconds"] as? Double, 20)
        XCTAssertEqual(chat["input_tokens"] as? Int, 4000)
        XCTAssertEqual(chat["output_tokens"] as? Int, 600)
        XCTAssertNil(chat["cache_read_tokens"])
        XCTAssertEqual(week.json["uncosted_events"] as? Int, 1)
        XCTAssertEqual(week.json["hourly"] as? Bool, false)
        let days = try XCTUnwrap(week.json["buckets"] as? [[String: Any]])
        XCTAssertEqual(days.count, 7)
        let today = try XCTUnwrap(days.last)
        XCTAssertEqual((today["requests"] as? [String: Int])?["chat"], 1)
        XCTAssertEqual((today["cost"] as? [String: Double])?["chat"], 0.9)
        let hours = try await call("GET", "/v1/usage?range=1d&hourly=true", as: desktop)
        XCTAssertEqual(hours.json["hourly"] as? Bool, true)
        XCTAssertEqual((try XCTUnwrap(hours.json["buckets"] as? [[String: Any]])).count, 24)
    }

    func testAPhoneGetsDesktopOnlyOnTheSessionSettingsAndTheDesktopCanSetWhereOpenGoes() async throws {
        for method in ["GET", "PUT"] {
            let reply = try await call(method, "/v1/settings/sessions", as: phone, method == "PUT" ? ["open_in": "dev.zed.Zed"] : nil)
            XCTAssertEqual(reply.status, 403)
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        }
        XCTAssertNotEqual(config.config.openIn, "dev.zed.Zed")
        let put = try await call("PUT", "/v1/settings/sessions", as: desktop, ["open_in": "dev.zed.Zed"])
        XCTAssertEqual(put.status, 200)
        XCTAssertEqual(put.json["open_in"] as? String, "dev.zed.Zed")
        XCTAssertEqual(config.config.openIn, "dev.zed.Zed")
        let bad = try await call("PUT", "/v1/settings/sessions", as: desktop, ["watch": ["id": "emacs", "on": true]])
        XCTAssertEqual(bad.status, 400)
    }

    func testAPhoneCannotWriteAPrompt() async throws {
        let phoneWrite = try await call("PUT", "/v1/prompts/chat-preamble", as: phone, ["text": "x"])
        XCTAssertEqual(phoneWrite.status, 403)
        XCTAssertEqual((phoneWrite.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        let reset = try await call("POST", "/v1/prompts/chat-preamble/reset", as: phone)
        XCTAssertEqual(reset.status, 403)
        let keep = try await call("POST", "/v1/prompts/chat-preamble/keep", as: phone)
        XCTAssertEqual(keep.status, 403)
        let patchRule = try await call("PATCH", "/v1/writing-style/any", as: phone, ["enabled": false])
        XCTAssertEqual(patchRule.status, 403)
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
        h.service.store.setScope(RemoteScope.screen, granted: true, device: phoneID)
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
        h.service.store.setScope(RemoteScope.screen, granted: true, device: desktopID)
        let days = try await call("GET", "/v1/journal/days", as: desktop)
        let list = try XCTUnwrap(days.json["days"] as? [[String: Any]])
        XCTAssertEqual(list.map { $0["day"] as? String }, ["2026-12-13", "2026-12-12"])
        XCTAssertNil(list[0]["body"])
        XCTAssertEqual(list[0]["preview"] as? [String], ["Wrote the report"])
        XCTAssertEqual(list[0]["more"] as? Int, 0)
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

    func testTheJournalServesTheIconOfAnAppItNamesAndNothingElse() async throws {
        let store = JournalStore(database: h.database)
        store.save(JournalEntry(day: "2026-12-12", body: "- Fixed", finalized: true, updated: Date(), screenRecorded: false,
                                topApps: [JournalApp(bundleId: "com.apple.Terminal", name: "Terminal"), JournalApp(bundleId: "com.example.NoIcon", name: "NoIcon")]))
        h.api.attach(journal: JournalAPI(store: store))
        h.service.store.setScope(RemoteScope.screen, granted: true, device: desktopID)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        h.api.appIcons = { $0 == "com.apple.Terminal" ? png : nil }
        let ok = try await call("GET", "/v1/journal/apps/icon?id=com.apple.Terminal", as: desktop)
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(ok.data, png)
        let none = try await call("GET", "/v1/journal/apps/icon?id=com.example.NoIcon", as: desktop)
        XCTAssertEqual(none.status, 404)
        let unnamed = try await call("GET", "/v1/journal/apps/icon?id=com.apple.Safari", as: desktop)
        XCTAssertEqual(unnamed.status, 404)
        let phoneWithout = try await call("GET", "/v1/journal/apps/icon?id=com.apple.Terminal", as: phone)
        XCTAssertEqual(phoneWithout.status, 403)
    }

    func testOnlyTheDesktopWritesAJournalDayAgain() async throws {
        h.api.attach(journal: JournalAPI(store: JournalStore(database: h.database)))
        let denied = try await call("POST", "/v1/journal/2026-12-12/regenerate", as: phone, [:])
        XCTAssertEqual(denied.status, 403)
        let bad = try await call("POST", "/v1/journal/yesterday/regenerate", as: desktop, [:])
        XCTAssertEqual(bad.status, 400)
        let ok = try await call("POST", "/v1/journal/2026-12-12/regenerate", as: desktop, [:])
        XCTAssertEqual(ok.status, 200)
        XCTAssertNotNil(ok.json["outcome"] as? String)
    }

    func testOnlyTheDesktopClearsTheAutomationLogs() async throws {
        for id in ["a", "b"] {
            _ = try h.api.automations.create(CreateAutomationRequest(definition: #"{"id":"\#(id)","name":"\#(id)","trigger":{"type":"interval","minutes":45},"action":{"type":"bubble","title":"t"}}"#))
            _ = try await h.api.automations.runNow(id)
        }
        func logged() -> [String] { h.api.automations.logs().map(\.automation) }
        let before = logged()
        XCTAssertFalse(before.isEmpty)
        let denied = try await call("DELETE", "/v1/automations/logs", as: phone)
        XCTAssertEqual(denied.status, 403)
        XCTAssertEqual(logged(), before)
        let one = try await call("DELETE", "/v1/automations/logs?id=a", as: desktop)
        XCTAssertEqual(one.status, 200)
        XCTAssertFalse(logged().contains("a"))
        XCTAssertTrue(logged().contains("b"))
        let all = try await call("DELETE", "/v1/automations/logs", as: desktop)
        XCTAssertEqual(all.status, 200)
        XCTAssertTrue(logged().isEmpty)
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
        let ok = try await patch(["memory": ["digestMinutes": 60, "reflect": true], "tasks": ["inboxScanMinutes": 30, "meetingSuggestionBubbles": false], "voice": ["provider": "onDevice"],
                                "meetings": ["ignoredMicApps": ["com.wispr.flow"]],
                                "nudges": ["mode": "quiet", "workHours": ["enabled": true, "start": "08:30", "weekdays": ["mon", "tue"]]]], as: desktop)
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual((ok.json["memory"] as? [String: Any])?["digestMinutes"] as? Int, 60)
        let read = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((read.json["tasks"] as? [String: Any])?["inboxScanMinutes"] as? Int, 30)
        XCTAssertEqual((read.json["tasks"] as? [String: Any])?["meetingSuggestionBubbles"] as? Bool, false)
        XCTAssertEqual((read.json["meetings"] as? [String: Any])?["ignoredMicApps"] as? [String], ["com.wispr.flow"])
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["provider"] as? String, "onDevice")
        let hours = (read.json["nudges"] as? [String: Any])?["workHours"] as? [String: Any]
        XCTAssertEqual(hours?["start"] as? String, "08:30")
        XCTAssertEqual(hours?["weekdays"] as? [String], ["mon", "tue"])
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["key_set"] as? Bool, false)
    }

    // MARK: Settings, Desktop agent (feat 1325)

    private struct NoTransport: DesktopModelTransport {
        func stream(_ request: DesktopHTTPRequest) async throws -> DesktopHTTPStream { throw CancellationError() }
        func warm(_ url: URL) async {}
    }

    func testTheDesktopAgentPageKeysAreAcceptedStoredPublishedAndUsedByTheNextTask() async throws {
        let ok = try await patch(["desktopControl": ["agentProvider": "openai", "agentModel": "made-up-model", "agentEffort": "medium", "agentEffortMax": "high",
                                                      "companion": "star", "elementList": false, "showStatusLabel": false, "showTaskTime": true,
                                                      "saveFramesFolder": "~/frames", "agentEndPauseSeconds": 2.0,
                                                      "taskLimit": ["enabled": true, "dollars": 2]]], as: desktop)
        XCTAssertEqual(ok.status, 200, "\(ok.json)")
        let stored = h.api.settings.config.desktopControl
        XCTAssertEqual(stored.agentProvider, .openai)
        XCTAssertEqual(stored.agentModel, "made-up-model")
        XCTAssertEqual(stored.agentEffort, .medium)
        XCTAssertEqual(stored.agentEffortMax, .high)
        XCTAssertEqual(stored.companion, .star)
        XCTAssertFalse(stored.elementList)
        XCTAssertFalse(stored.showStatusLabel)
        XCTAssertTrue(stored.showTaskTime)
        XCTAssertEqual(stored.saveFramesFolder, "~/frames")
        XCTAssertEqual(stored.taskLimit, DesktopTaskLimit(enabled: true, dollars: 2))
        // The runner reads this closure at each step, so the next task stops at 2.00.
        XCTAssertEqual(h.api.settings.config.desktopControl.taskLimit.amount, 2)

        let read = try await call("GET", "/v1/settings", as: desktop)
        let section = try XCTUnwrap(read.json["desktopControl"] as? [String: Any])
        XCTAssertEqual(section["agentProvider"] as? String, "openai")
        XCTAssertEqual(section["agentModel"] as? String, "made-up-model")
        XCTAssertEqual(section["agentEffort"] as? String, "medium")
        XCTAssertEqual(section["agentEndPauseSeconds"] as? Double, 2.0)
        XCTAssertEqual((section["taskLimit"] as? [String: Any])?["dollars"] as? Double, 2)
        XCTAssertEqual(section["showStatusLabel"] as? Bool, false)

        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        keys.save("sk-fake", for: .openai)
        let choice = DesktopProviders(keys: keys, transport: NoTransport(), codex: nil).resolve(stored)
        guard case .ready(let provider) = choice else { return XCTFail("expected a provider") }
        XCTAssertTrue(provider is OpenAIDesktopProvider)
        XCTAssertEqual(provider.name, "OpenAI made-up-model")
        XCTAssertEqual(min(stored.agentEffort, stored.agentEffortMax), .medium)
    }

    func testTheDesktopAgentPageRefusesAValueOutsideItsChoicesAndWritesNothing() async throws {
        let before = h.api.settings.config
        for bad: [String: Any] in [
            ["desktopControl": ["agentProvider": "gemini"]], ["desktopControl": ["agentModel": String(repeating: "x", count: 129)]],
            ["desktopControl": ["agentModel": NSNull()]], ["desktopControl": ["companion": "dragon"]],
            ["desktopControl": ["agentEffort": "extreme"]], ["desktopControl": ["agentEffortMax": 3]],
            ["desktopControl": ["taskLimit": ["dollars": 0]]], ["desktopControl": ["taskLimit": ["dollars": 1_000.5]]],
            ["desktopControl": ["taskLimit": ["enabled": "yes"]]], ["desktopControl": ["agentEndPauseSeconds": 0.1]],
            ["desktopControl": ["agentEndPauseSeconds": 6]], ["desktopControl": ["saveFramesFolder": String(repeating: "x", count: 1025)]],
            ["desktopControl": ["elementList": 1, "showTaskTime": true]],
            ["desktopControl": ["speakReplies": "yes"]], ["desktopControl": ["stopWords": "stop"]],
            ["desktopControl": ["waitWords": Array(repeating: "wait", count: 21)]],
        ] {
            let reply = try await patch(bad, as: desktop)
            XCTAssertEqual(reply.status, 400, "\(bad)")
        }
        for readOnly: [String: Any] in [["desktopControl": ["talkDuringTask": false]], ["desktopControl": ["flameHome": NSNull()]]] {
            let reply = try await patch(readOnly, as: desktop)
            XCTAssertEqual(reply.status, 403, "\(readOnly)")
        }
        let phoneReply = try await patch(["desktopControl": ["agentModel": "x"]], as: phone)
        XCTAssertEqual(phoneReply.status, 403)
        XCTAssertEqual(h.api.settings.config, before)
        let blank = try await patch(["desktopControl": ["agentModel": "", "saveFramesFolder": ""]], as: desktop)
        XCTAssertEqual(blank.status, 200, "an empty model name and folder are allowed")
    }

    func testAConfigTheMacAppWroteShowsItsDesktopAgentValuesInTheSettings() async throws {
        let json = #"""
        {"desktopControl": {"enabled": true, "agentProvider": "chatgpt", "agentModel": "gpt-x", "companion": "heart", "elementList": false,
          "showStatusLabel": false, "speakReplies": true, "showTaskTime": true, "saveFramesFolder": "/tmp/f",
          "stopWords": ["halt"], "waitWords": ["hold on"], "agentEffort": "high", "agentEffortMax": "high",
          "taskLimit": {"enabled": false, "dollars": 3.5}, "agentEndPauseSeconds": 2.5,
          "flameHome": {"displayID": "D1", "x": 0.25, "y": 0.5}}}
        """#
        // A config.json holds more than the desktop agent; this is the part the test is about.
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let control = try JSONDecoder().decode(Config.DesktopControl.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(file["desktopControl"])))
        h.api.settings.update { $0.desktopControl = control }
        let host = RemoteDesktopHost(api: h.api, desktop: true, sameMachine: true)
        let section = try XCTUnwrap(host.settingsSections(voiceKeySet: false)["desktopControl"] as? [String: Any])
        XCTAssertEqual(section["agentProvider"] as? String, "chatgpt")
        XCTAssertEqual(section["agentModel"] as? String, "gpt-x")
        XCTAssertEqual(section["companion"] as? String, "heart")
        XCTAssertEqual(section["elementList"] as? Bool, false)
        XCTAssertEqual(section["showStatusLabel"] as? Bool, false)
        XCTAssertEqual(section["speakReplies"] as? Bool, true)
        XCTAssertEqual(section["showTaskTime"] as? Bool, true)
        XCTAssertEqual(section["saveFramesFolder"] as? String, "/tmp/f")
        XCTAssertEqual(section["stopWords"] as? [String], ["halt"])
        XCTAssertEqual(section["waitWords"] as? [String], ["hold on"])
        XCTAssertEqual(section["agentEffort"] as? String, "high")
        XCTAssertEqual(section["agentEndPauseSeconds"] as? Double, 2.5)
        let limit = try XCTUnwrap(section["taskLimit"] as? [String: Any])
        XCTAssertEqual(limit["enabled"] as? Bool, false)
        XCTAssertEqual(limit["dollars"] as? Double, 3.5)
        XCTAssertEqual((section["flameHome"] as? [String: Any])?["displayId"] as? String, "D1")
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: ["desktopControl": section]))
    }

    func testTheDesktopSetsTheGeneralAutomationAndVoiceKeysAndFindsConfigJSON() async throws {
        let ok = try await patch(["chat": ["pasteAttachmentChars": 8000, "pasteAttachmentLines": 90], "speech": ["speed": 1.5],
                                "voice": ["removeFillerWords": false], "automations": ["autoFix": false, "autoApproveBubbles": false, "logRetentionDays": 30]],
                               as: desktop)
        XCTAssertEqual(ok.status, 200)
        let read = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((read.json["chat"] as? [String: Any])?["pasteAttachmentChars"] as? Int, 8000)
        XCTAssertEqual((read.json["chat"] as? [String: Any])?["pasteAttachmentLines"] as? Int, 90)
        XCTAssertNotNil((read.json["chat"] as? [String: Any])?["background"], "the phone's key stays beside the new ones")
        XCTAssertEqual((read.json["speech"] as? [String: Any])?["speed"] as? Double, 1.5)
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["removeFillerWords"] as? Bool, false)
        let automations = read.json["automations"] as? [String: Any]
        XCTAssertEqual(automations?["autoFix"] as? Bool, false)
        XCTAssertEqual(automations?["logRetentionDays"] as? Int, 30)
        XCTAssertEqual(h.api.settings.config.chat.pasteAttachmentLines, 90)
        let denied = try await call("GET", "/v1/settings/file", as: phone)
        XCTAssertEqual(denied.status, 403)
        let file = try await call("GET", "/v1/settings/file", as: desktop)
        XCTAssertEqual(file.status, 200)
        XCTAssertEqual(file.json["path"] as? String, Config.file.path)
    }

    func testWeeklyReviewKeysAndProjectRules() async throws {
        let ok = try await call("PATCH", "/v1/settings", as: desktop, ["review": ["enabled": false, "weekday": 2, "hour": 9, "minute": 30]])
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(h.api.settings.config.review.weekday, 2)
        XCTAssertEqual((ok.json["review"] as? [String: Any])?["hour"] as? Int, 9)
        let bad = try await call("PATCH", "/v1/settings", as: desktop, ["review": ["weekday": 8]])
        XCTAssertEqual(bad.status, 400)
        let rules = try await call("PUT", "/v1/settings/project-rules", as: desktop,
                                   ["rules": [["pattern": "github.com/acme/*", "project": "Acme"], ["pattern": "GitHub.com/acme/*", "project": "Dup"], ["pattern": " ", "project": "x"]]])
        XCTAssertEqual(rules.status, 200)
        XCTAssertEqual((rules.json["rules"] as? [[String: String]])?.count, 1)
        let wrong = try await call("PUT", "/v1/settings/project-rules", as: desktop, ["rules": "nope"])
        XCTAssertEqual(wrong.status, 400)
        let phoneTry = try await call("PUT", "/v1/settings/project-rules", as: phone, ["rules": []])
        XCTAssertEqual(phoneTry.status, 403)
        let got = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual(((got.json["review"] as? [String: Any])?["projectRules"] as? [[String: String]])?.first?["project"], "Acme")
    }

    func testTheDesktopReadsTheShortcutsTheUserChanged() async throws {
        let before = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((before.json["shortcuts"] as? [String: String])?.isEmpty, true, "nothing changed, nothing listed")
        h.api.settings.update { $0.shortcuts["listening.cancelSpokenMessage"] = "ctrl+opt+g" }
        let after = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((after.json["shortcuts"] as? [String: String])?["listening.cancelSpokenMessage"], "ctrl+opt+g")
    }

    func testSpokenMessageKeysAreDesktopKeysWithTheirRanges() async throws {
        let ok = try await call("PATCH", "/v1/settings", as: desktop, ["voiceMode": ["silenceSeconds": 30, "endPauseSeconds": 2.5, "speakJobUpdates": false]])
        XCTAssertEqual(ok.status, 200)
        XCTAssertEqual(h.api.settings.config.voiceMode.silenceSeconds, 30)
        XCTAssertEqual(h.api.settings.config.voiceMode.endPauseSeconds, 2.5)
        XCTAssertFalse(h.api.settings.config.voiceMode.speakJobUpdates)
        let voiceMode = ok.json["voiceMode"] as? [String: Any]
        XCTAssertEqual(voiceMode?["silenceSeconds"] as? Int, 30)
        for bad in [["silenceSeconds": 4], ["silenceSeconds": 121], ["endPauseSeconds": 0.5], ["endPauseSeconds": 11.0]] as [[String: Any]] {
            let refused = try await call("PATCH", "/v1/settings", as: desktop, ["voiceMode": bad])
            XCTAssertEqual(refused.status, 400, "\(bad)")
        }
        let wake = try await call("PATCH", "/v1/settings", as: desktop, ["voiceMode": ["wakeWord": true]])
        XCTAssertEqual(wake.status, 403, "Hey Ghost is not a desktop key until the desktop can hear it")
        let phone = try await call("PATCH", "/v1/settings", as: phone, ["voiceMode": ["silenceSeconds": 20]])
        XCTAssertEqual(phone.status, 403)
    }

    func testTheMachineNameIsAKeyAndClearsWithNull() async throws {
        let set = try await call("PATCH", "/v1/settings", as: desktop, ["remote": ["machineName": "Desk"]])
        XCTAssertEqual(set.status, 200)
        XCTAssertEqual((set.json["remote"] as? [String: Any])?["machineName"] as? String, "Desk")
        let cleared = try await call("PATCH", "/v1/settings", as: desktop, ["remote": ["machineName": NSNull()]])
        XCTAssertEqual(cleared.status, 200)
        XCTAssertEqual(h.api.settings.config.remote.machineName, "")
        let port = try await call("PATCH", "/v1/settings", as: desktop, ["remote": ["port": 2000]])
        XCTAssertEqual(port.status, 403)
    }

    func testTheReplyDraftAgentModelAndNamesAreKeysAndComeBackInTheAnswer() async throws {
        let set = try await call("PATCH", "/v1/settings", as: desktop,
                                 ["replyDraft": ["agent": "codex", "model": "default", "myNames": ["Sam", "Sam R."]]])
        XCTAssertEqual(set.status, 200)
        let section = try XCTUnwrap(set.json["replyDraft"] as? [String: Any])
        XCTAssertEqual(section["agent"] as? String, "codex")
        XCTAssertEqual(section["model"] as? String, "default")
        XCTAssertEqual(section["myNames"] as? [String], ["Sam", "Sam R."])
        XCTAssertEqual(h.api.settings.config.replyDraft.agent, "codex")
        let read = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((read.json["replyDraft"] as? [String: Any])?["myNames"] as? [String], ["Sam", "Sam R."])
        let cleared = try await call("PATCH", "/v1/settings", as: desktop, ["replyDraft": ["agent": NSNull(), "model": NSNull()]])
        XCTAssertEqual(cleared.status, 200)
        let after = try XCTUnwrap(cleared.json["replyDraft"] as? [String: Any])
        XCTAssertTrue(after["agent"] is NSNull)
        XCTAssertTrue(after["model"] is NSNull)
        XCTAssertNil(h.api.settings.config.replyDraft.agent)
    }

    func testAReplyDraftValueOfTheWrongTypeIsRefusedAndWritesNothing() async throws {
        for bad: [String: Any] in [["myNames": "Sam"], ["agent": 3], ["myNames": [1, 2]], ["model": ["x"]]] {
            let refused = try await call("PATCH", "/v1/settings", as: desktop, ["replyDraft": bad])
            XCTAssertEqual(refused.status, 400, "\(bad)")
        }
        XCTAssertEqual(h.api.settings.config.replyDraft, Config.ReplyDraft())
        let phone = try await call("PATCH", "/v1/settings", as: phone, ["replyDraft": ["agent": "codex"]])
        XCTAssertEqual(phone.status, 403)
    }

    func testThePairingRouteRevokeAndRevokeOthers() async throws {
        let denied = try await call("POST", "/v1/devices/pairing", as: phone)
        XCTAssertEqual(denied.status, 403)
        let made = try await call("POST", "/v1/devices/pairing", as: desktop)
        XCTAssertEqual(made.status, 200)
        let link = try XCTUnwrap(made.json["link"] as? String)
        XCTAssertTrue(link.hasPrefix("ironpet://pair?u=http://127.0.0.1:\(h.port)&c=") || link.hasPrefix("ironpet://pair?"), link)
        XCTAssertNotNil(made.json["expires"] as? String)

        let own = try await call("DELETE", "/v1/devices/\(desktopID)", as: desktop)
        XCTAssertEqual(own.status, 400, "the app does not cut off its own token")
        let notThere = try await call("DELETE", "/v1/devices/nope", as: desktop)
        XCTAssertEqual(notThere.status, 404)
        let unconfirmed = try await call("POST", "/v1/devices/revoke-others", as: desktop, [:])
        XCTAssertEqual(unconfirmed.status, 400)
        let others = try await call("POST", "/v1/devices/revoke-others", as: desktop, ["confirm": true])
        XCTAssertEqual(others.status, 200)
        XCTAssertEqual(others.json["revoked"] as? Int, 1)
        let list = try await call("GET", "/v1/devices", as: desktop)
        XCTAssertEqual((list.json["devices"] as? [[String: Any]])?.map { $0["id"] as? String }, [desktopID])
        XCTAssertNotNil((list.json["devices"] as? [[String: Any]])?.first?["created"])
        let gone = try await call("GET", "/v1/devices/me", as: phone)
        XCTAssertEqual(gone.status, 401)
    }

    func testMeetingSettingsRoutesKeepRecordingsSavesAndSpeakersAndVoicesAnswerFromTheRecorder() async throws {
        let state = try await call("GET", "/v1/settings/meetings", as: desktop)
        XCTAssertEqual(state.status, 200)
        XCTAssertEqual(state.json["recording_supported"] as? Bool, true)
        XCTAssertEqual((state.json["speakers"] as? [Any])?.count, 0)
        XCTAssertEqual((state.json["voices"] as? [Any])?.count, 0)
        XCTAssertEqual(state.json["keep_recordings"] as? String, "30")
        let options = try XCTUnwrap(state.json["keep_options"] as? [[String: String]])
        XCTAssertEqual(options.map { $0["id"] }, ["7", "30", "90", "forever"])
        XCTAssertEqual(options.last?["label"], "Forever")
        let phoneRead = try await call("GET", "/v1/settings/meetings", as: phone)
        XCTAssertEqual(phoneRead.status, 403)

        let noDatabase = try await call("PUT", "/v1/settings/meetings/keep-recordings", as: desktop, ["value": "7"])
        XCTAssertEqual(noDatabase.status, 503, "a host that logs no settings cannot keep the choice")
        h.api.meetings.settingsDatabase = h.database
        let saved = try await call("PUT", "/v1/settings/meetings/keep-recordings", as: desktop, ["value": "7"])
        XCTAssertEqual(saved.status, 200)
        XCTAssertEqual(saved.json["keep_recordings"] as? String, "7")
        let bad = try await call("PUT", "/v1/settings/meetings/keep-recordings", as: desktop, ["value": "365"])
        XCTAssertEqual(bad.status, 400)
        let phoneWrite = try await call("PUT", "/v1/settings/meetings/keep-recordings", as: phone, ["value": "90"])
        XCTAssertEqual(phoneWrite.status, 403)
        let again = try await call("GET", "/v1/settings/meetings", as: desktop)
        XCTAssertEqual(again.json["keep_recordings"] as? String, "7")

        let unknownSpeaker = try await call("POST", "/v1/settings/meetings/speakers/1", as: desktop, ["name": "Sam"])
        XCTAssertEqual(unknownSpeaker.status, 404)
        let notANumber = try await call("POST", "/v1/settings/meetings/speakers/x", as: desktop, ["name": "Sam"])
        XCTAssertEqual(notANumber.status, 400)
        let noClip = try await call("GET", "/v1/settings/meetings/speakers/1/clip", as: desktop)
        XCTAssertEqual(noClip.status, 404)
        let nothingToSummarise = try await call("POST", "/v1/settings/meetings/regenerate-summary", as: desktop, [:])
        XCTAssertEqual(nothingToSummarise.status, 409)
        let unknownVoice = try await call("PATCH", "/v1/settings/meetings/voices/v1", as: desktop, ["name": "Sam"])
        XCTAssertEqual(unknownVoice.status, 404)
        let forgetUnknown = try await call("DELETE", "/v1/settings/meetings/voices/v1", as: desktop)
        XCTAssertEqual(forgetUnknown.status, 404)
        let unconfirmed = try await call("POST", "/v1/settings/meetings/voices/forget-all", as: desktop, [:])
        XCTAssertEqual(unconfirmed.status, 400)
        let forgotten = try await call("POST", "/v1/settings/meetings/voices/forget-all", as: desktop, ["confirm": true])
        XCTAssertEqual(forgotten.status, 200)
        for (method, path, body) in [("POST", "/v1/settings/meetings/speakers/1", ["name": "Sam"] as [String: Any]),
                                     ("GET", "/v1/settings/meetings/speakers/1/clip", [:]),
                                     ("POST", "/v1/settings/meetings/regenerate-summary", [:]),
                                     ("PATCH", "/v1/settings/meetings/voices/v1", ["name": "Sam"]),
                                     ("DELETE", "/v1/settings/meetings/voices/v1", [:]),
                                     ("POST", "/v1/settings/meetings/voices/forget-all", ["confirm": true])] {
            let denied = try await call(method, path, as: phone, body.isEmpty ? nil : body)
            XCTAssertEqual(denied.status, 403, "\(method) \(path)")
        }
    }

    func testAHostThatCannotRecordSaysSoForSpeakersAndVoicesButStillKeepsTheRecordingsChoice() async throws {
        let api = APITestSupport.makeAPI(meeting: UnsupportedMeetingRecorder())
        api.meetings.settingsDatabase = h.database
        let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: true)
        let state = try host.meetingSettingsState()
        XCTAssertEqual(state["recording_supported"] as? Bool, false)
        XCTAssertEqual(try host.meetingKeepRecordings(["value": "forever"])["keep_recordings"] as? String, "forever")
        func refused(_ body: () throws -> [String: Any]) {
            XCTAssertThrowsError(try body()) { error in
                let failure = error as? RemoteFailure
                XCTAssertEqual(failure?.status, 503)
                XCTAssertTrue(failure?.message.contains("Meeting recording is not available on this host") ?? false)
            }
        }
        refused { try host.meetingSpeakerAnswer("1", ["name": "Sam"]) }
        refused { try host.meetingSpeakerClip("1") }
        refused { try host.meetingRegenerateSummary() }
        do {
            _ = try await host.meetingVoiceRename("v1", ["name": "Sam"])
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? RemoteFailure)?.status, 503)
        }
        refused { try host.meetingVoiceForget("v1") }
        refused { try host.meetingVoicesForgetAll(["confirm": true]) }
    }

    func testShortCodeJobHostAndMacPairingRoutes() async throws {
        let denied = try await call("POST", "/v1/devices/short-code", as: phone, ["code": "123456"])
        XCTAssertEqual(denied.status, 403)
        let wrong = try await call("POST", "/v1/devices/short-code", as: desktop, ["code": "123456"])
        XCTAssertEqual(wrong.status, 200)
        XCTAssertEqual(wrong.json["matched"] as? Bool, false)
        XCTAssertTrue((wrong.json["message"] as? String ?? "").contains("No phone is waiting"))
        let noText = try await call("POST", "/v1/devices/short-code", as: desktop, [:])
        XCTAssertEqual(noText.status, 400)

        let jobs = try await call("GET", "/v1/settings/job-host", as: desktop)
        XCTAssertEqual(jobs.status, 503, "the test host has no job host")
        XCTAssertTrue(((jobs.json["error"] as? [String: Any])?["message"] as? String ?? "").contains("is not available on this host"))
        let jobsPhone = try await call("PUT", "/v1/settings/job-host", as: phone, ["node": "n"])
        XCTAssertEqual(jobsPhone.status, 403)

        let noSync = try await call("POST", "/v1/devices/pair-mac", as: desktop, ["link": "ironpet://pair?u=https://10.0.0.2:1&c=x"])
        XCTAssertEqual(noSync.status, 503)
        let phonePair = try await call("POST", "/v1/devices/pair-mac", as: phone, ["link": "x"])
        XCTAssertEqual(phonePair.status, 403)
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
            ["nudges": ["mode": "loud"]],
            ["nudges": ["workHours": ["start": "25:00"]]],
            ["nudges": ["workHours": ["weekdays": ["mon", "mon"]]]],
            ["memory": ["digestMinutes": 1e30]],
            ["speech": ["speed": 3.0]],
            ["chat": ["pasteAttachmentChars": 5]],
            ["automations": ["logRetentionDays": 0]],
        ] {
            let reply = try await patch(bad, as: desktop)
            XCTAssertEqual(reply.status, 400, "\(bad)")
        }
        for forbidden: [String: Any] in [["pet": ["sprite": "../../etc/passwd"]], ["remote": ["port": 2000]], ["integrations": ["trackAgents": false]], ["telegram": ["allowedUsers": []]], ["memory": ["lastError": "x"]]] {
            let reply = try await patch(forbidden, as: desktop)
            XCTAssertEqual(reply.status, 403, "\(forbidden)")
        }
        XCTAssertEqual(h.api.settings.config, before)
    }

    func testTheMemorySectionCarriesTheReasonTheLastPassFailedAndNullWhenNone() async throws {
        let host = RemoteDesktopHost(api: h.api, desktop: true, sameMachine: true)
        h.api.attach(memory: { nil })
        let memory = try XCTUnwrap(h.api.memory)
        func lastError() -> Any? { (host.settingsSections(voiceKeySet: false)["memory"] as? [String: Any])?["lastError"] }
        XCTAssertTrue(lastError() is NSNull)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: host.settingsSections(voiceKeySet: false)), "a nil reason must write as JSON null")
        memory.lastPassError = { "agent missing" }
        XCTAssertEqual(lastError() as? String, "agent missing")
        memory.lastPassError = { nil }
        XCTAssertTrue(lastError() is NSNull)
    }

    func testNoSettingsAnswerCarriesASecret() async throws {
        let text = String(decoding: try await call("GET", "/v1/settings", as: desktop).data, as: UTF8.self).lowercased()
        for word in ["apikey", "api_key", "token", "password", "secret"] { XCTAssertFalse(text.contains(word), word) }
    }

    func testTheJournalNeedsTheScreenScopeButTheLocalDesktopHasItImplicitly() async throws {
        let owner = try await call("GET", "/v1/journal/days", as: desktop)
        XCTAssertEqual(owner.status, 200)
        // A desktop app that paired with a code holds Full control, which includes screen text, wherever it calls from. A device that lost it
        // is a stranger through a front.
        let forwarded = try await call("GET", "/v1/journal/days", as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"])
        XCTAssertEqual(forwarded.status, 200)
        h.service.setFullControlAccess(desktopID, granted: false)
        let withoutIt = try await call("GET", "/v1/journal/days", as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"])
        XCTAssertEqual(withoutIt.status, 403)
        h.service.setFullControlAccess(desktopID, granted: true)
        let one = try await call("GET", "/v1/journal/2026-12-12", as: phone)
        XCTAssertEqual(one.status, 403)
        h.service.store.setScope(RemoteScope.screen, granted: true, device: phoneID)
        let allowed = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(allowed.status, 200)
        h.service.store.setScope(RemoteScope.screen, granted: false, device: phoneID)
        let taken = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(taken.status, 403)
    }

    private func assertDesktopOnly(_ reply: RemoteReply, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(reply.status, 403, file: file, line: line)
        let code = (reply.json["error"] as? [String: Any])?["code"] as? String
        XCTAssertTrue(code == "desktop_only" || code == "mac_only", "\(String(describing: code))", file: file, line: line)
    }

    func testAWindowsDevicePairedThroughAFrontHasFullControlButIsNotTheDesktopOnThisComputer() async throws {
        let front = try await h.pairDevice(name: "Front PC", extra: ["device_kind": "windows"], headers: ["X-Forwarded-For": "100.64.0.9"])
        let saved = try await call("PUT", "/v1/prompts/memory-instructions", as: front.token, ["text": "x"])
        XCTAssertEqual(saved.status, 200)
        let me = try await call("GET", "/v1/devices/me", as: front.token)
        XCTAssertEqual(me.json["full_control"] as? Bool, true)
        XCTAssertEqual(me.json["same_machine"] as? Bool, false)
        // The routes that start something on this computer's own browser or keys stay with the desktop app on this computer.
        let pairing = try await call("POST", "/v1/devices/pairing", as: front.token)
        XCTAssertEqual(pairing.status, 403)
        XCTAssertEqual((pairing.json["error"] as? [String: Any])?["code"] as? String, "server_computer_only")
        // Without Full control its settings go the phone's way: a key only the desktop may set is refused, and a read has no desktop sections.
        h.service.setFullControlAccess(front.deviceID, granted: false)
        assertDesktopOnly(try await call("PUT", "/v1/prompts/memory-instructions", as: front.token, ["text": "x"]))
        assertDesktopOnly(try await call("POST", "/v1/memory/forget-all", as: front.token, ["confirm": true]))
        assertDesktopOnly(try await call("GET", "/v1/composio", as: front.token))
        assertDesktopOnly(try await call("POST", "/v1/chat/runtime", as: front.token, ["action": "decline"]))
        let patch = try await call("PATCH", "/v1/settings", as: front.token, ["journal": ["retentionDays": 3]])
        XCTAssertNotEqual(patch.status, 200)
        let read = try await call("GET", "/v1/settings", as: front.token)
        XCTAssertNil(read.json["memory"])
    }

    func testAForwardedRequestFromTheLocalDesktopKeepsFullControlButLosesTheSameComputerRoutes() async throws {
        let front = ["X-Forwarded-For": "100.64.0.9"]
        let forwarded = try await call("PUT", "/v1/prompts/memory-instructions", as: desktop, ["text": "x"], headers: front)
        XCTAssertEqual(forwarded.status, 200, "it holds Full control from its pairing")
        let pairing = try await call("POST", "/v1/devices/pairing", as: desktop, headers: front)
        XCTAssertEqual(pairing.status, 403)
        // Without Full control a forwarded request is a stranger's.
        h.service.setFullControlAccess(desktopID, granted: false)
        assertDesktopOnly(try await call("PUT", "/v1/prompts/memory-instructions", as: desktop, ["text": "x"], headers: front))
        assertDesktopOnly(try await call("POST", "/v1/chat/runtime", as: desktop, ["action": "decline"], headers: front))
        let read = try await call("GET", "/v1/settings", as: desktop, headers: ["Forwarded": "for=100.64.0.9"])
        XCTAssertNil(read.json["memory"])
        // The same device and calls without a forwarded origin work.
        let saved = try await call("PUT", "/v1/prompts/memory-instructions", as: desktop, ["text": "Remember little."])
        XCTAssertEqual(saved.status, 200)
        let direct = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertNotNil(direct.json["memory"])
    }

    func testAnyForwardingHeaderMakesARequestNonLocal() {
        for name in ["X-Forwarded-For", "x-forwarded-port", "Forwarded", "X-Real-IP", "Via", "CF-Connecting-IP", "True-Client-IP", "Tailscale-User-Login"] {
            var fields = HTTPFields()
            fields.append(HTTPField(name: HTTPField.Name(name)!, value: "100.64.0.9"))
            XCTAssertTrue(Router.forwarded(fields), name)
        }
        var plain = HTTPFields()
        plain.append(HTTPField(name: .userAgent, value: "ironpet-desktop"))
        plain.append(HTTPField(name: .authorization, value: "Bearer x"))
        XCTAssertFalse(Router.forwarded(plain))
    }


    // MARK: Dashboards hosted on another Mac (#1000)

    /// What a viewer's relayed calls reach, recorded.
    private final class RelayHost: DashboardHostClient, @unchecked Sendable { // safe: every access takes `lock`
        private let lock = NSLock()
        private var recorded: [String] = []
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
        private func record(_ call: String) { lock.lock(); recorded.append(call); lock.unlock() }
        static let summary = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", approval: "pending", pendingTokens: ["run:gh pr list"], decided: false)
        func dashboards() async throws -> [RemoteDashboard] { record("list"); return [Self.summary] }
        func dashboardView(id: String) async throws -> RemoteDashboardView {
            record("view \(id)"); return RemoteDashboardView(dashboard: Self.summary, root: DashboardNode(type: "text", text: "from the host"))
        }
        func dashboardClick(id: String, handler: String, value: String?, secret: String?) async throws -> RemoteDashboardClick { record("click \(id) \(handler)"); return RemoteDashboardClick() }
        func dashboardBack(id: String) async throws -> RemoteDashboardClick { record("back \(id)"); return RemoteDashboardClick() }
        func dashboardAnswer(id: String, confirm: String, yes: Bool) async throws -> Bool { record("answer \(id)"); return true }
        func closeDashboard(id: String) async throws { record("close \(id)") }
        func approveDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard { record("approve \(id)"); return Self.summary }
        func denyDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard { record("deny \(id)"); return Self.summary }
        func postDashboard(id: String, data: [String: Any]) async throws { record("post \(id)") }
    }

    private func hostedElsewhere() throws -> RelayHost {
        let host = RelayHost()
        let store = h.api.dashboards.store
        store.node = "node_00000000000000bb"
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", capabilities: DashboardCapabilities(run: ["gh pr list"]), host: "node_00000000000000aa"),
                         script: "export default { view() { return Text('x') } };")
        h.api.dashboards.hosting = DashboardHosting(node: { "node_00000000000000bb" }, name: { _ in "Mac A" }, client: { _ in host })
        return host
    }

    private func dashboardCalls(as token: String, headers: [String: String] = [:]) async throws -> [RemoteReply] {
        [try await call("GET", "/v1/dashboards/work/view", as: token, headers: headers),
         try await call("POST", "/v1/dashboards/work/click", as: token, ["handler": "h0"], headers: headers),
         try await call("POST", "/v1/dashboards/work/back", as: token, [:], headers: headers),
         try await call("POST", "/v1/dashboards/work/answer", as: token, ["confirm": "c1", "yes": true], headers: headers),
         try await call("POST", "/v1/dashboards/work/close", as: token, [:], headers: headers),
         try await call("POST", "/v1/dashboards/work/approve", as: token, ["tokens": ["run:gh pr list"]], headers: headers),
         try await call("POST", "/v1/dashboards/work/deny", as: token, ["tokens": ["run:gh pr list"]], headers: headers)]
    }

    func testTheLocalDesktopsDashboardRequestsRelayToTheHostingMac() async throws {
        let host = try hostedElsewhere()
        let replies = try await dashboardCalls(as: desktop)
        XCTAssertEqual(replies.first?.status, 200)
        XCTAssertNil(replies.first?.json["notice"])
        XCTAssertEqual(host.calls, ["view work", "click work h0", "back work", "answer work", "close work", "approve work", "deny work"])
    }

    func testAForwardedDashboardRequestOfADeviceWithoutFullControlIsNeverRelayed() async throws {
        let host = try hostedElsewhere()
        // A desktop app that paired with a code holds Full control and relays from anywhere. One without it is a stranger.
        h.service.setFullControlAccess(desktopID, granted: false)
        let view = try await call("GET", "/v1/dashboards/work/view", as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"])
        XCTAssertEqual(view.json["notice"] as? String, "Runs on Mac A, not reachable")
        _ = try await dashboardCalls(as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"])
        _ = try await dashboardCalls(as: phone, headers: ["Forwarded": "for=100.64.0.9"])
        XCTAssertEqual(host.calls, [], "nothing reaches Mac A")
        let front = try await viaFront("GET", "/v1/dashboards/work/view", token: desktop)
        XCTAssertEqual(front.json["notice"] as? String, "Runs on Mac A, not reachable", "the front listener counts as forwarded")
        _ = try await viaFront("POST", "/v1/dashboards/work/click", token: desktop, ["handler": "h0"])
        XCTAssertEqual(host.calls, [])
    }

    func testAPhoneOverLoopbackWithNoForwardedHeaderIsNotRelayed() async throws {
        let host = try hostedElsewhere()
        let view = try await call("GET", "/v1/dashboards/work/view", as: phone)
        XCTAssertEqual(view.json["notice"] as? String, "Runs on Mac A, not reachable")
        _ = try await dashboardCalls(as: phone)
        XCTAssertEqual(host.calls, [], "only the local desktop app relays, not a phone on the same machine")
    }

    func testARequestFromANonLoopbackAddressIsNeverRelayedWithoutFullControl() async throws {
        let host = try hostedElsewhere()
        h.service.setFullControlAccess(desktopID, granted: false)
        let router = try XCTUnwrap(h.controller.server).makeRouter()
        var fields = HTTPFields()
        fields.append(HTTPField(name: .authorization, value: "Bearer \(desktop)"))
        fields.append(HTTPField(name: .contentType, value: "application/json"))
        let get = await router.respond(Request(method: .get, target: "/v1/dashboards/work/view", headers: fields), fromLoopback: false)
        XCTAssertEqual(get.status.code, 200)
        let tap = Request(method: .post, target: "/v1/dashboards/work/click", headers: fields,
                          body: RequestBody(buffer: ByteBuffer(string: #"{"handler":"h0"}"#)))
        _ = await router.respond(tap, fromLoopback: false)
        XCTAssertEqual(host.calls, [], "the desktop's own token from another address reaches nothing on Mac A")
        // The same token from loopback does relay.
        _ = await router.respond(Request(method: .get, target: "/v1/dashboards/work/view", headers: fields), fromLoopback: true)
        XCTAssertEqual(host.calls, ["view work"])
    }

    /// A request on the listener the bundled TLS front connects to. Its connections always count as forwarded.
    private func viaFront(_ method: String, _ path: String, token: String? = nil, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        let port = try XCTUnwrap(h.controller.server!.frontPort, "the host has no front listener")
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await h.session.data(for: request)
        let http = response as! HTTPURLResponse
        return RemoteReply(status: http.statusCode, data: data, headers: [:])
    }

    func testAWindowsDevicePairedThroughTheFrontListenerHasFullControlButNeverPairedLocally() async throws {
        let code = h.service.newPairingCode().code
        let reply = try await viaFront("POST", "/v1/pair", ["code": code, "device_name": "Phone as PC", "device_kind": "windows"])
        XCTAssertEqual(reply.status, 202)
        let id = reply.json["pairing_id"] as! String, secret = reply.json["secret"] as! String
        // No Allow: the code was enough.
        let poll = try await h.request("GET", "/v1/pair/\(id)", headers: ["X-Pairing-Secret": secret])
        let token = try XCTUnwrap(poll.json["token"] as? String)
        let device = try XCTUnwrap(h.service.devices.first { $0.name == "Phone as PC" })
        XCTAssertFalse(device.localPairing)
        XCTAssertTrue(device.has(RemoteScope.desktop))
        // On the front listener and on the direct one it holds Full control, and the routes of this computer's own desktop stay closed.
        let viaFrontSave = try await viaFront("PUT", "/v1/prompts/memory-instructions", token: token, ["text": "x"])
        XCTAssertEqual(viaFrontSave.status, 200)
        let direct = try await call("PUT", "/v1/prompts/memory-instructions", as: token, ["text": "x"])
        XCTAssertEqual(direct.status, 200)
        let pairing = try await viaFront("POST", "/v1/devices/pairing", token: token)
        XCTAssertEqual(pairing.status, 403)
        // The local desktop's own token on the front listener: every connection there is forwarded, so only its Full control counts.
        let localSave = try await viaFront("PUT", "/v1/prompts/memory-instructions", token: desktop, ["text": "x"])
        XCTAssertEqual(localSave.status, 200)
        let localPairing = try await viaFront("POST", "/v1/devices/pairing", token: desktop)
        XCTAssertEqual(localPairing.status, 403)
    }

    func testTheDesktopTurnsScreenTextOnAndOffPerDevice() async throws {
        let list = try await call("GET", "/v1/devices", as: desktop)
        XCTAssertEqual(list.status, 200)
        let devices = try XCTUnwrap(list.json["devices"] as? [[String: Any]])
        let phoneRow = try XCTUnwrap(devices.first { $0["id"] as? String == phoneID })
        XCTAssertEqual(phoneRow["screen"] as? Bool, false)
        XCTAssertEqual(devices.first { $0["id"] as? String == desktopID }?["this_device"] as? Bool, true)
        XCTAssertNil(phoneRow["token"], "no secret in the list")
        let on = try await call("PUT", "/v1/devices/\(phoneID)/screen", as: desktop, ["enabled": true])
        XCTAssertEqual(on.status, 200)
        let read = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(read.status, 200)
        let off = try await call("PUT", "/v1/devices/\(phoneID)/screen", as: desktop, ["enabled": false])
        XCTAssertEqual(off.json["screen"] as? Bool, false)
        let readAgain = try await call("GET", "/v1/journal/days", as: phone)
        XCTAssertEqual(readAgain.status, 403)
        let bad = try await call("PUT", "/v1/devices/\(phoneID)/screen", as: desktop, ["enabled": "yes"])
        XCTAssertEqual(bad.status, 400)
        let unknown = try await call("PUT", "/v1/devices/nope/screen", as: desktop, ["enabled": true])
        XCTAssertEqual(unknown.status, 404)
    }

    func testOnlyADesktopAppListsDevicesAndChangesScreenText() async throws {
        assertDesktopOnly(try await call("GET", "/v1/devices", as: phone))
        assertDesktopOnly(try await call("PUT", "/v1/devices/\(phoneID)/screen", as: phone, ["enabled": true]))
        let forwarded = try await call("GET", "/v1/devices", as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"])
        XCTAssertEqual(forwarded.status, 200, "a desktop app that paired with a code holds Full control from anywhere")
        h.service.setFullControlAccess(desktopID, granted: false)
        assertDesktopOnly(try await call("GET", "/v1/devices", as: desktop, headers: ["X-Forwarded-For": "100.64.0.9"]))
        assertDesktopOnly(try await call("PUT", "/v1/devices/\(phoneID)/screen", as: desktop, ["enabled": true], headers: ["Forwarded": "for=1.2.3.4"]))
    }

    func testTheLoopbackTestAcceptsTheAddressesOfThisMachineOnly() {
        XCTAssertTrue(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "127.0.0.1", port: 1)))
        XCTAssertTrue(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "127.4.5.6", port: 1)))
        XCTAssertTrue(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "::1", port: 1)))
        XCTAssertTrue(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "::ffff:127.0.0.1", port: 1)))
        XCTAssertFalse(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "192.168.1.5", port: 1)))
        XCTAssertFalse(HTTPConnection.isLoopback(try? SocketAddress(ipAddress: "100.64.0.9", port: 1)))
        XCTAssertFalse(HTTPConnection.isLoopback(nil))
    }
}

/// The Composio and voice-key routes, over an in-memory secret store and a Composio that answers from a script.
@MainActor
final class RemoteComposioRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var secrets: InMemorySecretStore!
    private var desktop = ""
    private var phone = ""
    private var requests: [URLRequest] = []

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        secrets = InMemorySecretStore()
        h.api.apiKeys = APIKeys(secrets: secrets, config: config)
        h.controller.server!.secrets = secrets
        h.controller.server!.composio = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { [unowned self] request in
            await MainActor.run { requests.append(request) }
            return (Data("{}".utf8), 200)
        })
        try await h.start()
        // Saving a key writes the config, and the controller reconciles the server with `remote` on every write.
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testEveryComposioRouteRefusesOtherDevicesReadsIncluded() async throws {
        for (method, path) in [("GET", "/v1/composio"), ("PUT", "/v1/composio/key"), ("DELETE", "/v1/composio"), ("POST", "/v1/composio/sign-in"),
                               ("POST", "/v1/composio/apps/gmail/connect"), ("POST", "/v1/composio/apps/gmail/disconnect"),
                               ("GET", "/v1/composio/catalog"), ("GET", "/v1/composio/search?q=gmail"), ("PUT", "/v1/settings/voice-key")] {
            let reply = try await call(method, path, as: phone, ["PUT", "POST"].contains(method) ? ["key": "k"] : nil)
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
            XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only")
        }
        XCTAssertTrue(requests.isEmpty, "nothing reached Composio")
    }

    func testTheKeyIsStoredNeverAnsweredAndSignOutRemovesIt() async throws {
        let before = try await call("GET", "/v1/composio", as: desktop)
        XCTAssertEqual(before.json["state"] as? String, "signed_out")
        let saved = try await call("PUT", "/v1/composio/key", as: desktop, ["key": "ck_secret_value"])
        XCTAssertEqual(saved.status, 200)
        XCTAssertEqual(saved.json["state"] as? String, "signed_in")
        XCTAssertEqual(saved.json["uses_api_key"] as? Bool, true)
        XCTAssertFalse(String(decoding: saved.data, as: UTF8.self).contains("ck_secret_value"))
        XCTAssertNotNil(ComposioCredentialStore(store: secrets).load(), "the key is in the secret store")
        let out = try await call("DELETE", "/v1/composio", as: desktop)
        XCTAssertEqual(out.json["state"] as? String, "signed_out")
        XCTAssertNil(ComposioCredentialStore(store: secrets).load())
        let blank = try await call("PUT", "/v1/composio/key", as: desktop, ["key": "  "])
        XCTAssertEqual(blank.status, 400)
    }

    /// The listener of a sign-in the test controls: it answers the redirect address and then waits for the test to send the browser back.
    private final class StubRedirect: ComposioRedirectListener, @unchecked Sendable { // `waiting` is touched only under `lock`.
        private let lock = NSLock()
        private var back: URL?
        private var waiting: CheckedContinuation<URL, Error>?
        func start() async throws -> String { "http://127.0.0.1:5555/callback" }
        func result() async throws -> URL {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let back { lock.unlock(); continuation.resume(returning: back) } else { waiting = continuation; lock.unlock() }
            }
        }
        func send(_ url: URL) {
            lock.lock()
            back = url
            let continuation = waiting
            waiting = nil
            lock.unlock()
            continuation?.resume(returning: url)
        }
    }

    func testTheBrowserSignInAnswersTheComposioPageAndFinishesWhenTheBrowserIsSentBack() async throws {
        let noListener = try await call("POST", "/v1/composio/sign-in", as: desktop, [:])
        XCTAssertEqual(noListener.status, 503, "a host with no redirect listener cannot sign in with the browser")
        XCTAssertTrue(((noListener.json["error"] as? [String: Any])?["message"] as? String ?? "").contains("is not available on this host"))

        let redirect = StubRedirect()
        h.controller.server!.composioRedirect = { redirect }
        h.controller.server!.composio = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { request in
            func reply(_ object: [String: Any]) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), 200) }
            switch request.url?.path ?? "" {
            case "/.well-known/oauth-protected-resource": return reply(["authorization_servers": ["https://auth.composio.dev"]])
            case "/.well-known/oauth-authorization-server":
                return reply(["authorization_endpoint": "https://auth.composio.dev/authorize", "token_endpoint": "https://auth.composio.dev/token",
                              "registration_endpoint": "https://auth.composio.dev/register"])
            case "/register": return reply(["client_id": "client-1"])
            case "/token": return reply(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
            default: return reply([:])
            }
        })
        let started = try await call("POST", "/v1/composio/sign-in", as: desktop, [:])
        XCTAssertEqual(started.status, 200)
        let page = try XCTUnwrap(URL(string: started.json["url"] as? String ?? ""))
        XCTAssertEqual(page.host, "auth.composio.dev")
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = try XCTUnwrap(items.first { $0.name == "state" }?.value)
        XCTAssertEqual(items.first { $0.name == "redirect_uri" }?.value, "http://127.0.0.1:5555/callback")

        let waiting = try await call("GET", "/v1/composio", as: desktop)
        XCTAssertEqual(waiting.json["state"] as? String, "signing_in")
        let again = try await call("POST", "/v1/composio/sign-in", as: desktop, [:])
        XCTAssertEqual(again.status, 409)

        redirect.send(try XCTUnwrap(URL(string: "http://127.0.0.1:5555/callback?code=the-code&state=\(state)")))
        var signedIn = false
        for _ in 0..<100 where !signedIn {
            try await Task.sleep(nanoseconds: 50_000_000)
            signedIn = try await call("GET", "/v1/composio", as: desktop).json["state"] as? String == "signed_in"
        }
        XCTAssertTrue(signedIn)
        XCTAssertEqual(ComposioCredentialStore(store: secrets).load()?.secret, "access-1")
    }

    /// S2: an app that is not on the front page is found by `GET /v1/composio/search`, with its sign-in mark. No request reaches Composio.
    func testSearchFindsAnAppOutsideTheFrontPageAndTheCatalogueListsThePickedAppsByCategory() async throws {
        let found = try await call("GET", "/v1/composio/search?q=basecamp", as: desktop)
        XCTAssertEqual(found.status, 200)
        let apps = try XCTUnwrap(found.json["apps"] as? [[String: Any]])
        let basecamp = try XCTUnwrap(apps.first { $0["slug"] as? String == "basecamp" })
        XCTAssertNil(basecamp["category"] as? String, "not a picked app")
        XCTAssertNotNil(basecamp["sign_in"] as? String)
        let none = try await call("GET", "/v1/composio/search?q=", as: desktop)
        XCTAssertEqual((none.json["apps"] as? [[String: Any]])?.count, 0)
        let catalog = try await call("GET", "/v1/composio/catalog", as: desktop)
        let categories = try XCTUnwrap(catalog.json["categories"] as? [[String: Any]])
        XCTAssertEqual(categories.first?["name"] as? String, "Email and calendar")
        XCTAssertEqual(categories.flatMap { $0["apps"] as? [[String: Any]] ?? [] }.count, 41)
        XCTAssertEqual(catalog.json["total"] as? Int, ComposioCatalog.shared.entries.count)
        XCTAssertTrue(requests.isEmpty, "the catalogue is compiled in, so nothing reached Composio")
    }

    func testAnAppIsNamedBySlugOnly() async throws {
        let bad = try await call("POST", "/v1/composio/apps/..%2Fetc/connect", as: desktop)
        XCTAssertTrue([400, 404].contains(bad.status))
        let signedOut = try await call("POST", "/v1/composio/apps/gmail/connect", as: desktop)
        XCTAssertEqual(signedOut.status, 502)
    }

    func testTheVoiceKeyIsWriteOnlyAndTheSettingsSayWhetherOneIsSet() async throws {
        let none = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((none.json["voice"] as? [String: Any])?["key_set"] as? Bool, false)
        let set = try await call("PUT", "/v1/settings/voice-key", as: desktop, ["key": "sk-voice-secret"])
        XCTAssertEqual(set.json["key_set"] as? Bool, true)
        XCTAssertFalse(String(decoding: set.data, as: UTF8.self).contains("sk-voice-secret"))
        let read = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((read.json["voice"] as? [String: Any])?["key_set"] as? Bool, true)
        XCTAssertFalse(String(decoding: read.data, as: UTF8.self).contains("sk-voice-secret"))
        let cleared = try await call("PUT", "/v1/settings/voice-key", as: desktop, ["key": ""])
        XCTAssertEqual(cleared.json["key_set"] as? Bool, false)
    }

    func testTheFileSecretStoreRoundTripsAndKeepsTheValueOutOfTheFileName() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-secrets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileSecretStore(folder: folder)
        XCTAssertNil(try store.get(service: "s", account: "a"))
        try store.set(Data("value-1".utf8), service: "s", account: "a")
        XCTAssertEqual(try store.get(service: "s", account: "a"), Data("value-1".utf8))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names.count, 1)
        XCTAssertFalse(names[0].contains("value") || names[0].contains("/"))
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(names[0]).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        try store.delete(service: "s", account: "a")
        XCTAssertNil(try store.get(service: "s", account: "a"))
        XCTAssertNoThrow(try store.delete(service: "s", account: "a"))
    }

    func testASealedStoreKeepsThePlainValueOffTheDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-secrets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileSecretStore(folder: folder, seal: { Data($0.reversed()) }, open: { Data($0.reversed()) })
        try store.set(Data("abc".utf8), service: "s", account: "a")
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data("cba".utf8))
        XCTAssertEqual(try store.get(service: "s", account: "a"), Data("abc".utf8))
    }
}

/// A capture store with two captures, for the Screen list.
private final class TwoCaptures: CaptureControl, @unchecked Sendable { // Touched from one test at a time.
    @MainActor let model = CaptureStatusModel()
    func refreshModel() {}
    func pause(for seconds: TimeInterval) throws {}
    func pauseUntilTomorrow() throws {}
    func resume() throws {}
    func clearCaptures() throws {}
    func recentCaptures(limit: Int) -> [StoredCapture] {
        [StoredCapture(id: 2, at: Date(timeIntervalSince1970: 1_800_000_100), app: "com.tinyspeck.slackmacgap", appName: "Slack", window: "ana (DM) - Acme",
                       trigger: "focus", text: "Can you review PR 4649 before lunch?\nThe deploy waits for it."),
         StoredCapture(id: 1, at: Date(timeIntervalSince1970: 1_800_000_000), app: "com.apple.Safari", appName: "Safari", window: "", url: "https://example.com/x",
                       trigger: "focus", text: "Add screen capture")].prefix(limit).map { $0 }
    }
    func searchCaptures(_ query: String, app: String?, since: Date?, until: Date?, limit: Int) -> [CaptureHit] { [] }
    func captureText(_ id: Int64) -> String? { nil }
    func seenApps() -> [(bundleId: String, name: String, captures: Int)] { [("com.tinyspeck.slackmacgap", "Slack", 2), ("com.apple.Safari", "Safari", 1)] }
    func replyRuns() -> [StoredReplyRun] {
        [StoredReplyRun(id: 1, app: "com.tinyspeck.slackmacgap", appName: "Slack", title: "Ana (DM)", at: Date(timeIntervalSince1970: 1_800_000_100),
                        prompt: "Write the reply.", answer: "Sounds good.", draft: "Sounds good.", outcome: .written, detail: nil),
         StoredReplyRun(id: 2, app: "com.apple.mail", appName: "Mail", title: "", at: Date(timeIntervalSince1970: 1_800_000_000),
                        prompt: "Write the reply.", answer: nil, draft: nil, outcome: .error, detail: "the agent did not answer in time")]
    }
    func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> { .success("ok") }
}

/// Memory, journal, screen, inbox and voice actions of the desktop app, and what a host without those parts answers.
@MainActor
final class RemoteDesktopActionTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var secrets: InMemorySecretStore!
    private var desktop = ""
    private var phone = ""
    private var memory: EntityMemoryStore!
    private var reviews = 0
    private let notificationStore = NotificationStore(database: APITestSupport.memoryDatabase())
    private var meetingRoot: URL!

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        meetingRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-desktop-meetings-\(UUID().uuidString)")
        let folder = meetingRoot.appendingPathComponent("2026-11-16-0930")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "## Summary\nShip the layout.\n".write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        try "# Meeting\n[09:30:00] Speaker 1: hi\n".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try Data((0..<4096).map { UInt8($0 % 251) }).write(to: folder.appendingPathComponent("audio.m4a"))
        // The marker gives the meeting its public id, which is how the host finds the audio file for it.
        try "meeting_aaaaaaaaaaaa\n".write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
        h = RemoteServerHarness(meetingLibrary: MeetingLibrary(root: meetingRoot), config: config, notifications: notificationStore)
        h.api.meetings.records = RecordRefs(database: h.database)
        secrets = InMemorySecretStore()
        memory = EntityMemoryStore(database: APITestSupport.memoryDatabase())
        EntityMemoryStore.shared = memory
        h.api.attach(memory: { [memory] in MemoryMCP.Services(store: memory!, index: memory!.index) })
        h.api.apiKeys = APIKeys(secrets: secrets, config: config)
        h.controller.server!.secrets = secrets
        h.controller.server!.reviewInbox = { [unowned self] in reviews += 1 }
        EntityMemoryStore.exportDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-export-\(UUID().uuidString)")
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws {
        await h.stop()
        try? FileManager.default.removeItem(at: meetingRoot)
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testEveryActionRefusesOtherDevices() async throws {
        for (method, path) in [("GET", "/v1/memory/export"), ("POST", "/v1/memory/forget-all"), ("POST", "/v1/journal/clear"), ("POST", "/v1/memory/cleanup"), ("GET", "/v1/memory/pages/x/details"), ("POST", "/v1/memory/pages/x/rename"), ("POST", "/v1/memory/pages/x/merge"), ("POST", "/v1/memory/user/remove"), ("POST", "/v1/memory/cleanup/apply"), ("POST", "/v1/memory/cleanup/skip"),
                               ("POST", "/v1/screen/captures/delete"), ("POST", "/v1/screen/resume"), ("POST", "/v1/inbox/review"), ("POST", "/v1/settings/voice-test")] {
            let reply = try await call(method, path, as: phone, method == "POST" ? ["confirm": true, "page": "me", "text": "x"] : nil)
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
        }
        XCTAssertEqual(reviews, 0)
    }

    func testAFactGoesToThePageAndShowsInTheExport() async throws {
        let added = try await call("POST", "/v1/memory/facts", as: desktop, ["page": "me", "text": "Usually works: weekdays, 9 to 6"])
        XCTAssertEqual(added.status, 200, String(decoding: added.data, as: UTF8.self))
        XCTAssertEqual(added.json["text"] as? String, "Usually works: weekdays, 9 to 6")
        let blank = try await call("POST", "/v1/memory/facts", as: desktop, ["page": "me", "text": "  "])
        XCTAssertEqual(blank.status, 400)
        let export = try await call("GET", "/v1/memory/export", as: desktop)
        let files = try XCTUnwrap(export.json["files"] as? [[String: Any]])
        XCTAssertTrue(files.contains { ($0["name"] as? String) == "me.md" && ($0["content"] as? String)?.contains("weekdays, 9 to 6") == true }, "\(files)")
    }

    func testAPhoneAddsAndEditsANoteAndARepeatedAddWithTheSameIDAddsOne() async throws {
        let id = "claim_0123456789ab"
        let first = try await call("POST", "/v1/memory/facts", as: phone, ["page": "me", "text": "Likes oat milk", "id": id])
        XCTAssertEqual(first.status, 200, String(decoding: first.data, as: UTF8.self))
        let again = try await call("POST", "/v1/memory/facts", as: phone, ["page": "me", "text": "Likes oat milk", "id": id])
        XCTAssertEqual(again.status, 200, String(decoding: again.data, as: UTF8.self))
        XCTAssertEqual(again.json["ref"] as? String, first.json["ref"] as? String)
        let bad = try await call("POST", "/v1/memory/facts", as: phone, ["page": "me", "text": "Other", "id": "inbox_0123456789ab"])
        XCTAssertEqual(bad.status, 400)
        let ref = try XCTUnwrap(first.json["ref"] as? String)
        let edited = try await call("POST", "/v1/memory/facts/\(ref)/edit", as: phone, ["text": "Likes soy milk"])
        XCTAssertEqual(edited.status, 200, String(decoding: edited.data, as: UTF8.self))
        XCTAssertEqual(edited.json["text"] as? String, "Likes soy milk")
        let export = try await call("GET", "/v1/memory/export", as: desktop)
        let files = try XCTUnwrap(export.json["files"] as? [[String: Any]])
        let content = try XCTUnwrap(files.first { ($0["name"] as? String) == "me.md" }?["content"] as? String)
        XCTAssertEqual(content.components(separatedBy: "milk").count - 1, 1, content)
    }

    func testTheCleanupProposesAndOnlyTheDesktopApprovesWhatItFound() async throws {
        let run = try await call("POST", "/v1/memory/cleanup", as: desktop, [:])
        XCTAssertEqual(run.status, 200, String(decoding: run.data, as: UTF8.self))
        let proposals = try XCTUnwrap(run.json["proposals"] as? [[String: Any]])
        XCTAssertNotNil(run.json["model_failed"] as? Bool)
        for proposal in proposals { XCTAssertNotNil(proposal["id"] as? String); XCTAssertNotNil(proposal["title"] as? String) }
        let none = try await call("POST", "/v1/memory/cleanup/apply", as: desktop, ["id": "no-such-proposal"])
        XCTAssertEqual(none.status, 404)
        let missing = try await call("POST", "/v1/memory/cleanup/skip", as: desktop, ["id": "no-such-proposal"])
        XCTAssertEqual(missing.status, 404)
        let blank = try await call("POST", "/v1/memory/cleanup/apply", as: desktop, [:])
        XCTAssertEqual(blank.status, 400)
        if let first = proposals.first, let id = first["id"] as? String {
            let skipped = try await call("POST", "/v1/memory/cleanup/skip", as: desktop, ["id": id])
            XCTAssertEqual(skipped.status, 200)
            let again = try await call("POST", "/v1/memory/cleanup/skip", as: desktop, ["id": id])
            XCTAssertEqual(again.status, 404, "a proposal is gone once it was skipped")
        }
    }

    func testTheScreenListGivesTheNewestCapturesOneByOneToTheDesktopAndNobodyElse() async throws {
        h.api.attach(capture: TwoCaptures())
        let denied = try await call("GET", "/v1/screen/recent", as: phone)
        XCTAssertEqual(denied.status, 403)
        let list = try await call("GET", "/v1/screen/recent?limit=1", as: desktop)
        XCTAssertEqual(list.status, 200, String(decoding: list.data, as: UTF8.self))
        let captures = try XCTUnwrap(list.json["captures"] as? [[String: Any]])
        XCTAssertEqual(captures.count, 1)
        XCTAssertEqual(captures[0]["app"] as? String, "Slack")
        XCTAssertEqual(captures[0]["text"] as? String, "Can you review PR 4649 before lunch?", "the first line only")
        XCTAssertNotNil(list.json["enabled"] as? Bool)
        XCTAssertNotNil(list.json["retention_days"] as? Int)
    }

    func testTheDesktopListsTheAppsCaptureSawAndTheRecentDraftsAndNobodyElseCan() async throws {
        h.api.attach(capture: TwoCaptures())
        for path in ["/v1/screen/apps", "/v1/writing-style/drafts"] {
            let denied = try await call("GET", path, as: phone)
            XCTAssertEqual(denied.status, 403, path)
        }
        let apps = try await call("GET", "/v1/screen/apps", as: desktop)
        XCTAssertEqual(apps.status, 200, String(decoding: apps.data, as: UTF8.self))
        let list = try XCTUnwrap(apps.json["apps"] as? [[String: Any]])
        XCTAssertEqual(list.first?["id"] as? String, "com.tinyspeck.slackmacgap")
        XCTAssertEqual(list.first?["name"] as? String, "Slack")
        XCTAssertEqual(list.first?["captures"] as? Int, 2)
        let drafts = try await call("GET", "/v1/writing-style/drafts", as: desktop)
        XCTAssertEqual(drafts.status, 200, String(decoding: drafts.data, as: UTF8.self))
        let runs = try XCTUnwrap(drafts.json["drafts"] as? [[String: Any]])
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0]["app_name"] as? String, "Slack")
        XCTAssertEqual(runs[0]["draft"] as? String, "Sounds good.")
        XCTAssertEqual(runs[0]["outcome"] as? String, "written")
        XCTAssertEqual(runs[1]["outcome"] as? String, "error")
        XCTAssertEqual(runs[1]["detail"] as? String, "the agent did not answer in time")
        XCTAssertNil(runs[1]["draft"])
        XCTAssertNotNil(drafts.json["limit"] as? Int)
    }

    func testADashboardCanBeDeletedAndItsCodeLocatedByTheDesktopOnly() async throws {
        let made = try h.api.dashboards.create(CreateDashboardRequest(title: "Work", script: "export default class extends Dashboard { view() { return Text('hi') } }"))
        let id = made.id
        for path in ["/v1/dashboards/\(id)/script"] {
            let denied = try await call("GET", path, as: phone)
            XCTAssertEqual(denied.status, 403)
        }
        let located = try await call("GET", "/v1/dashboards/\(id)/script", as: desktop)
        XCTAssertEqual(located.status, 200)
        XCTAssertTrue((located.json["path"] as? String)?.hasSuffix(".js") == true || (located.json["path"] as? String)?.contains(id) == true)
        let refused = try await call("DELETE", "/v1/dashboards/\(id)", as: phone)
        XCTAssertEqual(refused.status, 403)
        let deleted = try await call("DELETE", "/v1/dashboards/\(id)", as: desktop)
        XCTAssertEqual(deleted.status, 200)
        XCTAssertTrue(h.api.dashboards.list().isEmpty)
        let again = try await call("DELETE", "/v1/dashboards/\(id)", as: desktop)
        XCTAssertEqual(again.status, 404)
    }

    func testTheNotificationsSectionListsFiltersOpensAndMarksReadForTheDesktopOnly() async throws {
        let store = h.api.notifications
        let first = try XCTUnwrap(notificationStore.add(NotificationDraft(source: "water", type: .reminder, title: "Time for water", description: "Drink a glass of water.")))
        let second = try XCTUnwrap(notificationStore.add(NotificationDraft(source: NotificationItem.systemSource, type: .approval, title: "Ghost wants to: run swift test", summary: "Approve it", description: "swift test --filter DemoTests",
                                                                                 links: [NotificationLink(kind: "url", ref: "https://example.com", label: "Docs")].compactMap { $0 })))
        XCTAssertEqual(store.unreadCount, 2)
        let denied = try await call("GET", "/v1/notifications", as: phone)
        XCTAssertEqual(denied.status, 403)
        let all = try await call("GET", "/v1/notifications", as: desktop)
        XCTAssertEqual(all.status, 200)
        XCTAssertEqual((all.json["notifications"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(all.json["unread"] as? Int, 2)
        XCTAssertEqual(Set(all.json["sources"] as? [String] ?? []), ["water", "system"])
        XCTAssertEqual((all.json["types"] as? [[String: Any]])?.first?["title"] as? String, "Reminder")
        let approvals = try await call("GET", "/v1/notifications?type=approval", as: desktop)
        XCTAssertEqual((approvals.json["notifications"] as? [[String: Any]])?.map { $0["id"] as? String }, [second.id])
        let water = try await call("GET", "/v1/notifications?source=water", as: desktop)
        XCTAssertEqual((water.json["notifications"] as? [[String: Any]])?.map { $0["id"] as? String }, [first.id])
        let bad = try await call("GET", "/v1/notifications?type=nope", as: desktop)
        XCTAssertEqual(bad.status, 400)
        let detail = try await call("GET", "/v1/notifications/\(second.id)", as: desktop)
        XCTAssertEqual(detail.status, 200)
        let note = try XCTUnwrap(detail.json["notification"] as? [String: Any])
        XCTAssertEqual(note["description"] as? String, "swift test --filter DemoTests")
        XCTAssertEqual((note["links"] as? [[String: Any]])?.first?["label"] as? String, "Docs")
        XCTAssertTrue((detail.json["ref"] as? String)?.hasPrefix("notif_") == true)
        let missing = try await call("GET", "/v1/notifications/nope", as: desktop)
        XCTAssertEqual(missing.status, 404)
        let refused = try await call("POST", "/v1/notifications/\(first.id)/read", as: phone)
        XCTAssertEqual(refused.status, 403)
        let read = try await call("POST", "/v1/notifications/\(first.id)/read", as: desktop)
        XCTAssertEqual(read.status, 200)
        XCTAssertEqual(store.unreadCount, 1)
        let everything = try await call("POST", "/v1/notifications/read-all", as: desktop)
        XCTAssertEqual(everything.status, 200)
        XCTAssertEqual(store.unreadCount, 0)
    }

    func testMeetingActionsRefuseOtherDevices() async throws {
        for (method, path) in [("GET", "/v1/meetings/details"), ("GET", "/v1/meetings/x/audio"), ("POST", "/v1/meetings/x/title"), ("POST", "/v1/meetings/x/speaker"), ("POST", "/v1/meetings/x/suggestions/dismiss")] {
            let reply = try await call(method, path, as: phone, method == "POST" ? ["title": "x"] : nil)
            XCTAssertEqual(reply.status, 403, "\(method) \(path)")
        }
    }

    func testTheDesktopReadsMeetingsWithTheirDeviceAudioAndSuggestionsAndServesTheAudio() async throws {
        let list = try await call("GET", "/v1/meetings/details", as: desktop)
        XCTAssertEqual(list.status, 200, String(decoding: list.data, as: UTF8.self))
        let meetings = try XCTUnwrap(list.json["meetings"] as? [[String: Any]])
        let meeting = try XCTUnwrap(meetings.first)
        let id = try XCTUnwrap(meeting["id"] as? String)
        XCTAssertEqual(meeting["has_summary"] as? Bool, true)
        XCTAssertEqual(meeting["can_ask"] as? Bool, true)
        XCTAssertEqual((meeting["audio"] as? [String: Any])?["state"] as? String, "ready")
        XCTAssertNotNil(list.json["import_extensions"] as? [String])
        let audio = try await call("GET", "/v1/meetings/\(id)/audio", as: desktop)
        XCTAssertEqual(audio.status, 200)
        XCTAssertEqual(audio.headers.first { $0.key.lowercased() == "content-type" }?.value, "audio/mp4")
        XCTAssertEqual(audio.data, try Data(contentsOf: meetingRoot.appendingPathComponent("2026-11-16-0930/audio.m4a")))
        // The route has no Range support: the player decodes the whole file, so a Range header still gets the whole file.
        let ranged = try await h.request("GET", "/v1/meetings/\(id)/audio", token: desktop, headers: ["Range": "bytes=0-99"])
        XCTAssertEqual(ranged.status, 200)
        XCTAssertEqual(ranged.data.count, 4096)
        let missing = try await call("GET", "/v1/meetings/nope/audio", as: desktop)
        XCTAssertEqual(missing.status, 404)
        let titled = try await call("POST", "/v1/meetings/\(id)/title", as: desktop, ["title": "Launch planning"])
        XCTAssertEqual(titled.status, 200, String(decoding: titled.data, as: UTF8.self))
        let again = try await call("GET", "/v1/meetings/details", as: desktop)
        XCTAssertEqual(((again.json["meetings"] as? [[String: Any]])?.first)?["title"] as? String, "Launch planning")
        let blank = try await call("POST", "/v1/meetings/\(id)/title", as: desktop, ["title": " "])
        XCTAssertEqual(blank.status, 400)
        let dismissed = try await call("POST", "/v1/meetings/\(id)/suggestions/dismiss", as: desktop, [:])
        XCTAssertEqual(dismissed.status, 200)
    }

    func testThePageCanBeRenamedMergedExportedAndItsFactsEdited() async throws {
        let first = try await call("POST", "/v1/memory/facts", as: desktop, ["page": "me", "text": "Likes tea"])
        let ref = try XCTUnwrap(first.json["ref"] as? String)
        let edited = try await call("POST", "/v1/memory/facts/\(ref)/edit", as: desktop, ["text": "Likes green tea"])
        XCTAssertEqual(edited.status, 200, String(decoding: edited.data, as: UTF8.self))
        XCTAssertEqual(edited.json["text"] as? String, "Likes green tea")
        let r1 = try await call("POST", "/v1/memory/facts/\(ref)/edit", as: desktop, ["text": " "])
        XCTAssertEqual(r1.status, 400)
        let r2 = try await call("POST", "/v1/memory/facts/claim_nope/edit", as: desktop, ["text": "x"])
        XCTAssertEqual(r2.status, 404)
        let pageRef = try XCTUnwrap(memory.entities().first { $0.type == .me }?.ref)
        let details = try await call("GET", "/v1/memory/pages/\(pageRef)/details", as: desktop)
        XCTAssertEqual(details.status, 200)
        XCTAssertTrue((details.json["markdown"] as? String)?.contains("Likes green tea") == true)
        XCTAssertNotNil(details.json["duplicates"] as? [Any])
        let named = try await call("POST", "/v1/memory/pages/\(pageRef)/rename", as: desktop, ["name": "Alex Morgan"])
        XCTAssertEqual(named.status, 200, String(decoding: named.data, as: UTF8.self))
        XCTAssertEqual(named.json["name"] as? String, "Alex Morgan")
        let again = try await call("GET", "/v1/memory/pages/\(pageRef)/details", as: desktop)
        XCTAssertEqual(again.json["user_name"] as? String, "Alex Morgan")
        let removed = try await call("POST", "/v1/memory/user/remove", as: desktop, ["value": "nobody@example.com"])
        XCTAssertEqual(removed.status, 200)
        let r3 = try await call("POST", "/v1/memory/user/remove", as: desktop, [:])
        XCTAssertEqual(r3.status, 400)
        let r4 = try await call("POST", "/v1/memory/pages/\(pageRef)/merge", as: desktop, ["pages": []])
        XCTAssertEqual(r4.status, 400)
        let r5 = try await call("GET", "/v1/memory/pages/page_nope/details", as: desktop)
        XCTAssertEqual(r5.status, 404)
    }

    func testForgettingNeedsAnExplicitConfirm() async throws {
        _ = try await call("POST", "/v1/memory/facts", as: desktop, ["page": "me", "text": "Likes tea"])
        for body: [String: Any] in [[:], ["confirm": false], ["confirm": "yes"], ["confirm": 1]] {
            let reply = try await call("POST", "/v1/memory/forget-all", as: desktop, body)
            XCTAssertEqual(reply.status, 400, "\(body)")
        }
        XCTAssertFalse(memory.claims(of: "me").isEmpty, "a stray call forgot nothing")
        let done = try await call("POST", "/v1/memory/forget-all", as: desktop, ["confirm": true])
        XCTAssertEqual(done.status, 200)
        XCTAssertTrue(memory.claims(of: "me").isEmpty)
    }

    func testAHostWithoutAJournalOrScreenAnswers503AndSaysSoInTheSettings() async throws {
        for path in ["/v1/journal/clear", "/v1/screen/captures/delete", "/v1/screen/resume"] {
            let reply = try await call("POST", path, as: desktop, ["confirm": true])
            XCTAssertEqual(reply.status, 503, path)
            XCTAssertTrue(((reply.json["error"] as? [String: Any])?["message"] as? String)?.contains("not available on this host") == true)
        }
        let settings = try await call("GET", "/v1/settings", as: desktop)
        let host = try XCTUnwrap(settings.json["host"] as? [String: Any])
        XCTAssertEqual(host["screen"] as? Bool, false)
        XCTAssertEqual(host["memory"] as? Bool, true)
        XCTAssertEqual(host["desktop_control"] as? Bool, false)
    }

    func testScreenSettingsCarryTheLastSkipAndTheRecentDesktopActions() async throws {
        let none = try await call("GET", "/v1/settings/screen", as: desktop)
        XCTAssertEqual(none.status, 200)
        XCTAssertTrue(none.json["last_skip"] is NSNull, "a host with no capture has skipped nothing")
        XCTAssertEqual((none.json["actions"] as? [Any])?.count, 0)
        let phoneRead = try await call("GET", "/v1/settings/screen", as: phone)
        XCTAssertEqual(phoneRead.status, 403)

        let first = DesktopActionRecord(at: Date(timeIntervalSince1970: 1_800_000_100), app: "Notes", window: "Todo", role: "button", name: "Save",
                                        action: "press", outcome: .done)
        let second = DesktopActionRecord(at: Date(timeIntervalSince1970: 1_800_000_000), app: "Mail", window: "", role: "button", name: "Send",
                                         action: "press", outcome: .declined, note: "you said no")
        h.api.desktopLog = { [.desktopAction(first), .desktopAction(second)] }
        let some = try await call("GET", "/v1/settings/screen", as: desktop)
        let actions = try XCTUnwrap(some.json["actions"] as? [[String: Any]])
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(actions[0]["title"] as? String, "press button \"Save\" in Notes")
        XCTAssertEqual(actions[0]["line"] as? String, "done, window: Todo")
        XCTAssertEqual(actions[1]["line"] as? String, "declined, you said no")
        XCTAssertTrue((actions[0]["at"] as? String ?? "").hasPrefix("2027-"))
        let settings = try await call("GET", "/v1/settings", as: desktop)
        XCTAssertEqual((settings.json["host"] as? [String: Any])?["desktop_control"] as? Bool, true)
    }

    func testTheJournalClearsOnlyWithConfirm() async throws {
        let store = JournalStore(database: h.database)
        store.save(JournalEntry(day: "2026-12-12", body: "- x", finalized: true, updated: Date(), screenRecorded: false))
        h.api.attach(journal: JournalAPI(store: store))
        let refused = try await call("POST", "/v1/journal/clear", as: desktop, [:])
        XCTAssertEqual(refused.status, 400)
        XCTAssertEqual(store.count, 1)
        let done = try await call("POST", "/v1/journal/clear", as: desktop, ["confirm": true])
        XCTAssertEqual(done.status, 200)
        XCTAssertEqual(store.count, 0)
    }

    func testReviewAllNowStartsTheReviewer() async throws {
        let reply = try await call("POST", "/v1/inbox/review", as: desktop)
        XCTAssertEqual(reply.json["started"] as? Bool, true)
        XCTAssertEqual(reviews, 1)
        h.controller.server!.reviewInbox = nil
        let none = try await call("POST", "/v1/inbox/review", as: desktop)
        XCTAssertEqual(none.status, 503)
    }

    func testTheVoiceTestReportsTheServersAnswerWithoutTheKey() async throws {
        _ = try await call("PUT", "/v1/settings/voice-key", as: desktop, ["key": "sk-test-secret-123"])
        _ = try await call("PATCH", "/v1/settings", as: desktop, ["voice": ["baseUrl": "http://127.0.0.1:1/v1"]])
        let reply = try await call("POST", "/v1/settings/voice-test", as: desktop)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["ok"] as? Bool, false, "nothing listens on port 1")
        XCTAssertFalse(String(decoding: reply.data, as: UTF8.self).contains("sk-test-secret-123"))
    }
}

/// The Telegram routes of the desktop app, over a bridge whose bot is a stand-in.
@MainActor
final class RemoteTelegramRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var desktop = ""
    private var phone = ""
    private var tokens: MemoryTokenStore!
    private var bridge: TelegramBridge!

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
        tokens = MemoryTokenStore()
    }

    override func tearDown() async throws { await h.stop() }

    private func attach() {
        let config = config!
        let bridge = TelegramBridge(
            client: FakeTelegram(), host: h.api.chat, tokens: tokens,
            storage: .init(users: { config.config.telegram.allowedUsers },
                           add: { user in config.update { $0.telegram.allowedUsers.append(user) } },
                           remove: { id in config.update { $0.telegram.allowedUsers.removeAll { $0.id == id } } },
                           offset: { 0 }, setOffset: { _ in }),
            voiceEnabled: { false }, transcribe: { _, _ in "" })
        h.api.attach(telegram: bridge)
        bridge.showPairingRequests(show: { self.h.bubbles.show($0) }, dismiss: { self.h.bubbles.dismiss($0) }, petName: { "Ghost" })
        self.bridge = bridge
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testAPhoneCannotUseTheRoutes() async throws {
        attach()
        for (method, path) in [("GET", "/v1/settings/telegram"), ("POST", "/v1/settings/telegram/test"), ("DELETE", "/v1/settings/telegram/users/5")] {
            let denied = try await call(method, path, as: phone)
            XCTAssertEqual(denied.status, 403, "\(method) \(path)")
        }
    }

    func testAHostWithoutABridgeAnswers503() async throws {
        let reply = try await call("GET", "/v1/settings/telegram", as: desktop)
        XCTAssertEqual(reply.status, 503)
        XCTAssertEqual((reply.json["error"] as? [String: Any])?["message"] as? String, "Telegram is not available on this host")
    }

    func testTheStateTokenAndUsersFollowTheMacsAccordion() async throws {
        attach()
        var state = try await call("GET", "/v1/settings/telegram", as: desktop)
        XCTAssertEqual(state.status, 200)
        XCTAssertEqual(state.json["has_token"] as? Bool, false)
        XCTAssertEqual((state.json["status"] as? [String: Any])?["state"] as? String, "off")

        let saved = try await call("PUT", "/v1/settings/telegram/token", as: desktop, ["token": "123:SECRET"])
        XCTAssertEqual(saved.status, 200)
        XCTAssertEqual(saved.json["has_token"] as? Bool, true)
        XCTAssertFalse(String(decoding: saved.data, as: UTF8.self).contains("SECRET"), "the token never comes back")
        XCTAssertEqual(tokens.read(allowingPrompt: false), .found("123:SECRET"))

        let wrong = try await call("POST", "/v1/settings/telegram/users", as: desktop, ["id": "abc"])
        XCTAssertEqual(wrong.status, 400)
        let added = try await call("POST", "/v1/settings/telegram/users", as: desktop, ["id": 4242])
        XCTAssertEqual(added.status, 200)
        XCTAssertEqual((added.json["users"] as? [[String: Any]])?.first?["id"] as? Int, 4242)
        XCTAssertEqual(config.config.telegram.allowedUsers.map(\.id), [4242])

        let removed = try await call("DELETE", "/v1/settings/telegram/users/4242", as: desktop)
        XCTAssertEqual((removed.json["users"] as? [Any])?.count, 0)

        let missing = try await call("POST", "/v1/settings/telegram/pending/99/allow", as: desktop)
        XCTAssertEqual(missing.status, 404)

        let cleared = try await call("PUT", "/v1/settings/telegram/token", as: desktop, ["token": ""])
        XCTAssertEqual(cleared.json["has_token"] as? Bool, false)
        state = try await call("GET", "/v1/settings/telegram", as: desktop)
        XCTAssertEqual(state.json["has_token"] as? Bool, false)
    }

    func testAPairingRequestBecomesABubbleTheDesktopAnswersAndAPhoneCannot() async throws {
        attach()
        bridge.handle(telegramMessage("/start", from: 77, name: "Ann", username: "ann"))
        let id = TelegramBridge.pairingBubbleID(77)

        let seen = try await call("GET", "/v1/bubbles", as: desktop)
        let bubble = try XCTUnwrap((seen.json["bubbles"] as? [[String: Any]])?.first { $0["id"] as? String == id }, "no pairing bubble")
        XCTAssertEqual(bubble["title"] as? String, "Telegram user Ann (@ann, id 77) wants to connect")
        XCTAssertEqual(bubble["mac_only"] as? Bool, false)
        XCTAssertEqual((bubble["actions"] as? [[String: Any]])?.map { $0["id"] as? String }, ["allow", "deny"])

        let onPhone = try await call("GET", "/v1/bubbles", as: phone)
        let phoneBubble = try XCTUnwrap((onPhone.json["bubbles"] as? [[String: Any]])?.first { $0["id"] as? String == id })
        XCTAssertEqual(phoneBubble["mac_only"] as? Bool, true)
        XCTAssertEqual((phoneBubble["actions"] as? [Any])?.count, 0)
        let refused = try await call("POST", "/v1/bubbles/\(id)/actions/allow", as: phone)
        XCTAssertEqual(refused.status, 404)
        XCTAssertTrue(config.config.telegram.allowedUsers.isEmpty)

        let allowed = try await call("POST", "/v1/bubbles/\(id)/actions/allow", as: desktop)
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(config.config.telegram.allowedUsers.map(\.id), [77])
        XCTAssertNil(h.api.bubbles.list().first { $0.id == id }, "answering closes the bubble")
    }

    func testDenyingFromTheSettingsPageClosesTheBubble() async throws {
        attach()
        bridge.handle(telegramMessage("/start", from: 78))
        XCTAssertNotNil(h.api.bubbles.list().first { $0.id == TelegramBridge.pairingBubbleID(78) })
        let denied = try await call("POST", "/v1/settings/telegram/pending/78/deny", as: desktop)
        XCTAssertEqual(denied.status, 200)
        XCTAssertNil(h.api.bubbles.list().first { $0.id == TelegramBridge.pairingBubbleID(78) })
    }

    func testTheTestRouteAsksTheBot() async throws {
        attach()
        let reply = try await call("POST", "/v1/settings/telegram/test", as: desktop)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["ok"] as? Bool, true)
        XCTAssertEqual(reply.json["message"] as? String, "Connected as @ghost_bot")
    }

    func testTheSwitchAndTheMCPKeyArePatchableAndTheSectionsCarryThem() async throws {
        attach()
        let patch = try await call("PATCH", "/v1/settings", as: desktop, ["telegram": ["enabled": true], "integrations": ["shareMCPSignIns": true]])
        XCTAssertEqual(patch.status, 200)
        XCTAssertEqual((patch.json["telegram"] as? [String: Any])?["enabled"] as? Bool, true)
        XCTAssertEqual((patch.json["integrations"] as? [String: Any])?["shareMCPSignIns"] as? Bool, true)
        // Without a token the bridge cannot poll, and the state says so rather than hiding it.
        let state = try await call("GET", "/v1/settings/telegram", as: desktop)
        XCTAssertEqual(state.json["enabled"] as? Bool, true)
        let users = try await call("PATCH", "/v1/settings", as: desktop, ["telegram": ["allowedUsers": []]])
        XCTAssertEqual(users.status, 403, "the allowed users change only through their own routes")
    }
}


/// The voice list, the preview and the word list of the desktop app.
@MainActor
final class RemoteVoiceRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var desktop = ""
    private var phone = ""
    private var saved: VoiceVocabulary!

    override func setUp() async throws {
        TestMemory.isolate()
        saved = VoiceVocabulary.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("words-\(UUID().uuidString).json")
        VoiceVocabulary.shared = VoiceVocabulary(wordList: WordListStore(database: nil), entityNames: { [] })
        config = ConfigStore(memory: Config())
        // Nothing listens here, so the voice list is empty and the preview fails with the server's answer.
        config.update { $0.speech.model = "test-model"; $0.voice.baseUrl = "http://127.0.0.1:1/v1" }
        h = RemoteServerHarness(config: config)
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
    }

    override func tearDown() async throws {
        VoiceVocabulary.shared = saved
        await h.stop()
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testAPhoneCannotReadOrChangeTheWordListOrPreview() async throws {
        for (method, path) in [("GET", "/v1/voice/words"), ("POST", "/v1/voice/words"), ("GET", "/v1/settings/voices"), ("POST", "/v1/settings/voice-preview")] {
            let denied = try await call(method, path, as: phone, method == "GET" ? nil : ["term": "x"])
            XCTAssertEqual(denied.status, 403, "\(method) \(path)")
        }
    }

    func testTheWordListAddsMergesRenamesAndRemoves() async throws {
        let added = try await call("POST", "/v1/voice/words", as: desktop, ["term": "Langfuse", "misheard": ["length fuse"]])
        XCTAssertEqual(added.status, 200)
        let merged = try await call("POST", "/v1/voice/words", as: desktop, ["term": "langfuse", "misheard": ["lang fuse", " "]])
        let words = try XCTUnwrap(merged.json["words"] as? [[String: Any]])
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words[0]["id"] as? String, "langfuse")
        XCTAssertEqual(words[0]["misheard"] as? [String], ["length fuse", "lang fuse"])

        _ = try await call("POST", "/v1/voice/words", as: desktop, ["term": "Ghost"])
        let clash = try await call("PATCH", "/v1/voice/words/ghost", as: desktop, ["term": "LANGFUSE", "misheard": []])
        XCTAssertEqual(clash.status, 409)
        let renamed = try await call("PATCH", "/v1/voice/words/ghost", as: desktop, ["term": "Ghosty", "misheard": ["ghosty"]])
        XCTAssertEqual((renamed.json["words"] as? [[String: Any]])?.map { $0["term"] as? String }, ["langfuse", "Ghosty"])
        let missing = try await call("PATCH", "/v1/voice/words/nothing", as: desktop, ["term": "x"])
        XCTAssertEqual(missing.status, 404)
        let bad = try await call("POST", "/v1/voice/words", as: desktop, ["term": "  "])
        XCTAssertEqual(bad.status, 400)

        let removed = try await call("DELETE", "/v1/voice/words/langfuse", as: desktop)
        XCTAssertEqual((removed.json["words"] as? [[String: Any]])?.map { $0["id"] as? String }, ["ghosty"])
    }

    func testTheVoiceListIsEmptyWithoutAServerAndAFailedPreviewSaysWhy() async throws {
        let voices = try await call("GET", "/v1/settings/voices", as: desktop)
        XCTAssertEqual(voices.status, 200)
        XCTAssertEqual((voices.json["voices"] as? [Any])?.count, 0)
        let preview = try await call("POST", "/v1/settings/voice-preview", as: desktop)
        XCTAssertEqual(preview.status, 200)
        XCTAssertEqual(preview.json["ok"] as? Bool, false)
        XCTAssertFalse((preview.json["message"] as? String ?? "").isEmpty)
        XCTAssertEqual((preview.json["chunks"] as? [Any])?.count, 0)
    }
}

/// The on-device speech model routes, over a control that records what it was asked.
@MainActor
private final class FakeSpeechModels: SpeechModelsControl {
    var supported = true
    var unsupportedMessage = "On-device voice needs a Mac with Apple silicon. Use a speech server instead."
    var preparing = false
    var rows = [
        SpeechModelRow(id: "transcription", title: "Speech to text", modelName: "Parakeet", state: "ready", bytesOnDisk: 500, estimatedBytes: 500, required: true),
        SpeechModelRow(id: "speech", title: "Text to speech", modelName: "Kokoro", state: "notDownloaded", estimatedBytes: 110, required: true),
        SpeechModelRow(id: "whisper", title: "Whisper", modelName: "Whisper", state: "notDownloaded", estimatedBytes: 632, required: false),
    ]
    var engines = [(id: "parakeet-ultra", name: "Parakeet Ultra")]
    var calls: [String] = []

    func download(_ id: String?) { calls.append("download \(id ?? "all")") }
    func cancel() { calls.append("cancel") }
    func remove(_ id: String?) async { calls.append("remove \(id ?? "all")") }
    func warmUp(engine: String) async { calls.append("warm \(engine)") }

    var states: [String: ModelsPageState] = ["transcription": .ready, "whisper": .ready, "whisperLargeV3": .failed("No space left"),
                                             "speech": .downloading(fraction: 0.4), "supertonic": .notDownloaded, "speakers": .notDownloaded]
    var bytes: [String: Int64] = ["transcription": 480_000_000]
    func modelStates() -> [String: ModelsPageState] { states }
    func modelBytes() -> [String: Int64] { bytes }
    func downloadModel(_ id: String) { calls.append("model download \(id)") }
    func cancelModel(_ id: String) { calls.append("model cancel \(id)") }
    func removeModel(_ id: String) async { calls.append("model remove \(id)") }
    func speechModelChosen(engine: String) async { calls.append("chosen \(engine)") }
}

@MainActor
final class RemoteSpeechModelsRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var desktop = ""
    private var phone = ""
    private var fake: FakeSpeechModels!

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
        fake = FakeSpeechModels()
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testAHostWithoutModelsAnswers503AndAPhoneIsRefused() async throws {
        let none = try await call("GET", "/v1/settings/speech-models", as: desktop)
        XCTAssertEqual(none.status, 503)
        h.api.attach(speechModels: fake)
        let denied = try await call("GET", "/v1/settings/speech-models", as: phone)
        XCTAssertEqual(denied.status, 403)
    }

    func testTheStateListsTheModelsTheSizesTheEnginesAndTheLanguages() async throws {
        h.api.attach(speechModels: fake)
        let state = try await call("GET", "/v1/settings/speech-models", as: desktop)
        XCTAssertEqual(state.status, 200)
        XCTAssertEqual(state.json["supported"] as? Bool, true)
        XCTAssertEqual((state.json["models"] as? [[String: Any]])?.map { $0["id"] as? String }, ["transcription", "speech", "whisper"])
        XCTAssertEqual(state.json["ready"] as? Bool, false)
        XCTAssertEqual(state.json["missing_bytes"] as? Int, 110, "only the required models that are missing count")
        XCTAssertEqual(state.json["total_bytes"] as? Int, 500)
        XCTAssertEqual((state.json["engines"] as? [[String: Any]])?.count, 1)
    }

    func testDownloadCancelRemoveAndWarmUpReachTheControl() async throws {
        h.api.attach(speechModels: fake)
        _ = try await call("POST", "/v1/settings/speech-models/download", as: desktop, [:])
        _ = try await call("POST", "/v1/settings/speech-models/download", as: desktop, ["id": "whisper"])
        let bad = try await call("POST", "/v1/settings/speech-models/download", as: desktop, ["id": "nope"])
        XCTAssertEqual(bad.status, 400)
        _ = try await call("POST", "/v1/settings/speech-models/cancel", as: desktop)
        let unconfirmed = try await call("POST", "/v1/settings/speech-models/remove", as: desktop, [:])
        XCTAssertEqual(unconfirmed.status, 400)
        _ = try await call("POST", "/v1/settings/speech-models/remove", as: desktop, ["confirm": true, "id": "whisper"])
        _ = try await call("POST", "/v1/settings/speech-models/remove", as: desktop, ["confirm": true])
        _ = try await call("POST", "/v1/settings/speech-models/warm-up", as: desktop, ["engine": "parakeet-ultra"])
        let notReady = try await call("POST", "/v1/settings/speech-models/warm-up", as: desktop, ["engine": "whisper-turbo"])
        XCTAssertEqual(notReady.status, 400)
        XCTAssertEqual(fake.calls, ["download all", "download whisper", "cancel", "remove whisper", "remove all", "warm parakeet-ultra"])
    }

    private func groups(_ reply: RemoteReply) throws -> [[String: Any]] { try XCTUnwrap(reply.json["groups"] as? [[String: Any]]) }

    func testTheModelsPageListsTheGroupsAndRowsOfTheMac() async throws {
        h.api.attach(speechModels: fake)
        let reply = try await call("GET", "/v1/settings/models", as: desktop)
        XCTAssertEqual(reply.status, 200)
        let groups = try groups(reply)
        XCTAssertEqual(groups.map { $0["title"] as? String }, ["Speech to text", "Text to speech", "Speaker labels"])
        XCTAssertEqual(groups.map { ($0["rows"] as? [[String: Any]])?.compactMap { $0["id"] as? String } },
                       [["transcription", "whisper", "whisperLargeV3"], ["speech", "supertonic"], ["speakers"]])
        XCTAssertEqual(groups[0]["footer"] as? String, ModelGroup.speechToText.footer)
        let stt = try XCTUnwrap(groups[0]["rows"] as? [[String: Any]])
        XCTAssertEqual(stt[0]["name"] as? String, SpeechModelCatalog.macParakeet.name)
        XCTAssertEqual(stt[0]["state"] as? String, "ready")
        XCTAssertEqual(stt[0]["size_bytes"] as? Int, 480_000_000)
        XCTAssertEqual(stt[0]["chosen"] as? Bool, true)
        XCTAssertTrue((stt[0]["in_use_text"] as? String ?? "").hasPrefix("In use: "))
        XCTAssertEqual((stt[0]["ratings"] as? [[String: Any]])?.map { $0["code"] as? String }, ["en", "de", "hr"])
        XCTAssertNotNil(stt[0]["memory_text"] as? String)
        XCTAssertEqual(stt[0]["actions"] as? [String], ["delete"])
        XCTAssertEqual(stt[1]["actions"] as? [String], ["use", "delete"])
        XCTAssertEqual(stt[2]["state"] as? String, "failed")
        XCTAssertEqual(stt[2]["message"] as? String, "No space left")
        XCTAssertEqual(stt[2]["actions"] as? [String], ["retry"])
        let tts = try XCTUnwrap(groups[1]["rows"] as? [[String: Any]])
        XCTAssertEqual(tts[0]["state"] as? String, "downloading")
        XCTAssertEqual(tts[0]["fraction"] as? Double, 0.4)
        XCTAssertEqual(tts[0]["actions"] as? [String], ["cancel"])
        let speakers = try XCTUnwrap((groups[2]["rows"] as? [[String: Any]])?.first)
        XCTAssertEqual(speakers["actions"] as? [String], ["download"])
        XCTAssertEqual((speakers["ratings"] as? [Any])?.count, 0)
        XCTAssertEqual(fake.calls, [], "opening the page only reads state")
    }

    func testASpeechServerShowsTheInUseLineOnTheSpeechGroups() async throws {
        h.api.attach(speechModels: fake)
        config.update { $0.voice.provider = .server; $0.voice.baseUrl = "http://voice.local:8000" }
        let groups = try groups(try await call("GET", "/v1/settings/models", as: desktop))
        XCTAssertEqual(groups[0]["in_use_text"] as? String, "In use: the speech server at http://voice.local:8000")
        XCTAssertEqual(groups[1]["in_use_text"] as? String, "In use: the speech server at http://voice.local:8000")
        XCTAssertTrue(groups[2]["in_use_text"] is NSNull)
    }

    func testTheModelsRoutesAnswer503WithoutAControlAndRefuseAPhone() async throws {
        let none = try await call("GET", "/v1/settings/models", as: desktop)
        XCTAssertEqual(none.status, 503)
        let noneDownload = try await call("POST", "/v1/settings/models/download", as: desktop, ["id": "whisper"])
        XCTAssertEqual(noneDownload.status, 503)
        h.api.attach(speechModels: fake)
        let denied = try await call("GET", "/v1/settings/models", as: phone)
        XCTAssertEqual(denied.status, 403)
    }

    func testDownloadAndCancelActOnExactlyTheModelNamed() async throws {
        h.api.attach(speechModels: fake)
        for id in ["whisperLargeV3", "speakers"] {
            _ = try await call("POST", "/v1/settings/models/download", as: desktop, ["id": id])
            _ = try await call("POST", "/v1/settings/models/cancel", as: desktop, ["id": id])
        }
        let bad = try await call("POST", "/v1/settings/models/download", as: desktop, ["id": "nope"])
        XCTAssertEqual(bad.status, 400)
        let missing = try await call("POST", "/v1/settings/models/cancel", as: desktop, [:])
        XCTAssertEqual(missing.status, 400)
        XCTAssertEqual(fake.calls, ["model download whisperLargeV3", "model cancel whisperLargeV3",
                                    "model download speakers", "model cancel speakers"])
    }

    func testDeleteNeedsConfirmAndRemovesOnlyThatModel() async throws {
        h.api.attach(speechModels: fake)
        let unconfirmed = try await call("POST", "/v1/settings/models/delete", as: desktop, ["id": "whisper"])
        XCTAssertEqual(unconfirmed.status, 400)
        XCTAssertEqual(fake.calls, [])
        let done = try await call("POST", "/v1/settings/models/delete", as: desktop, ["id": "whisper", "confirm": true])
        XCTAssertEqual(done.status, 200)
        XCTAssertEqual(fake.calls, ["model remove whisper"])
        let stt = try XCTUnwrap(try groups(done)[0]["rows"] as? [[String: Any]])
        let confirmation = try XCTUnwrap(stt[0]["delete_confirmation"] as? String)
        XCTAssertTrue(confirmation.hasSuffix("Deleting it turns these off until you download it again. Delete it?"))
        XCTAssertTrue(stt[1]["delete_confirmation"] is NSNull, "a model nothing uses deletes at once")
    }

    func testUseWritesTheChoiceAndTheEngineListsALargeV3() async throws {
        h.api.attach(speechModels: fake)
        fake.states["whisperLargeV3"] = .ready
        let stt = try await call("POST", "/v1/settings/models/use", as: desktop, ["id": "whisperLargeV3"])
        XCTAssertEqual(stt.status, 200)
        XCTAssertEqual(config.config.voice.transcriptionModel, .whisperLargeV3)
        XCTAssertEqual(fake.calls, ["warm whisper-large-v3"])
        let rows = try XCTUnwrap(try groups(stt)[0]["rows"] as? [[String: Any]])
        XCTAssertEqual(rows[2]["chosen"] as? Bool, true)
        fake.states["supertonic"] = .ready
        _ = try await call("POST", "/v1/settings/models/use", as: desktop, ["id": "supertonic"])
        XCTAssertEqual(config.config.speech.onDeviceModel, .supertonic3)
        XCTAssertEqual(fake.calls.last, "chosen \(SpeechModelID.supertonic3.rawValue)")
        let speakers = try await call("POST", "/v1/settings/models/use", as: desktop, ["id": "speakers"])
        XCTAssertEqual(speakers.status, 400)
        let notReady = try await call("POST", "/v1/settings/models/use", as: desktop, ["id": "speech"])
        XCTAssertEqual(notReady.status, 400)
    }

    func testTheEngineIsAKey() async throws {
        let patch = try await call("PATCH", "/v1/settings", as: desktop, ["voice": ["transcriptionModel": "whisper-turbo"]])
        XCTAssertEqual(patch.status, 200)
        let voice = patch.json["voice"] as? [String: Any]
        XCTAssertEqual(voice?["transcriptionModel"] as? String, "whisper-turbo")
        let bad = try await call("PATCH", "/v1/settings", as: desktop, ["voice": ["transcriptionModel": "klingon"]])
        XCTAssertEqual(bad.status, 400)
    }
}

/// The first-run routes, over a host that records what it was asked.
@MainActor
private final class FakeOnboardingHost: OnboardingHostControl {
    var offered: [String: [ChatModel]] = ["claude": [ChatModel(id: "default", name: "Default"), ChatModel(id: "sonnet", name: "Sonnet 4.5"), ChatModel(id: "haiku", name: "Haiku 4.5")]]
    var builtinState: BuiltinAgentSetup.State = .notInstalled
    var provider = BuiltinAgentProvider.anthropic
    var keys: [BuiltinAgentProvider: String] = [:]
    var petState: PetCreation.State = .idle
    var calls: [String] = []

    var builtinProvider: BuiltinAgentProvider { provider }
    func models(agent id: String) async -> [ChatModel]? { offered[id] }
    func installBuiltin() {
        calls.append("install")
        builtinState = .installing(.init(phase: "Downloading the built-in agent", fraction: 0.4, detail: "20 MB of 50 MB"))
    }
    func builtinKeySet(_ provider: BuiltinAgentProvider) -> Bool { keys[provider] != nil }
    func setBuiltinProvider(_ provider: BuiltinAgentProvider) {
        calls.append("provider \(provider.rawValue)")
        self.provider = provider
    }
    func saveBuiltinKey(_ key: String, provider: BuiltinAgentProvider) -> Bool {
        calls.append("key \(provider.rawValue) \(key.isEmpty ? "blank" : "set")")
        keys[provider] = key.isEmpty ? nil : key
        self.provider = provider
        return true
    }
    func startPet(description: String) {
        calls.append("pet \(description)")
        petState = .creating(description: description)
    }
}

@MainActor
final class RemoteOnboardingRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var desktop = ""
    private var phone = ""
    private var fake: FakeOnboardingHost!

    override func setUp() async throws {
        TestMemory.isolate()
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        phone = try await h.pairDevice(name: "Phone").token
        fake = FakeOnboardingHost()
    }

    override func tearDown() async throws { await h.stop() }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body)
    }

    func testAHostWithoutTheSetupHelpersAnswers503AndAPhoneIsRefused() async throws {
        let none = try await call("GET", "/v1/onboarding/builtin-agent", as: desktop)
        XCTAssertEqual(none.status, 503)
        XCTAssertEqual((none.json["error"] as? [String: Any])?["message"] as? String, "The first-run setup is not available on this host")
        h.api.attach(onboardingHost: fake)
        for (verb, path) in [("GET", "/v1/onboarding/agent-models?agent=claude"), ("GET", "/v1/onboarding/builtin-agent"),
                             ("POST", "/v1/onboarding/builtin-agent/install"), ("GET", "/v1/onboarding/pet")] {
            let denied = try await call(verb, path, as: phone)
            XCTAssertEqual(denied.status, 403, path)
        }
    }

    func testAnAgentsModelsLeaveOutItsDefaultAndAnUnknownAgentIsUnavailable() async throws {
        h.api.attach(onboardingHost: fake)
        let list = try await call("GET", "/v1/onboarding/agent-models?agent=claude", as: desktop)
        XCTAssertEqual(list.status, 200, String(decoding: list.data, as: UTF8.self))
        XCTAssertEqual((list.json["models"] as? [[String: Any]])?.map { $0["id"] as? String }, ["sonnet", "haiku"])
        XCTAssertEqual(list.json["available"] as? Bool, true)
        let none = try await call("GET", "/v1/onboarding/agent-models?agent=codex", as: desktop)
        XCTAssertEqual(none.status, 200)
        XCTAssertEqual(none.json["available"] as? Bool, false)
        XCTAssertEqual((none.json["models"] as? [Any])?.count, 0)
        let missing = try await call("GET", "/v1/onboarding/agent-models", as: desktop)
        XCTAssertEqual(missing.status, 400)
    }

    func testTheBuiltinAgentDownloadsAndTakesAKeyWithoutEverAnsweringIt() async throws {
        h.api.attach(onboardingHost: fake)
        let before = try await call("GET", "/v1/onboarding/builtin-agent", as: desktop)
        XCTAssertEqual(before.json["state"] as? String, "not_installed")
        XCTAssertEqual(before.json["provider"] as? String, "anthropic")
        let started = try await call("POST", "/v1/onboarding/builtin-agent/install", as: desktop)
        XCTAssertEqual(started.json["state"] as? String, "installing")
        XCTAssertEqual(started.json["fraction"] as? Double, 0.4)
        XCTAssertEqual(started.json["detail"] as? String, "20 MB of 50 MB")
        let bad = try await call("PUT", "/v1/onboarding/builtin-agent/key", as: desktop, ["provider": "nope", "key": "x"])
        XCTAssertEqual(bad.status, 400)
        let saved = try await call("PUT", "/v1/onboarding/builtin-agent/key", as: desktop, ["provider": "openai", "key": " sk-secret-1234 "])
        XCTAssertEqual(saved.status, 200)
        XCTAssertEqual(saved.json["provider"] as? String, "openai")
        let providers = try XCTUnwrap(saved.json["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.first { $0["id"] as? String == "openai" }?["key_set"] as? Bool, true)
        XCTAssertFalse(String(decoding: saved.data, as: UTF8.self).contains("sk-secret"), "the key never comes back")
        _ = try await call("PUT", "/v1/onboarding/builtin-agent/key", as: desktop, ["provider": "openai", "key": ""])
        let only = try await call("PUT", "/v1/onboarding/builtin-agent/key", as: desktop, ["provider": "openrouter"])
        XCTAssertEqual(only.json["provider"] as? String, "openrouter")
        XCTAssertEqual(fake.calls, ["install", "key openai set", "key openai blank", "provider openrouter"])
        XCTAssertNil(fake.keys[.openai])
    }

    func testAPetIsDrawnInTheBackgroundAndTheStateIsRead() async throws {
        h.api.attach(onboardingHost: fake)
        let idle = try await call("GET", "/v1/onboarding/pet", as: desktop)
        XCTAssertEqual(idle.json["state"] as? String, "idle")
        let blank = try await call("POST", "/v1/onboarding/pet", as: desktop, ["description": "  "])
        XCTAssertEqual(blank.status, 400)
        let started = try await call("POST", "/v1/onboarding/pet", as: desktop, ["description": "a red fox with a scarf"])
        XCTAssertEqual(started.json["state"] as? String, "creating")
        XCTAssertEqual(started.json["description"] as? String, "a red fox with a scarf")
        fake.petState = .failed(description: "a red fox with a scarf", reason: "The agent stopped before it saved a sheet.")
        let failed = try await call("GET", "/v1/onboarding/pet", as: desktop)
        XCTAssertEqual(failed.json["state"] as? String, "failed")
        XCTAssertEqual(failed.json["reason"] as? String, "The agent stopped before it saved a sheet.")
        fake.petState = .ready(description: "a red fox", name: "Fox")
        let ready = try await call("GET", "/v1/onboarding/pet", as: desktop)
        XCTAssertEqual(ready.json["name"] as? String, "Fox")
    }
}
