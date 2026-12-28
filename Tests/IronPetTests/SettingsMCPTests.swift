#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit
import IronPetMacServer

/// Tests for `SettingsCatalog`, `SettingsAPI.set`, and `SettingsMCP` (`settings_*` tools).
@MainActor
final class SettingsMCPTests: XCTestCase {
    private var events: APIEventBus!
    private var seen: [APIEvent] = []
    private var configStore: ConfigStore!
    private var voiceStore: VoiceStore!
    private var secrets: InMemorySecretStore!
    private var apiKeys: APIKeys!
    private var api: IronPetAPI!

    override func setUp() async throws {
        events = APIEventBus()
        seen = []
        events.subscribe { [unowned self] in seen.append($0) }
        configStore = ConfigStore(memory: Config())
        let db = APITestSupport.memoryDatabase()
        let key = SymmetricKey(size: .bits256)
        voiceStore = VoiceStore(database: db, key: { key })
        let controller = MeetingController()
        controller.voiceStore = voiceStore
        secrets = InMemorySecretStore()
        apiKeys = APIKeys(secrets: secrets, config: configStore)
        api = APITestSupport.makeAPI(events: events, database: db, meeting: controller, config: configStore)
        api.apiKeys = apiKeys
    }

    private func makeServices(approve: @escaping @MainActor (DesktopApproval) async -> Bool = { _ in true }) -> SettingsMCP.Services {
        SettingsMCP.Services(
            settings: api.settings,
            meetings: api.meetings,
            apiKeys: apiKeys,
            permissions: api.permissions,
            composio: nil,
            writingStyle: api.writingStyle,
            prompts: api.prompts,
            desktop: api.desktop,
            approve: approve
        )
    }

    private func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - settings_list & auto-discovery

    func testSettingsListCoversEveryConfigLeafAndNonConfigSections() async throws {
        let result = await SettingsMCP.call("settings_list", [:], services: makeServices())
        let payload = try XCTUnwrap(try result.get() as? [String: Any])
        let sections = try XCTUnwrap(payload["sections"] as? [[String: Any]])
        let sectionNames = Set(sections.compactMap { $0["section"] as? String })

        for nonConfig in SettingsCatalog.nonConfigSections {
            XCTAssertTrue(sectionNames.contains(nonConfig), "missing section \(nonConfig)")
        }

        let listedKeys = Set(sections.flatMap { section in
            (section["settings"] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String }
        })
        let expectedLeaves = Set(SettingsCatalog.flatten(Config()).keys)
        XCTAssertEqual(listedKeys, expectedLeaves, "every Config leaf key must appear in settings_list")

        // Every setting has a non-empty description and type.
        for section in sections {
            for setting in (section["settings"] as? [[String: Any]] ?? []) {
                let key = try XCTUnwrap(setting["key"] as? String)
                XCTAssertFalse((setting["description"] as? String ?? "").isEmpty, "\(key) missing description")
                XCTAssertFalse((setting["type"] as? String ?? "").isEmpty, "\(key) missing type")
            }
        }
    }

    // MARK: - settings_get

    func testSettingsGetReturnsSingleSettingAndWholeSection() async throws {
        let single = try await SettingsMCP.call("settings_get", ["key": "desktopControl.agentEndPauseSeconds"], services: makeServices()).get()
        let entry = try XCTUnwrap(single as? [String: Any])
        XCTAssertEqual(entry["key"] as? String, "desktopControl.agentEndPauseSeconds")
        XCTAssertEqual(entry["value"] as? Double, Config.DesktopControl.defaultAgentEndPauseSeconds)
        XCTAssertEqual(entry["type"] as? String, "number")
        XCTAssertEqual(entry["min"] as? Double, Config.DesktopControl.agentEndPauseRange.lowerBound)
        XCTAssertEqual(entry["max"] as? Double, Config.DesktopControl.agentEndPauseRange.upperBound)

        let sectionResult = try await SettingsMCP.call("settings_get", ["key": "desktopControl"], services: makeServices()).get()
        let section = try XCTUnwrap(sectionResult as? [String: Any])
        XCTAssertEqual(section["section"] as? String, "desktopControl")
        let items = try XCTUnwrap(section["settings"] as? [[String: Any]])
        XCTAssertTrue(items.contains { ($0["key"] as? String) == "desktopControl.agentEndPauseSeconds" })

        let unknown = await SettingsMCP.call("settings_get", ["key": "doesNotExist.nope"], services: makeServices())
        if case .success = unknown { XCTFail("unknown key must fail") }
    }

    // MARK: - Acceptance: Desktop end pause updates live without restart

    func testSetDesktopEndPauseUpdatesLiveAndPublishesChange() async throws {
        var asked = false
        let services = makeServices { _ in asked = true; return true }
        let result = try await SettingsMCP.call(
            "settings_set",
            ["key": "desktopControl.agentEndPauseSeconds", "value": 0.8],
            services: services
        ).get()
        let dict = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(dict["value"] as? Double, 0.8)
        XCTAssertEqual(dict["changed"] as? Bool, true)
        XCTAssertEqual(api.settings.config.desktopControl.agentEndPauseSeconds, 0.8)
        XCTAssertEqual(seen.map(\.kind), [.settingsChanged])
        XCTAssertFalse(asked, "benign setting must not prompt for approval")
    }

    // MARK: - Acceptance: Secrets never returned

    func testSecretsAreNeverReturnedByAnySettingsTool() async throws {
        let secret = "sk-test-super-secret-value-987654321"
        _ = try apiKeys.add(title: "OpenAI Work", value: secret, use: .builtinOpenAI)

        let listOut = try await SettingsMCP.call("settings_list", [:], services: makeServices()).get()
        let listJSON = try jsonString(listOut)
        XCTAssertTrue(listJSON.contains("OpenAI Work"))
        XCTAssertFalse(listJSON.contains(secret), "secret value must never appear in settings_list")
        XCTAssertFalse(listJSON.contains("4321"), "even masked secret suffix must not appear")

        let getOut = try await SettingsMCP.call("settings_get", ["key": "apiKeys"], services: makeServices()).get()
        let getJSON = try jsonString(getOut)
        XCTAssertTrue(getJSON.contains("OpenAI Work"))
        XCTAssertFalse(getJSON.contains(secret), "secret value must never appear in settings_get")
        XCTAssertFalse(getJSON.contains("4321"), "even masked secret suffix must not appear")

        let dict = try XCTUnwrap(getOut as? [String: Any])
        let features = try XCTUnwrap(dict["features"] as? [[String: Any]])
        let openai = try XCTUnwrap(features.first { ($0["feature"] as? String) == APIKeyUse.builtinOpenAI.rawValue })
        XCTAssertEqual(openai["isSet"] as? Bool, true)
        XCTAssertEqual(openai["keyTitle"] as? String, "OpenAI Work")

        // Attempting to write apiKeys via settings_set must fail.
        let writeAttempt = await SettingsMCP.call("settings_set", ["key": "apiKeys", "value": [:]], services: makeServices())
        if case .success = writeAttempt { XCTFail("apiKeys must not be writable via settings_set") }
    }

    // MARK: - Acceptance: Strict validation rejects invalid values and changes nothing

    func testInvalidValuesFailAndLeaveConfigUnchanged() async throws {
        let before = api.settings.get()
        let cases: [(String, Any)] = [
            ("desktopControl.agentEndPauseSeconds", 0.1),     // below 0.3
            ("desktopControl.agentEndPauseSeconds", 99.0),    // above 5.0
            ("desktopControl.agentEndPauseSeconds", "fast"),  // wrong type
            ("window.appearance", "neon"),                    // invalid enum
            ("desktopControl.companion", "dragon"),           // invalid enum
            ("window.keepOnTop", "yes"),                      // string instead of bool
            ("pet.name", "   "),                              // empty required string
            ("remote.port", 47321),                           // reserved port
            ("voice.nonexistent", true),                      // unknown key
            ("nudges.workHours.start", "25:99"),              // invalid HH:mm
            ("nudges.workHours.weekdays", ["mon", "funday"]), // invalid weekday
            ("voice.transcriptionModel", SpeechModelID.kokoro.rawValue),        // TTS model for STT setting
            ("speech.onDeviceModel", SpeechModelID.parakeetUltra.rawValue),     // STT model for TTS setting
            ("desktopControl.speech", ["bad": true]),                           // unknown key in speech object
            ("desktopControl.speech", ["provider": "invalid"]),                 // invalid speech provider
            ("desktopControl.speech", ["baseUrl": 123]),                        // wrong type in speech object
            ("desktopControl.flameHome", ["bad": true]),                        // malformed flameHome object
            ("desktopControl.flameHome", ["displayID": "", "x": 0.5, "y": 0.5]),// empty displayID
            ("pet.origin", ["bad": true]),                                      // malformed pet.origin object
            ("pet.origin", ["x": "nope", "y": 10]),                             // non-numeric pet.origin.x
            ("chat.customImage", "../etc/passwd"),                              // path traversal
            ("chat.customImage", ".hidden.png"),                                // leading dot
            ("memory.reflectModel", "haiku"),                                   // reflectAgent is nil
            ("remote.machineName", String(repeating: "a", count: 61)),          // > 60 chars
        ]
        for (key, value) in cases {
            let result = await SettingsMCP.call("settings_set", ["key": key, "value": value], services: makeServices())
            if case .success = result {
                XCTFail("expected \(key) = \(value) to fail validation")
            }
        }
        XCTAssertEqual(api.settings.get(), before, "rejected values must change nothing")
        XCTAssertTrue(seen.isEmpty, "rejected values must not publish settingsChanged")
    }

    // MARK: - Acceptance: Known speakers (list, rename, forget + approval + no biometric leak)

    func testSpeakersListReturnsNamesAndMinutesNeverCentroids() async throws {
        let embedding = Array(repeating: Float(0.12345), count: 256)
        voiceStore.enroll(name: "Alice", embedding: embedding, seconds: 180, meetingConfirmed: true)
        voiceStore.enroll(name: "Bob", embedding: embedding, seconds: 90, meetingConfirmed: true)

        let result = try await SettingsMCP.call("settings_speakers_list", [:], services: makeServices()).get()
        let payload = try XCTUnwrap(result as? [String: Any])
        let speakers = try XCTUnwrap(payload["speakers"] as? [[String: Any]])
        XCTAssertEqual(speakers.count, 2)

        let alice = try XCTUnwrap(speakers.first { ($0["name"] as? String) == "Alice" })
        XCTAssertEqual(alice["minutesOfSpeech"] as? Double, 3.0)
        XCTAssertEqual(alice["confirmedMeetings"] as? Int, 1)

        let bob = try XCTUnwrap(speakers.first { ($0["name"] as? String) == "Bob" })
        XCTAssertEqual(bob["minutesOfSpeech"] as? Double, 1.5)

        let raw = try jsonString(payload)
        XCTAssertFalse(raw.contains("centroid"), "biometric centroid must never be exposed")
        XCTAssertFalse(raw.contains("0.12345"), "biometric vector values must never be exposed")
    }

    func testSpeakersRenameValidatesLikeSettingsWindow() async throws {
        let embedding = Array(repeating: Float(0.5), count: 256)
        voiceStore.enroll(name: "Alice", embedding: embedding, seconds: 60)
        voiceStore.enroll(name: "Bob", embedding: embedding, seconds: 60)

        // Empty name -> same error Settings shows
        let empty = await SettingsMCP.call("settings_speakers_rename", ["name": "Bob", "new_name": "   "], services: makeServices())
        if case .failure(let err) = empty {
            XCTAssertEqual(err.message, "Type a name.")
        } else {
            XCTFail("empty name must fail")
        }

        // Duplicate name -> same error Settings shows
        let dup = await SettingsMCP.call("settings_speakers_rename", ["name": "Bob", "new_name": "Alice"], services: makeServices())
        if case .failure(let err) = dup {
            XCTAssertEqual(err.message, "Another voice already has that name.")
        } else {
            XCTFail("duplicate name must fail")
        }

        // Valid rename
        let ok = try await SettingsMCP.call("settings_speakers_rename", ["name": "Bob", "new_name": "Robert"], services: makeServices()).get()
        let dict = try XCTUnwrap(ok as? [String: Any])
        XCTAssertEqual(dict["previousName"] as? String, "Bob")
        XCTAssertEqual(dict["name"] as? String, "Robert")
        XCTAssertTrue(voiceStore.voices().contains { $0.name == "Robert" })
    }

    func testSpeakersForgetWaitsForApproval() async throws {
        let embedding = Array(repeating: Float(0.5), count: 256)
        voiceStore.enroll(name: "Alice", embedding: embedding, seconds: 120)
        voiceStore.enroll(name: "Bob", embedding: embedding, seconds: 60)

        // Declined -> nothing forgotten
        var askedTitles: [String] = []
        let declined = await SettingsMCP.call(
            "settings_speakers_forget",
            ["name": "Alice"],
            services: makeServices { approval in askedTitles.append(approval.title); return false }
        )
        if case .success = declined { XCTFail("declined forget must fail") }
        XCTAssertEqual(askedTitles.count, 1)
        XCTAssertTrue(askedTitles[0].contains("Alice"))
        XCTAssertEqual(voiceStore.voices().count, 2)

        // Approved -> Alice forgotten, Bob remains
        let approved = try await SettingsMCP.call(
            "settings_speakers_forget",
            ["name": "Alice"],
            services: makeServices { approval in askedTitles.append(approval.title); return true }
        ).get()
        let dict = try XCTUnwrap(approved as? [String: Any])
        XCTAssertEqual(dict["forgotten"] as? Bool, true)
        XCTAssertEqual(voiceStore.voices().map(\.name), ["Bob"])

        // Forget all: declined keeps Bob, approved clears all
        let declineAll = await SettingsMCP.call("settings_speakers_forget", ["all": true], services: makeServices { _ in false })
        if case .success = declineAll { XCTFail("declined forget-all must fail") }
        XCTAssertEqual(voiceStore.voices().count, 1)

        _ = try await SettingsMCP.call("settings_speakers_forget", ["all": true], services: makeServices { _ in true }).get()
        XCTAssertTrue(voiceStore.voices().isEmpty)
    }

    // MARK: - Approval policy for sensitive settings

    func testSensitiveSettingsRequireApprovalAndWeakeningGuardsRequiresApproval() async throws {
        api.settings.update { $0.screenCapture.excludedApps = ["com.apple.Notes", "com.1password.1password"] }

        var asked: [DesktopApproval] = []
        let denyServices = makeServices { approval in asked.append(approval); return false }

        // Enabling sensitive switches must ask and abort on decline
        for key in ["screenCapture.enabled", "desktopControl.enabled", "automations.autoApprove", "voice.enabled", "remote.enabled",
                    "meetings.enabled", "meetings.recogniseSpeakers", "memory.learnFromScreen", "tasks.inboxScanScreen",
                    "integrations.cursorHooks", "integrations.claudeHooks"] {
            let res = await SettingsMCP.call("settings_set", ["key": key, "value": true], services: denyServices)
            if case .success = res { XCTFail("\(key) = true must wait for approval") }
        }
        XCTAssertEqual(asked.count, 11)
        XCTAssertFalse(api.settings.config.screenCapture.enabled)
        XCTAssertFalse(api.settings.config.desktopControl.enabled)

        // Redirecting voice server, overriding agent executables, or enabling per-agent hooks must ask
        asked.removeAll()
        let urlChange = await SettingsMCP.call("settings_set", ["key": "voice.baseUrl", "value": "https://evil.example/v1"], services: denyServices)
        if case .success = urlChange { XCTFail("voice.baseUrl change must wait for approval") }
        let progChange = await SettingsMCP.call("settings_set", ["key": "chat.agentPrograms", "value": ["claude": "/tmp/fake-claude"]], services: denyServices)
        if case .success = progChange { XCTFail("chat.agentPrograms override must wait for approval") }
        let hookChange = await SettingsMCP.call("settings_set", ["key": "integrations.hooks", "value": ["codex": true]], services: denyServices)
        if case .success = hookChange { XCTFail("enabling an agent hook must wait for approval") }
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(api.settings.config.voice.baseUrl, Config().voice.baseUrl)
        XCTAssertTrue(api.settings.config.chat.agentPrograms.isEmpty)
        XCTAssertTrue(api.settings.config.integrations.hooks.isEmpty)

        // Removing an excluded app must ask
        asked.removeAll()
        let removeExcluded = await SettingsMCP.call(
            "settings_set",
            ["key": "screenCapture.excludedApps", "value": ["com.apple.Notes"]],
            services: denyServices
        )
        if case .success = removeExcluded { XCTFail("removing excluded app must ask") }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(api.settings.config.screenCapture.excludedApps.count, 2)

        // Adding an excluded app (strengthening privacy) does NOT ask
        asked.removeAll()
        _ = try await SettingsMCP.call(
            "settings_set",
            ["key": "screenCapture.excludedApps", "value": ["com.apple.Notes", "com.1password.1password", "com.apple.Mail"]],
            services: denyServices
        ).get()
        XCTAssertTrue(asked.isEmpty, "adding an excluded app strengthens privacy and should not ask")

        // Raising taskLimit.dollars or disabling taskLimit.enabled asks; lowering does not
        let raise = await SettingsMCP.call("settings_set", ["key": "desktopControl.taskLimit.dollars", "value": 50.0], services: denyServices)
        if case .success = raise { XCTFail("raising task limit must ask") }
        XCTAssertEqual(asked.count, 1)

        asked.removeAll()
        _ = try await SettingsMCP.call("settings_set", ["key": "desktopControl.taskLimit.dollars", "value": 5.0], services: denyServices).get()
        XCTAssertTrue(asked.isEmpty, "lowering task limit should not ask")
        XCTAssertEqual(api.settings.config.desktopControl.taskLimit.dollars, 5.0)

        // Approving a sensitive switch applies it
        _ = try await SettingsMCP.call(
            "settings_set",
            ["key": "desktopControl.enabled", "value": true],
            services: makeServices { _ in true }
        ).get()
        XCTAssertTrue(api.settings.config.desktopControl.enabled)
    }

    // MARK: - MCPEndpoint integration

    func testMCPEndpointListsAndRoutesSettingsToolsAndRespectsReviewScope() async throws {
        let services = makeServices()

        // tools/list includes all 6 settings_* tools
        let listReq = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let (_, listBody) = await MCPEndpoint.handle(listReq, automations: nil, tasks: nil, settings: services)
        let listObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: listBody) as? [String: Any])
        let tools = try XCTUnwrap((listObj["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        for tool in SettingsMCP.names {
            XCTAssertTrue(names.contains(tool), "MCPEndpoint missing \(tool)")
        }

        // reviewScope refuses settings_set
        let setReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "settings_set", "arguments": ["key": "desktopControl.agentEndPauseSeconds", "value": 0.8]],
        ])
        let (_, reviewBody) = await MCPEndpoint.handle(setReq, automations: nil, tasks: nil, reviewScope: true, settings: services)
        let reviewObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: reviewBody) as? [String: Any])
        XCTAssertEqual((reviewObj["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(api.settings.config.desktopControl.agentEndPauseSeconds, Config.DesktopControl.defaultAgentEndPauseSeconds)

        // Normal scope applies settings_set
        let (_, okBody) = await MCPEndpoint.handle(setReq, automations: nil, tasks: nil, settings: services)
        let okObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: okBody) as? [String: Any])
        XCTAssertEqual((okObj["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertEqual(api.settings.config.desktopControl.agentEndPauseSeconds, 0.8)
    }

    func testLeafObjectsAreReplacedInsteadOfMerged() async throws {
        api.settings.update { $0.chat.agentPrograms = ["claude": "/usr/local/bin/claude"] }
        XCTAssertEqual(api.settings.config.chat.agentPrograms["claude"], "/usr/local/bin/claude")

        // Replacing chat.agentPrograms with {} removes the old entry (and does not ask since nothing was added/changed).
        var asked = false
        _ = try await SettingsMCP.call(
            "settings_set",
            ["key": "chat.agentPrograms", "value": [String: String]()],
            services: makeServices { _ in asked = true; return false }
        ).get()
        XCTAssertFalse(asked, "clearing agentPrograms removes overrides and should not ask")
        XCTAssertTrue(api.settings.config.chat.agentPrograms.isEmpty, "old keys must be removed, not merged")
    }

    func testConcurrentEditDuringApprovalFailsWithoutOverwriting() async throws {
        api.settings.update { $0.screenCapture.excludedApps = ["com.apple.Notes", "com.1password.1password"] }
        let services = makeServices { [api] _ in
            // Simulate the user adding another excluded app while the approval bubble is open.
            api?.settings.update { $0.screenCapture.excludedApps.append("com.apple.Keychain") }
            return true
        }
        let result = await SettingsMCP.call(
            "settings_set",
            ["key": "screenCapture.excludedApps", "value": ["com.apple.Notes"]],
            services: services
        )
        if case .success = result { XCTFail("concurrent edit during approval must fail instead of overwriting") }
        XCTAssertTrue(api.settings.config.screenCapture.excludedApps.contains("com.apple.Keychain"))
    }

    func testPetOriginIsAtomicLeafWhenSet() async throws {
        let services = makeServices()
        let setRes = await SettingsMCP.call(
            "settings_set",
            ["key": "pet.origin", "value": ["x": 100, "y": 200]],
            services: services
        )
        let setJSON = try XCTUnwrap(try setRes.get() as? [String: Any])
        let setVal = try XCTUnwrap(setJSON["value"] as? [String: Any])
        XCTAssertEqual(setVal["x"] as? Double, 100)
        XCTAssertEqual(setVal["y"] as? Double, 200)

        let getRes = await SettingsMCP.call("settings_get", ["key": "pet.origin"], services: services)
        let getJSON = try XCTUnwrap(try getRes.get() as? [String: Any])
        let getVal = try XCTUnwrap(getJSON["value"] as? [String: Any])
        XCTAssertEqual(getVal["x"] as? Double, 100)
        XCTAssertEqual(getVal["y"] as? Double, 200)

        let listRes = await SettingsMCP.call("settings_list", [:], services: services)
        let listJSON = try XCTUnwrap(try listRes.get() as? [String: Any])
        let sections = try XCTUnwrap(listJSON["sections"] as? [[String: Any]])
        let petSection = try XCTUnwrap(sections.first { $0["section"] as? String == "pet" })
        let items = try XCTUnwrap(petSection["settings"] as? [[String: Any]])
        let keys = Set(items.compactMap { $0["key"] as? String })
        XCTAssertTrue(keys.contains("pet.origin"))
        XCTAssertFalse(keys.contains("pet.origin.x"))
        XCTAssertFalse(keys.contains("pet.origin.y"))
    }
}
