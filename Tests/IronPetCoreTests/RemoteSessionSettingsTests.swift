import XCTest
import IronPetKit
@testable import IronPetCore

/// `GET` and `PUT /v1/settings/sessions`: the route type behind the desktop app's "Open sessions in" and "Watch sessions" settings.
@MainActor
final class RemoteSessionSettingsTests: XCTestCase {
    private var directory: URL!
    private var api: IronPetAPI!

    override func setUp() async throws {
        TestMemory.isolate()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("session-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = directory!
        let database = Database.open(path: nil, migrations: AppMigrations.all).database
        let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
        api = IronPetAPI(stores: .init(
            tasks: TaskStore(database: Database.open(path: nil, migrations: AppMigrations.all).database),
            automations: AutomationService(store: AutomationStore(paths: AutomationPaths(file: root.appendingPathComponent("automations.json"), directory: root.appendingPathComponent("automations")), defaults: { [] }, watch: false),
                                           engine: AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: .current))),
            signals: SignalStore(), bubbles: BubbleStore(),
            notifications: NotificationStore(database: Database.open(path: nil, migrations: AppMigrations.all).database), sessions: SessionStore(), chat: chat,
            meeting: UnsupportedMeetingRecorder(), meetingLibrary: MeetingLibrary(root: root.appendingPathComponent("meetings")),
            config: ConfigStore(memory: Config()), speech: chat.speech, files: FolderFileIntake(directory: root.appendingPathComponent("attachments")),
            nodeID: NodeIdentity.nodeID(in: database)))
        api.agents.focusHandler = { _ in }
        api.agents.isAppInstalled = { _ in false }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func route(found: [HookInstaller.Agent] = [.claude, .codex], canWatch: Bool = true) -> RemoteSessionSettings {
        RemoteSessionSettings(api: api, found: { found }, canWatch: canWatch)
    }

    private func agents(_ answer: [String: Any]) -> [[String: Any]] { answer["agents"] as? [[String: Any]] ?? [] }

    private func assertInvalid(_ body: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        let before = api.settings.config
        XCTAssertThrowsError(try route().put(body), file: file, line: line) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400, file: file, line: line) }
        XCTAssertEqual(api.settings.config, before, "a refused body changes nothing", file: file, line: line)
    }

    func testChoosingAnAppWritesOpenIn() async throws {
        let answer = try route().put(["open_in": "dev.zed.Zed"])
        XCTAssertEqual(api.settings.config.openIn, "dev.zed.Zed")
        XCTAssertEqual(answer["open_in"] as? String, "dev.zed.Zed")
    }

    func testTheChoicesAreTheInstalledAppsOfTheServer() async {
        api.agents.isAppInstalled = { $0 == "dev.zed.Zed" }
        let choices = route().get()["open_choices"] as? [[String: String]]
        XCTAssertEqual(choices, [["id": "dev.zed.Zed", "name": "Zed"]])
    }

    func testAnAppThatIsNoLongerInstalledStillShowsItsName() async throws {
        api.settings.update { $0.openIn = "dev.zed.Zed" }
        let choices = route().get()["open_choices"] as? [[String: String]]
        XCTAssertEqual(choices, [["id": "dev.zed.Zed", "name": "Zed"]])
        api.settings.update { $0.openIn = "com.example.Gone" }
        XCTAssertEqual(route().get()["open_choices"] as? [[String: String]], [["id": "com.example.Gone", "name": "com.example.Gone"]])
        api.settings.update { $0.openIn = "auto" }
        XCTAssertEqual((route().get()["open_choices"] as? [Any])?.count, 0)
    }

    func testAServerThatCannotOpenWindowsOffersNoApps() async {
        api.agents.focusHandler = nil
        api.agents.isAppInstalled = nil
        let answer = route().get()
        XCTAssertEqual(answer["can_open"] as? Bool, false)
        XCTAssertEqual((answer["open_choices"] as? [Any])?.count, 0)
    }

    func testTurningOneAgentOffChangesOnlyThatAgent() async throws {
        api.settings.update {
            $0.integrations.setTracking(true, found: [.claude, .codex])
            $0.openIn = "dev.zed.Zed"
        }
        let before = api.settings.config
        let answer = try route().put(["watch": ["id": "codex", "on": false]])
        let after = api.settings.config
        XCTAssertEqual(after.integrations.hooks["codex"], false)
        XCTAssertTrue(after.integrations.claudeHooks)
        XCTAssertTrue(after.integrations.trackAgents)
        XCTAssertEqual(after.openIn, "dev.zed.Zed")
        XCTAssertEqual(after.pet, before.pet)
        let codex = agents(answer).first { $0["id"] as? String == "codex" }
        XCTAssertEqual(codex?["watched"] as? Bool, false)
    }

    func testTurningTrackingOffAndOnKeepsTheChoices() async throws {
        api.settings.update { $0.integrations.setTracking(true, found: [.claude]); $0.integrations.setWatches(true, .codex) }
        _ = try route().put(["track_agents": false])
        XCTAssertFalse(api.settings.config.integrations.trackAgents)
        XCTAssertTrue(api.settings.config.integrations.claudeHooks)
        _ = try route().put(["track_agents": true])
        XCTAssertTrue(api.settings.config.integrations.trackAgents)
        XCTAssertTrue(api.settings.config.integrations.claudeHooks)
        XCTAssertEqual(api.settings.config.integrations.hooks["codex"], true)
        XCTAssertFalse(api.settings.config.integrations.watches(.gemini))
    }

    func testTurningTrackingOnWithNoChoiceTicksEveryFoundAgent() async throws {
        _ = try route().put(["track_agents": false])
        _ = try route(found: [.claude, .gemini]).put(["track_agents": true])
        let integrations = api.settings.config.integrations
        XCTAssertTrue(integrations.watches(.claude))
        XCTAssertTrue(integrations.watches(.gemini))
        XCTAssertFalse(integrations.watches(.codex))
    }

    func testAnAgentThatIsWatchedButNotFoundStillShows() async {
        api.settings.update { $0.integrations.setWatches(true, .codex) }
        let list = agents(route(found: [.claude]).get())
        XCTAssertEqual(list.compactMap { $0["id"] as? String }, ["claude", "codex"], "in the order of HookInstaller.Agent")
        let codex = list.first { $0["id"] as? String == "codex" }
        XCTAssertEqual(codex?["present"] as? Bool, false)
        XCTAssertEqual(codex?["watched"] as? Bool, true)
        XCTAssertNotNil(codex?["note"] as? String, "codex carries its trust note")
        XCTAssertTrue((codex?["config_file"] as? String ?? "").hasPrefix("~"), "the home folder is written as ~")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(route(found: [.claude]).get()), "an agent without a note still serialises")
        XCTAssertTrue(list[0]["note"] is NSNull)
    }

    func testABadBodyAnswers400AndChangesNothing() async {
        assertInvalid([:])
        assertInvalid(["open_in": 3])
        assertInvalid(["open_in": ""])
        assertInvalid(["open_in": String(repeating: "a", count: 201)])
        assertInvalid(["track_agents": "yes"])
        assertInvalid(["watch": ["id": "emacs", "on": true]])
        assertInvalid(["watch": ["id": "codex", "on": "yes"]])
        assertInvalid(["watch": "codex"])
        assertInvalid(["open_in": "auto", "track_agents": false])
        assertInvalid(["other": true])
    }

    func testWatchingIsRefusedWhereTheServerCannotInstallHooks() async {
        let route = route(canWatch: false)
        XCTAssertEqual(route.get()["can_watch"] as? Bool, false)
        XCTAssertEqual(agents(route.get()).count, 0)
        XCTAssertThrowsError(try route.put(["track_agents": false])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 503) }
        XCTAssertThrowsError(try route.put(["watch": ["id": "codex", "on": true]])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 503) }
        XCTAssertNoThrow(try route.put(["open_in": "auto"]))
    }
}
