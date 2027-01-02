#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// A latch a fake waits on, so a test sees a download or a sign-in in the middle and lets it end when it chooses.
private actor Gate {
    private var opened = false
    func open() { opened = true }
    var isOpen: Bool { opened }
}

/// A release server that holds the binary until the gate opens and reports progress meanwhile. `partial` is the file a download
/// has written so far, which the fetcher removes when it is cancelled, as a real one does.
private final class SlowFetcher: ReleaseFetcher, @unchecked Sendable {
    let stable: Data
    let manifest: Data
    let binary: Data
    let gate = Gate()
    let scratch: URL
    var ignoresCancel = false

    init(binary: Data, checksumOf: Data? = nil, version: String = "2.1.400", platform: String, scratch: URL) {
        self.binary = binary
        self.scratch = scratch
        stable = Data(version.utf8)
        let sum = SHA256.hash(data: checksumOf ?? binary).map { String(format: "%02x", $0) }.joined()
        manifest = try! JSONSerialization.data(withJSONObject: ["version": version, "platforms": [platform: ["binary": "claude", "checksum": sum, "size": 400]]])
    }

    func data(from url: URL) async throws -> Data {
        if url.lastPathComponent == "stable" { return stable }
        if url.lastPathComponent == "manifest.json" { return manifest }
        throw ClaudeAgentError.server("HTTP 404")
    }

    func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
        let partial = scratch.appendingPathComponent("part-\(UUID().uuidString)")
        try Data("part".utf8).write(to: partial)
        progress(100, 400)
        while !(await gate.isOpen) {
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch where !ignoresCancel {
                try? FileManager.default.removeItem(at: partial)
                throw error
            } catch {}
        }
        try binary.write(to: partial)
        progress(400, 400)
        return partial
    }
}

/// A spawner that starts nothing: a probe of the installed agents finds none.
private struct NoSpawns: ProcessSpawner {
    func spawn(_ spec: ProcessSpec) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
    func shell(command: String, environment: [String: String]?) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
}

/// What the routes ask of a host, answered from a script: installed agents and a record of the calls.
@MainActor
private final class FakeAgentSetup: AgentSetupControl {
    var calls: [String] = []
    var installed: [ACPAgent] = []
    var claudeState: ClaudeAgentSetup.State = .notInstalled
    var claudeSource: ClaudeAgentSetup.Source = .notInstalled
    var claudeOffer: ClaudeAgentSetup.Offer?
    var claudeAuth: ClaudeAgentSetup.AuthState = .signedOut
    var chatGPTState: ChatGPTAccount.State = .signedOut
    var chatGPTError: String?
    func refreshClaude() async { calls.append("refresh") }
    func installClaude() async { calls.append("install") }
    func cancelClaudeInstall() { calls.append("cancel install") }
    func signInClaude() async { calls.append("sign in") }
    func cancelClaudeSignIn() { calls.append("cancel sign in") }
    func signInClaudeRelayed() async -> ClaudeRelayStart { calls.append("relayed sign in"); return .unavailable("no address") }
    func failClaudeSignIn(_ reason: String) { calls.append("fail sign in") }
    func signOutClaude() async { calls.append("sign out") }
    func chatGPTSignIn() async -> URL? { calls.append("chatgpt sign in"); return nil }
    func chatGPTSignIn(using browser: ChatGPTAccount.Browser) async -> URL? { calls.append("chatgpt relayed sign in"); return nil }
    func cancelChatGPTSignIn() { calls.append("chatgpt cancel") }
    func chatGPTSignOut() { calls.append("chatgpt sign out") }
    func installedAgents() async -> [ACPAgent] { installed }
}

/// Settings, General on the desktop app: Claude Code's download and account, the built-in agent's provider and ChatGPT sign-in, and the
/// agent programs, all over the desktop routes with fakes for the release server, the sign-in commands and OpenAI.
@MainActor
final class RemoteAgentSetupRouteTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var dir: URL!
    private var secrets: InMemorySecretStore!
    private var keys: APIKeys!
    private var desktop = ""
    private var far = ""
    private var farID = ""
    private var watch = ""
    private var phone = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private let platform = "test-platform"
    private let base = URL(string: "https://example.test/releases")!
    private var keysBefore: BuiltinAgentKeys!

    override func setUp() async throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-setup-routes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("scratch"), withIntermediateDirectories: true)
        ClaudeAgent.directoryOverride = dir.appendingPathComponent("agent")
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        secrets = InMemorySecretStore()
        keys = APIKeys(secrets: secrets, config: config)
        h.api.apiKeys = keys
        h.controller.server!.secrets = secrets
        keysBefore = BuiltinAgent.keys
        BuiltinAgent.keys = BuiltinAgentKeys(store: secrets, registry: keys)
        try await h.start()
        config.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        desktop = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        let pair = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network)
        far = pair.token
        farID = pair.deviceID
        watch = try h.addWatch()
        phone = try await h.pairDevice(name: "Phone", headers: network).token
        // The built-in agent's state is the one of the first-run routes, so a host that has one has both.
        h.api.attach(onboardingHost: FirstRunHost(spawner: NoSpawns(), creation: PetCreation(creator: NoPets()) { _ in "x" }, config: config))
    }

    override func tearDown() async throws {
        await h.stop()
        BuiltinAgent.keys = keysBefore
        ClaudeAgent.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func call(_ method: String, _ path: String, as token: String? = nil, _ body: [String: Any]? = nil) async throws -> RemoteReply {
        try await h.request(method, path, token: token ?? desktop, body: body)
    }

    private func text(_ reply: RemoteReply) -> String { String(decoding: reply.data, as: UTF8.self) }
    private func claude(_ reply: RemoteReply) -> [String: Any] { reply.json["claude"] as? [String: Any] ?? [:] }
    private func builtin(_ reply: RemoteReply) -> [String: Any] { reply.json["builtin"] as? [String: Any] ?? [:] }
    private func chatGPT(_ reply: RemoteReply) -> [String: Any] { builtin(reply)["chatgpt"] as? [String: Any] ?? [:] }
    private func programs(_ reply: RemoteReply) -> [[String: Any]] { reply.json["programs"] as? [[String: Any]] ?? [] }

    /// Reads `GET /v1/settings/agent-setup` until `check` holds, for at most five seconds.
    @discardableResult
    private func until(_ what: String, _ check: (RemoteReply) -> Bool) async throws -> RemoteReply {
        var last = try await call("GET", "/v1/settings/agent-setup")
        for _ in 0..<500 where !check(last) {
            try await Task.sleep(nanoseconds: 10_000_000)
            // The server limits a device to a burst of requests, and a second of its clock refills it.
            h.clock.advance(1)
            last = try await call("GET", "/v1/settings/agent-setup")
        }
        XCTAssertTrue(check(last), "\(what): \(text(last))")
        return last
    }

    private func makeSetup(fetcher: ReleaseFetcher, signedIn: Bool = false) -> ClaudeAgentSetup {
        ClaudeAgentSetup(
            fetcher: fetcher, releaseBaseURL: base, platform: platform, runtimeNeeded: { _ in false },
            executableLookup: { ClaudeAgent.isInstalled ? ClaudeAgent.executable : nil }, userExecutableLookup: { nil },
            authStatusCheck: { _, _ in .signedOut })
    }

    private func attachLive(_ setup: ClaudeAgentSetup, account: ChatGPTAccount? = nil,
                            browser: @escaping @Sendable () -> ChatGPTAccount.Browser = { ChatGPTAccount.Browser(redirect: { "" }, authorize: { $0 }) }) {
        setup.spawner = POSIXProcessSpawner()
        h.api.attach(agentSetup: LiveAgentSetup(claude: setup, account: account ?? ChatGPTAccount(store: .unsupported, deferringLoad: true), spawner: NoSpawns(), browser: browser))
    }

    private func scratchFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("scratch").path)) ?? []
    }

    // MARK: S1, S2

    func testADownloadShowsItsProgressAndEndsReadyWithoutAnotherRequestToStartIt() async throws {
        let fetcher = SlowFetcher(binary: Data("#!/bin/sh\necho ok\n".utf8), platform: platform, scratch: dir.appendingPathComponent("scratch"))
        attachLive(makeSetup(fetcher: fetcher))
        let idle = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(idle.status, 200, text(idle))
        XCTAssertEqual(claude(idle)["state"] as? String, "not_installed")
        XCTAssertEqual(claude(idle)["source"] as? String, "none")
        XCTAssertEqual(claude(idle)["size"] as? String, ClaudeAgent.sizeDescription(400), "the size is known before the download starts")
        let started = try await call("POST", "/v1/settings/agent-setup/claude/download")
        XCTAssertEqual(started.status, 200, text(started))
        let running = try await until("installing with a fraction") { self.claude($0)["state"] as? String == "installing" && self.claude($0)["fraction"] != nil }
        XCTAssertEqual(claude(running)["phase"] as? String, "Downloading Claude Code")
        XCTAssertEqual(claude(running)["fraction"] as? Double, 0.25)
        await fetcher.gate.open()
        let ready = try await until("ready") { self.claude($0)["state"] as? String == "ready" }
        XCTAssertEqual(claude(ready)["version"] as? String, "2.1.400")
        XCTAssertEqual(claude(ready)["source"] as? String, "managed")
        XCTAssertEqual(claude(ready)["auth"] as? String, "signed_out")
        XCTAssertTrue(ClaudeAgent.isInstalled)
        XCTAssertEqual(scratchFiles(), [], "the download leaves no file behind")
    }

    func testAFailedDownloadGivesTheReasonAndTryAgainStartsOver() async throws {
        let fetcher = SlowFetcher(binary: Data("another file".utf8), checksumOf: Data("the published file".utf8), platform: platform,
                                  scratch: dir.appendingPathComponent("scratch"))
        await fetcher.gate.open()
        attachLive(makeSetup(fetcher: fetcher))
        _ = try await call("POST", "/v1/settings/agent-setup/claude/download")
        let failed = try await until("failed") { self.claude($0)["state"] as? String == "failed" }
        XCTAssertEqual(claude(failed)["message"] as? String, ClaudeAgentError.checksumMismatch.localizedDescription)
        XCTAssertFalse(ClaudeAgent.isInstalled, "a download that does not match its checksum is not used")
        // Try again: the same route starts it again, and the failure is gone while it runs.
        let again = try await call("POST", "/v1/settings/agent-setup/claude/download")
        XCTAssertEqual(again.status, 200)
        try await until("failed again") { self.claude($0)["state"] as? String == "failed" }
    }

    func testCancelDuringADownloadGoesBackToDownloadAndLeavesNoPartialFile() async throws {
        let fetcher = SlowFetcher(binary: Data("#!/bin/sh\necho ok\n".utf8), platform: platform, scratch: dir.appendingPathComponent("scratch"))
        attachLive(makeSetup(fetcher: fetcher))
        _ = try await call("POST", "/v1/settings/agent-setup/claude/download")
        try await until("installing") { self.claude($0)["state"] as? String == "installing" && self.claude($0)["fraction"] != nil }
        XCTAssertEqual(scratchFiles().count, 1, "the partial file exists while it downloads")
        let cancelled = try await call("DELETE", "/v1/settings/agent-setup/claude/download")
        XCTAssertEqual(cancelled.status, 200, text(cancelled))
        XCTAssertEqual(claude(cancelled)["state"] as? String, "not_installed")
        try await until("no partial file") { _ in self.scratchFiles().isEmpty }
        XCTAssertFalse(ClaudeAgent.isInstalled)
        // The state stays put after the stopped download has unwound.
        try await Task.sleep(nanoseconds: 100_000_000)
        let after = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(claude(after)["state"] as? String, "not_installed", text(after))
    }

    func testAFetcherThatFinishesAfterCancelPlacesNothing() async throws {
        let fetcher = SlowFetcher(binary: Data("#!/bin/sh\necho ok\n".utf8), platform: platform, scratch: dir.appendingPathComponent("scratch"))
        fetcher.ignoresCancel = true
        attachLive(makeSetup(fetcher: fetcher))
        _ = try await call("POST", "/v1/settings/agent-setup/claude/download")
        try await until("installing") { self.claude($0)["state"] as? String == "installing" && self.claude($0)["fraction"] != nil }
        _ = try await call("DELETE", "/v1/settings/agent-setup/claude/download")
        await fetcher.gate.open()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(ClaudeAgent.isInstalled, "a cancelled download is never placed, even when the file arrived")
        let after = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(claude(after)["state"] as? String, "not_installed", text(after))
    }

    // MARK: S3

    func testSigningInStartsOnThisComputerAndTheAccountShowsWhenItEnds() async throws {
        let program = dir.appendingPathComponent("fake-claude")
        try "#!/bin/sh\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let gate = Gate()
        let signedOut = SignedOutFlag()
        let setup = ClaudeAgentSetup(
            fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir), releaseBaseURL: base, platform: platform, runtimeNeeded: { _ in false },
            executableLookup: { program }, userExecutableLookup: { program },
            authStatusCheck: { _, _ in signedOut.value ? .signedOut : .subscription(label: "Claude Pro", email: "ada@example.test") },
            authSignIn: { _, _ in
                while !(await gate.isOpen) { try await Task.sleep(nanoseconds: 5_000_000) }
                signedOut.set(false)
                return .subscription(label: "Claude Pro", email: "ada@example.test")
            },
            authSignOut: { _, _ in signedOut.set(true) })
        signedOut.set(true)
        attachLive(setup)
        let before = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(claude(before)["state"] as? String, "ready")
        XCTAssertEqual(claude(before)["source"] as? String, "user")
        XCTAssertEqual(claude(before)["path"] as? String, program.path)
        XCTAssertEqual(claude(before)["auth"] as? String, "signed_out")
        let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in")
        XCTAssertEqual(claude(started)["auth"] as? String, "signing_in", text(started))
        XCTAssertNil(started.json["url"], "Claude Code opens the browser itself, so there is no address")
        // Cancel goes back to signed out.
        let cancelled = try await call("DELETE", "/v1/settings/agent-setup/claude/sign-in")
        XCTAssertEqual(claude(cancelled)["auth"] as? String, "signed_out", text(cancelled))
        let second = try await call("POST", "/v1/settings/agent-setup/claude/sign-in")
        XCTAssertEqual(claude(second)["auth"] as? String, "signing_in")
        await gate.open()
        let done = try await until("signed in") { self.claude($0)["auth"] as? String == "signed_in" }
        XCTAssertEqual(claude(done)["account"] as? String, "Claude Pro (ada@example.test)")
        let out = try await call("POST", "/v1/settings/agent-setup/claude/sign-out")
        XCTAssertEqual(claude(out)["auth"] as? String, "signed_out", text(out))
    }

    // MARK: S4

    func testTheProviderAndKeyTheUserPicksAreTheOnesTheNextChatUses() async throws {
        attachLive(makeSetup(fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir)))
        let chosen = try await call("PUT", "/v1/onboarding/builtin-agent/key", ["provider": "openrouter"])
        XCTAssertEqual(chosen.status, 200, text(chosen))
        let added = try await call("POST", "/v1/api-keys", ["title": "Router work", "value": "sk-or-secret-value-1"])
        let id = try XCTUnwrap((added.json["keys"] as? [[String: Any]])?.first?["id"] as? String)
        let selected = try await call("PUT", "/v1/api-keys/selected/builtinOpenRouter", ["id": id])
        XCTAssertEqual(selected.status, 200, text(selected))
        XCTAssertEqual(BuiltinAgent.provider(config: config.config), .openrouter)
        XCTAssertEqual(BuiltinAgent.keys.load(.openrouter), "sk-or-secret-value-1")
        let state = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(builtin(state)["provider"] as? String, "openrouter")
        let providers = try XCTUnwrap(builtin(state)["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.map { $0["id"] as? String }, ["anthropic", "openai", "openrouter"])
        XCTAssertEqual(providers.first { $0["id"] as? String == "openrouter" }?["key_set"] as? Bool, true)
        XCTAssertFalse(text(state).contains("sk-or-secret"), "no key is answered")
    }

    // MARK: S5

    private func jwt(_ claims: [String: Any]) -> String {
        func part(_ object: [String: Any]) -> String {
            ChatGPTOAuth.base64URL(try! JSONSerialization.data(withJSONObject: object))
        }
        return "\(part(["alg": "none"])).\(part(claims)).sig"
    }

    private func chatGPTFixture(redirectFails: Bool = false) -> (account: ChatGPTAccount, gate: Gate, browser: @Sendable () -> ChatGPTAccount.Browser) {
        let gate = Gate()
        let id = jwt(["email": "ada@example.test"])
        let access = jwt(["https://api.openai.com/auth": ["chatgpt_account_id": "acct_1"]])
        let transport: ChatGPTOAuth.Transport = { _ in
            (try JSONSerialization.data(withJSONObject: ["access_token": access, "refresh_token": "refresh-secret-value", "id_token": id, "expires_in": 3600]), 200)
        }
        let account = ChatGPTAccount(store: ChatGPTCredentialStore(store: secrets), transport: transport, deferringLoad: true)
        let browser: @Sendable () -> ChatGPTAccount.Browser = {
            ChatGPTAccount.Browser(
                redirect: {
                    if redirectFails { throw ChatGPTOAuth.Failure(message: "Port 1455 is in use on this computer.") }
                    return ChatGPTOAuth.redirectURI
                },
                authorize: { url in
                    while !(await gate.isOpen) { try await Task.sleep(nanoseconds: 5_000_000) }
                    let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
                    return URL(string: "\(ChatGPTOAuth.redirectURI)?code=auth-code-secret&state=\(state)")!
                })
        }
        return (account, gate, browser)
    }

    func testTheOpenAIMethodIsASettingAndTheDesktopMayChangeIt() async throws {
        attachLive(makeSetup(fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir)))
        let before = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(builtin(before)["openai_auth"] as? String, "apiKey")
        let patch = try await call("PATCH", "/v1/settings", ["chat": ["builtinOpenAIAuth": "chatgpt"]])
        XCTAssertEqual(patch.status, 200, text(patch))
        XCTAssertEqual(config.config.chat.builtinOpenAIAuth, "chatgpt")
        let after = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(builtin(after)["openai_auth"] as? String, "chatgpt")
        let bad = try await call("PATCH", "/v1/settings", ["chat": ["builtinOpenAIAuth": "oauth"]])
        XCTAssertEqual(bad.status, 400)
        XCTAssertEqual(config.config.chat.builtinOpenAIAuth, "chatgpt")
    }

    func testChatGPTSignInAnswersTheAddressAndTheAccountShowsAfterTheBrowserReturns() async throws {
        let fixture = chatGPTFixture()
        attachLive(makeSetup(fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir)), account: fixture.account, browser: fixture.browser)
        var bodies: [String] = []
        let started = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in")
        XCTAssertEqual(started.status, 200, text(started))
        bodies.append(text(started))
        let url = try XCTUnwrap(started.json["url"] as? String)
        XCTAssertTrue(url.hasPrefix("https://auth.openai.com/oauth/authorize?"), url)
        XCTAssertEqual(chatGPT(started)["state"] as? String, "signing_in")
        // The address is for this one answer. A read of the state has none.
        let reading = try await call("GET", "/v1/settings/agent-setup")
        bodies.append(text(reading))
        XCTAssertNil(reading.json["url"])
        XCTAssertFalse(text(reading).contains("auth.openai.com"))
        await fixture.gate.open()
        let done = try await until("signed in") { self.chatGPT($0)["state"] as? String == "signed_in" }
        bodies.append(text(done))
        XCTAssertEqual(chatGPT(done)["account"] as? String, "ada@example.test")
        let saved = ChatGPTCredentialStore(store: secrets).load()
        XCTAssertEqual(saved?.refreshToken, "refresh-secret-value", "the credential is in the secret store")
        for body in bodies + [text(done)] {
            XCTAssertFalse(body.contains("refresh-secret-value"))
            XCTAssertFalse(body.contains("auth-code-secret"))
            XCTAssertFalse(body.contains(saved?.accessToken ?? "-"))
        }
        let out = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-out")
        XCTAssertEqual(chatGPT(out)["state"] as? String, "signed_out")
        XCTAssertNil(ChatGPTCredentialStore(store: secrets).load())
    }

    func testCancellingTheChatGPTSignInAndAPortThatIsBusy() async throws {
        let fixture = chatGPTFixture()
        attachLive(makeSetup(fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir)), account: fixture.account, browser: fixture.browser)
        _ = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in")
        let cancelled = try await call("DELETE", "/v1/settings/agent-setup/chatgpt/sign-in")
        XCTAssertEqual(chatGPT(cancelled)["state"] as? String, "signed_out", text(cancelled))
        await fixture.gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        let after = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(chatGPT(after)["state"] as? String, "signed_out", "a cancelled sign-in does not finish later")
        XCTAssertNil(ChatGPTCredentialStore(store: secrets).load())

        let busy = chatGPTFixture(redirectFails: true)
        attachLive(makeSetup(fetcher: SlowFetcher(binary: Data(), platform: platform, scratch: dir)), account: busy.account, browser: busy.browser)
        let failed = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in")
        XCTAssertEqual(failed.status, 200, text(failed))
        XCTAssertTrue(failed.json["url"] is NSNull)
        XCTAssertEqual(chatGPT(failed)["state"] as? String, "signed_out")
        XCTAssertEqual(chatGPT(failed)["error"] as? String, "Port 1455 is in use on this computer.")
    }

    // MARK: S6, S7

    private func codex() throws -> ACPAgent { try XCTUnwrap(AgentCatalog.agent(id: "codex")) }

    func testAProgramThatIsNoExecutableIsSavedAndWarnedAbout() async throws {
        let fake = FakeAgentSetup()
        fake.installed = [try codex()]
        h.api.attach(agentSetup: fake)
        let saved = try await call("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": "  /nope/codex "])
        XCTAssertEqual(saved.status, 200, text(saved))
        XCTAssertEqual(config.config.chat.agentPrograms["codex"], "/nope/codex")
        let row = try XCTUnwrap(programs(saved).first { $0["id"] as? String == "codex" })
        XCTAssertEqual(row["value"] as? String, "/nope/codex")
        XCTAssertEqual(row["default"] as? String, try codex().command)
        XCTAssertEqual(row["problem"] as? String, "\"/nope/codex\" is not an executable. Chats with \(try codex().name) will fail until you fix or clear it.")
        // The same list is in the state.
        let state = try await call("GET", "/v1/settings/agent-setup")
        XCTAssertEqual(programs(state).first { $0["id"] as? String == "codex" }?["problem"] as? String, row["problem"] as? String)
    }

    func testAnExecutableProgramHasNoWarning() async throws {
        let script = dir.appendingPathComponent("my-codex")
        try "#!/bin/sh\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let fake = FakeAgentSetup()
        fake.installed = [try codex()]
        h.api.attach(agentSetup: fake)
        let saved = try await call("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": script.path])
        XCTAssertNil(programs(saved).first { $0["id"] as? String == "codex" }?["problem"])
    }

    func testAnEmptiedFieldRemovesTheEntryAndShowsTheDefault() async throws {
        let fake = FakeAgentSetup()
        fake.installed = [try codex()]
        h.api.attach(agentSetup: fake)
        _ = try await call("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": "/opt/codex"])
        XCTAssertEqual(config.config.chat.agentPrograms["codex"], "/opt/codex")
        for blank in ["", "   "] {
            _ = try await call("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": "/opt/codex"])
            let cleared = try await call("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": blank])
            XCTAssertEqual(cleared.status, 200, text(cleared))
            XCTAssertNil(config.config.chat.agentPrograms["codex"], "the entry is gone, not an empty value")
            let row = try XCTUnwrap(programs(cleared).first { $0["id"] as? String == "codex" })
            XCTAssertEqual(row["value"] as? String, "")
            XCTAssertEqual(row["default"] as? String, try codex().command)
            XCTAssertNil(row["problem"])
        }
    }

    func testABadProgramRequestChangesNothing() async throws {
        let fake = FakeAgentSetup()
        fake.installed = [try codex()]
        h.api.attach(agentSetup: fake)
        let long = String(repeating: "a", count: 1025)
        for body in [["id": "nope", "program": "x"], ["id": BuiltinAgent.id, "program": "x"], ["id": "codex", "program": "a\nb"],
                     ["id": "codex", "program": long], ["id": "codex"], ["program": "x"]] as [[String: Any]] {
            let reply = try await call("PUT", "/v1/settings/agent-programs", body)
            XCTAssertEqual(reply.status, 400, "\(body.keys): \(text(reply))")
        }
        XCTAssertTrue(config.config.chat.agentPrograms.isEmpty)
    }

    // MARK: S9, S10

    func testEveryRouteRefusesAWatchAndAMacPeerAndTouchesNothing() async throws {
        let fake = FakeAgentSetup()
        h.api.attach(agentSetup: fake)
        let macPeer = try await h.pairDevice(name: "Mac peer", extra: ["device_kind": "mac", "node_id": NodeIdentity.prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "")]).token
        let routes: [(String, String, [String: Any]?)] = [
            ("GET", "/v1/settings/agent-setup", nil), ("POST", "/v1/settings/agent-setup/claude/download", nil),
            ("DELETE", "/v1/settings/agent-setup/claude/download", nil), ("POST", "/v1/settings/agent-setup/claude/sign-in", nil),
            ("DELETE", "/v1/settings/agent-setup/claude/sign-in", nil), ("POST", "/v1/settings/agent-setup/claude/sign-out", nil),
            ("POST", "/v1/settings/agent-setup/chatgpt/sign-in", nil), ("DELETE", "/v1/settings/agent-setup/chatgpt/sign-in", nil),
            ("POST", "/v1/settings/agent-setup/chatgpt/sign-out", nil), ("PUT", "/v1/settings/agent-programs", ["id": "codex", "program": "/x"]),
        ]
        for token in [watch, macPeer] {
            for (method, path, body) in routes {
                let reply = try await call(method, path, as: token, body)
                XCTAssertEqual(reply.status, 403, "\(method) \(path)")
                XCTAssertEqual((reply.json["error"] as? [String: Any])?["code"] as? String, "desktop_only", "\(method) \(path)")
            }
        }
        XCTAssertEqual(fake.calls, [], "nothing ran")
        XCTAssertTrue(config.config.chat.agentPrograms.isEmpty)
        // A paired desktop app and a paired phone may.
        for token in [far, phone] {
            let allowed = try await call("GET", "/v1/settings/agent-setup", as: token)
            XCTAssertEqual(allowed.status, 200, text(allowed))
        }
    }

    func testAHostWithNoAgentSetupAnswers503() async throws {
        for (method, path) in [("GET", "/v1/settings/agent-setup"), ("POST", "/v1/settings/agent-setup/claude/download"),
                               ("POST", "/v1/settings/agent-setup/chatgpt/sign-in"), ("PUT", "/v1/settings/agent-programs")] {
            let reply = try await call(method, path, method == "PUT" ? ["id": "codex", "program": "x"] : nil)
            XCTAssertEqual(reply.status, 503, "\(method) \(path)")
        }
    }
}

private final class SignedOutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set(_ value: Bool) { lock.lock(); flag = value; lock.unlock() }
}

private final class NoPets: PetCreator {
    func create(description: String) async throws -> URL { throw CocoaError(.fileNoSuchFile) }
}
