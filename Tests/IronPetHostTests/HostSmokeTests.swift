import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// Starts the host in this process, pairs IronPetKit's client with it the way the iPhone app does, and sends a chat message to an
/// agent CLI that is a stub on `PATH`. The same test runs on the Windows runner, which is the only Windows check there is.
@MainActor
final class HostSmokeTests: XCTestCase {
    private static var root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // `Paths.root` reads these once, so they are set before anything touches it.
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setEnvironment("IRONPET_ROOT", root.appendingPathComponent("data").path) }
        // The stub finds its runtime libraries on the PATH, so the folder is added to it rather than replacing it.
        let separator = LoginShell.pathSeparator
        setEnvironment("IRONPET_LOGIN_PATH", bin.path + String(separator) + LoginShell.processPath())
        return root
    }()

    private var host: HostApp?

    override func setUp() async throws {
        let bin = Self.root.appendingPathComponent("bin")
        #if os(Windows)
        let name = "cursor-agent.exe", stubName = "IronPetStubAgent.exe"
        #else
        let name = "cursor-agent", stubName = "IronPetStubAgent"
        #endif
        // Next to the test bundle on macOS and Linux. On Windows the bundle is in the triple folder and the products in `debug` or `release`.
        let folder = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let candidates = [folder, folder.appendingPathComponent("debug"), folder.appendingPathComponent("release")].map { $0.appendingPathComponent(stubName) }
        let stub = try XCTUnwrap(candidates.first { FileManager.default.fileExists(atPath: $0.path) }, "build IronPetStubAgent first: \(candidates.map(\.path))")
        let target = bin.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: stub, to: target) }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        // The host's API registers its agent registry as the process-wide one, which a later test in this process must not inherit.
        AgentRegistry.live = nil
    }

    private func startHost(bind: String) async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: bind, name: "Smoke host", autoAllowPairing: true))
        try await app.start()
        _ = try app.registry.update(AgentRegistry.chatAgentID, AgentRecordPatch(agentCli: "cursor"))
        app.api.chat.chatSession.attach(registry: app.registry)
        host = app
        return app
    }

    /// The host's stores poll their files every two seconds. A host that stopped must not keep reading the automations file and logging
    /// it into the change log that `SyncFiles.shared` holds later, as a leftover host of an earlier test did (#1340).
    func testStoppingTheHostEndsThePollsOfItsFileStores() async throws {
        let app = try await startHost(bind: "none")
        XCTAssertNotNil(app.automationService.store.pollInterval, "the host watches the automations file while it runs")
        XCTAssertNotNil(app.api.dashboards.store.pollInterval, "and the dashboard folders")
        host = nil
        await app.stop()
        XCTAssertNil(app.automationService.store.pollInterval)
        XCTAssertNil(app.api.dashboards.store.pollInterval)
    }

    /// `SyncFiles.shared` is process-wide. The host sets it for its change log, and a later test must not write to a stopped host's log.
    func testStoppingTheHostLeavesNoChangeLogOfItBehind() async throws {
        let app = try await startHost(bind: "none")
        XCTAssertNotNil(SyncFiles.shared, "the host logs its files like the Mac app")
        XCTAssertTrue(SyncFiles.shared?.database === app.database)
        host = nil
        await app.stop()
        XCTAssertNil(SyncFiles.shared)
        // A log another owner set meanwhile is not the stopped host's, and stopping leaves it.
        let other = SyncFiles(database: app.database)
        let second = try await startHost(bind: "none")
        SyncFiles.shared = other
        defer { SyncFiles.shared = nil }
        host = nil
        await second.stop()
        XCTAssertTrue(SyncFiles.shared === other)
    }

    private func pair(_ app: HostApp) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink())
        return try await PairingFlow(link: link, deviceName: "Smoke client", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
    }

    func testDataFolderIsCreatedAndTheHostListensOnLoopback() async throws {
        let app = try await startHost(bind: "none")
        XCTAssertTrue(FileManager.default.fileExists(atPath: Paths.root.appendingPathComponent("ironpet.db").path))
        // Another test class may have read `Paths.root` first, so the folder is whichever it chose.
        XCTAssertTrue(FileManager.default.fileExists(atPath: Paths.root.path))
        XCTAssertNotNil(app.server.port)
        XCTAssertNil(app.server.secureAddress)
    }

    /// The desktop app's Memory, Timeline, inbox review, secrets and Composio need these on the host, and capture and meeting audio are absent.
    func testTheHostAttachesMemoryTheJournalTheReviewerAndSecretsButNoCapture() async throws {
        let app = try await startHost(bind: "none")
        XCTAssertNotNil(app.api.memory)
        XCTAssertNotNil(app.api.journal)
        XCTAssertNotNil(app.server.reviewInbox)
        XCTAssertNotNil(app.server.secrets)
        XCTAssertNotNil(app.server.composio)
        XCTAssertNil(app.api.screen)
        XCTAssertFalse(app.api.meetings.recordingSupported)
        // The memory is the host's own database: a fact written through the API is there to read.
        // The data folder is shared by every host test in this process, so the check names its own note and does not expect the folder to hold nothing else.
        let note = "Likes tea \(UUID().uuidString.prefix(8).lowercased())"
        if case .failure(let failure) = app.api.memory!.addClaim(note, to: "me") { XCTFail(failure.message) }
        defer { for claim in app.api.memory?.claims(of: "me") ?? [] where claim.text == note { _ = app.api.memory?.forgetClaim(claim.id) } }
        XCTAssertEqual(app.api.memory?.claims(of: "me").map(\.text).filter { $0 == note }, [note])
    }

    func testAutoAllowIsRefusedForANetworkAddress() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "192.0.2.5", autoAllowPairing: true))
        defer { app.stopFileWatching() }
        do {
            try await app.start()
            XCTFail("the host started with auto-allow on a network address")
        } catch {
            XCTAssertEqual(error as? HostError, .autoAllowOnNetwork("192.0.2.5"))
        }
        XCTAssertNil(app.server.port)
    }

    func testTheHostRefusesANetworkAddressWithoutAutoAllowToo() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "192.0.2.5"))
        defer { app.stopFileWatching() }
        do {
            try await app.start()
            XCTFail("the host started on a network address")
        } catch {
            XCTAssertEqual(error as? HostError, .loopbackOnly("192.0.2.5"))
        }
    }

    func testTheHostWritesItsCertificateAndKeyForTheDesktopApp() async throws {
        _ = try await startHost(bind: "none")
        let cert = HostApp.tlsFolder.appendingPathComponent("cert.der"), key = HostApp.tlsFolder.appendingPathComponent("key.pem")
        XCTAssertGreaterThan((try Data(contentsOf: cert)).count, 100)
        XCTAssertTrue(String(decoding: try Data(contentsOf: key), as: UTF8.self).contains("PRIVATE KEY"))
    }

    /// S2: the pairing response has the shape the Mac app gives, and the host records the client as a Windows device.
    func testAClientPairsOverHTTPAndTheHostRecordsItsKind() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app)
        XCTAssertFalse(paired.token.isEmpty)
        XCTAssertFalse(paired.deviceID.isEmpty)
        XCTAssertEqual(paired.name, "Smoke host")
        let device = try XCTUnwrap(app.service.devices.first { $0.id == paired.deviceID })
        XCTAssertEqual(device.kind, .windows)
        XCTAssertEqual(HostApp.kind, ClientKind.currentHost)
    }

    /// S3: a message sent through the API starts the agent CLI found on PATH, and its reply arrives on the event socket.
    func testAChatMessageRunsTheAgentAndTheReplyStreamsOverTheSocket() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app)
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)
        let port = try XCTUnwrap(app.server.port)

        let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: paired.token)
        defer { socket.drop() }
        let sent = try await client.sendMessage(text: "hello from the smoke test", clientID: UUID().uuidString)
        XCTAssertFalse(sent.outcome.isEmpty)

        let arrived = await socket.wait(seconds: 60) { $0.texts.contains { $0.contains("stub reply") } }
        // The reply arrives in two chunks, and the event for the first can come before the second is in the transcript.
        var snapshot = try await client.chat()
        for _ in 0..<50 where !snapshot.items.contains(where: { Self.isStubReply($0.text, to: "hello from the smoke test") }) {
            try await Task.sleep(for: .milliseconds(200))
            snapshot = try await client.chat()
        }
        XCTAssertTrue(arrived, "no event carried the stub agent's reply")
        XCTAssertTrue(snapshot.items.contains { Self.isStubReply($0.text, to: "hello from the smoke test") },
                      "state \(snapshot.state), items \(snapshot.items.map { "\($0.kind): \($0.text ?? "")" })")
    }

    /// The host reopens the chat that was open when it stopped: a client that reconnects and one that pairs afterwards see the same
    /// messages, and the next message goes into the same thread.
    func testARestartedHostReopensTheChatThatWasOpen() async throws {
        let first = try await startHost(bind: "none")
        let paired = try await pair(first)
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)
        let message = "before the restart"
        _ = try await client.sendMessage(text: message, clientID: UUID().uuidString)
        var before = try await client.chat()
        for _ in 0..<150 where !before.items.contains(where: { Self.isStubReply($0.text, to: message) }) {
            try await Task.sleep(for: .milliseconds(200))
            before = try await client.chat()
        }
        XCTAssertTrue(before.items.contains { Self.isStubReply($0.text, to: message) }, "items \(before.items.map { $0.text ?? "" })")
        let threadBefore = try XCTUnwrap(before.threadID)

        await first.stop()
        host = nil
        let second = try await startHost(bind: "none")

        // A client that pairs after the restart sees the chat. The host listens on a new port, so the earlier client reconnects there.
        let fresh = try await pair(second)
        let freshClient = IronPetClient(endpoint: fresh.endpoint, token: fresh.token)
        let freshChat = try await freshClient.chat()
        XCTAssertEqual(freshChat.items.map(\.id), before.items.map(\.id))
        XCTAssertEqual(freshChat.threadID, threadBefore)

        // The client that was paired before reads the same items.
        let reconnected = IronPetClient(endpoint: fresh.endpoint, token: paired.token)
        let after = try await reconnected.chat()
        XCTAssertEqual(after.items.map(\.id), before.items.map(\.id))
        XCTAssertEqual(after.items.map(\.text), before.items.map(\.text))

        // The next message goes into the same thread, below the earlier ones.
        let next = "after the restart"
        _ = try await freshClient.sendMessage(text: next, clientID: UUID().uuidString)
        var last = try await freshClient.chat()
        for _ in 0..<150 where !last.items.contains(where: { Self.isStubReply($0.text, to: next) }) {
            try await Task.sleep(for: .milliseconds(200))
            last = try await freshClient.chat()
        }
        XCTAssertTrue(last.items.contains { Self.isStubReply($0.text, to: next) }, "items \(last.items.map { $0.text ?? "" })")
        XCTAssertEqual(last.threadID, threadBefore)
        XCTAssertEqual(Array(last.items.map(\.id).prefix(before.items.count)), before.items.map(\.id))
    }

    /// A fresh data folder has a pet: the Ghost sheet the Mac ships, in the gallery, on `GET /v1/pet` and as a downloadable asset.
    func testAFreshDataFolderServesTheDefaultPetSheet() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app)
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)

        let pets = try await client.pets()
        XCTAssertEqual(pets.first?.name, "Ghost", "pets: \(pets.map(\.name))")
        XCTAssertTrue(pets.contains { $0.selected && $0.name == "Ghost" })

        let pet = try await client.pet()
        let sprite = try XCTUnwrap(pet.sprite, "GET /v1/pet names no sprite")
        let manifest = try await client.assetManifest()
        let asset = try XCTUnwrap(manifest.first { $0.id == sprite }, "the manifest lacks \(sprite)")
        let bytes = try await client.downloadAsset(sha256: asset.sha256)
        XCTAssertEqual(bytes, HostDefaultPet.png)
        XCTAssertNotNil(Atlas.load(data: bytes), "the served sheet is not in the atlas layout")
    }

    /// The first-run screen of the desktop shell lists the agents the host found on its PATH: the stub installed as `cursor-agent` is one,
    /// and an agent that is not installed is not listed.
    func testTheChatOptionsListTheAgentsFoundOnThePath() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app)
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)
        let ids = try await client.chat().options.agents.map(\.id)
        XCTAssertTrue(ids.contains("cursor"), "agents: \(ids)")
        XCTAssertFalse(ids.contains("goose"), "agents: \(ids)")
    }

    // MARK: First run

    /// Sends one request to the host as the paired desktop app does and returns the status and the JSON object.
    private func call(_ app: HostApp, _ token: String, _ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any], text: String) {
        let port = try XCTUnwrap(app.server.port)
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json, String(decoding: data, as: UTF8.self))
    }

    /// Draws a pet by copying the sheet the host carries, which is a valid atlas, so no agent is needed.
    @MainActor
    private final class StubCreator: PetCreator {
        let folder: URL
        init(folder: URL) { self.folder = folder }
        func create(description: String) async throws -> URL {
            guard let dir = HostDefaultPet.install(into: folder) else { throw CocoaError(.fileWriteUnknown) }
            return try XCTUnwrap(PetLibrary.sheetFiles(in: dir).first)
        }
    }

    /// The first-run routes answer on the Windows and Linux host: agent models for an installed agent, the built-in agent's state and
    /// key (which never comes back), and a pet drawn in the background that becomes the host's pet.
    func testTheFirstRunRoutesWorkOnTheHost() async throws {
        let folder = Self.root.appendingPathComponent("drawn-\(UUID().uuidString)")
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "First run host", autoAllowPairing: true),
                              petCreator: StubCreator(folder: folder))
        try await app.start()
        host = app
        let paired = try await pair(app)
        let token = paired.token

        let models = try await call(app, token, "GET", "/v1/onboarding/agent-models?agent=cursor")
        XCTAssertEqual(models.status, 200, models.text)
        XCTAssertNotNil(models.json["available"], models.text)

        let builtin = try await call(app, token, "GET", "/v1/onboarding/builtin-agent")
        XCTAssertEqual(builtin.status, 200, builtin.text)
        XCTAssertEqual(builtin.json["state"] as? String, "not_installed")
        let saved = try await call(app, token, "PUT", "/v1/onboarding/builtin-agent/key", ["provider": "openai", "key": "sk-host-test-1234"])
        XCTAssertEqual(saved.status, 200, saved.text)
        XCTAssertEqual(saved.json["provider"] as? String, "openai")
        let providers = try XCTUnwrap(saved.json["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.first { $0["id"] as? String == "openai" }?["key_set"] as? Bool, true)
        XCTAssertFalse(saved.text.contains("sk-host-test"), "the key never comes back")
        XCTAssertEqual(BuiltinAgent.keys.load(.openai), "sk-host-test-1234", "the key is in the host's secret store")
        _ = try await call(app, token, "PUT", "/v1/onboarding/builtin-agent/key", ["provider": "openai", "key": ""])

        let idle = try await call(app, token, "GET", "/v1/onboarding/pet")
        XCTAssertEqual(idle.status, 200, idle.text)
        XCTAssertEqual(idle.json["state"] as? String, "idle")
        let started = try await call(app, token, "POST", "/v1/onboarding/pet", ["description": "a red fox"])
        XCTAssertEqual(started.status, 200, started.text)
        var state = ""
        for _ in 0..<50 where state != "ready" {
            try await Task.sleep(for: .milliseconds(100))
            state = try await call(app, token, "GET", "/v1/onboarding/pet").json["state"] as? String ?? ""
        }
        XCTAssertEqual(state, "ready", "the pet was not drawn")
        let ready = try await call(app, token, "GET", "/v1/onboarding/pet")
        XCTAssertEqual(ready.json["name"] as? String, "Ghost")
        XCTAssertNotNil(app.api.settings.config.pet.sprite, "the finished sheet is the host's pet")
    }

    /// The Pi release file is the one for this system, and the program inside it has this system's name.
    func testTheBuiltinAgentFetchesThePlatformRelease() {
        #if os(Windows)
        XCTAssertEqual(BuiltinAgent.assetName, "pi-windows-x64.zip")
        XCTAssertEqual(BuiltinAgent.executable.lastPathComponent, "pi.exe")
        #elseif os(Linux)
        XCTAssertTrue(BuiltinAgent.assetName.hasPrefix("pi-linux-") && BuiltinAgent.assetName.hasSuffix(".tar.gz"))
        XCTAssertEqual(BuiltinAgent.executable.lastPathComponent, "pi")
        #else
        XCTAssertTrue(BuiltinAgent.assetName.hasPrefix("pi-darwin-"))
        #endif
    }

    // MARK: Helpers

    /// The stub echoes the whole prompt, which the chat starts with its own instructions, so the reply holds the user's text last.
    private static func isStubReply(_ text: String?, to message: String) -> Bool {
        guard let text, text.hasPrefix("stub reply to: ") else { return false }
        return text.contains(message)
    }
}

private extension ClientKind {
    static var currentHost: ClientKind { HostApp.kind }
}
