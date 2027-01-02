import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore
@testable import IronPetServer

/// Settings, General for a desktop app with Full control on another computer: "Sign in with ChatGPT" and "Sign in with Claude" open the
/// browser on that computer, the app catches the return and posts it to `POST /v1/redirects/:id`, and the server finishes the sign-in.
/// OpenAI is a fake transport and `claude` is a script in a temp folder that prints a sign-in address and waits on a port, so no real
/// account is touched and no real Claude Code runs.
@MainActor
final class RemoteAgentSignInRelayTests: XCTestCase {
    private final class Flag: @unchecked Sendable { // touched only under `lock`.
        private let lock = NSLock()
        private var on = false
        func set() { lock.withLock { on = true } }
        var value: Bool { lock.withLock { on } }
    }

    private var h: RemoteServerHarness!
    private var config: ConfigStore!
    private var secrets: InMemorySecretStore!
    private var dir: URL!
    private var local = ""
    private var far = ""
    private var other = ""
    private var plain = ""
    private var phone = ""
    private let network = ["X-Forwarded-For": "100.64.0.9"]
    private let hostBrowserUsed = Flag()

    override func setUp() async throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-in-relay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ClaudeAgent.directoryOverride = dir.appendingPathComponent("agent")
        config = ConfigStore(memory: Config())
        h = RemoteServerHarness(config: config)
        secrets = InMemorySecretStore()
        h.controller.server!.secrets = secrets
        try await h.start()
        local = try await h.pairDevice(name: "PC", extra: ["device_kind": "windows"]).token
        far = try await h.pairDevice(name: "Far PC", extra: ["device_kind": "windows"], headers: network).token
        other = try await h.pairDevice(name: "Second PC", extra: ["device_kind": "windows"], headers: network).token
        // A watch pairs through its phone and holds no full control, so it proves the refusal.
        plain = try h.addWatch(name: "Plain Watch")
        phone = try await h.pairDevice(name: "Phone", headers: network).token
    }

    override func tearDown() async throws {
        await h.stop()
        ClaudeAgent.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private final class NoPetCreation: PetCreator {
        func create(description: String) async throws -> URL { throw CocoaError(.fileNoSuchFile) }
    }

    private struct NoSpawns: ProcessSpawner {
        func spawn(_ spec: ProcessSpec) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
        func shell(command: String, environment: [String: String]?) throws -> RunningProcess { throw CocoaError(.fileNoSuchFile) }
    }

    private func call(_ method: String, _ path: String, as token: String, _ body: [String: Any]? = nil, far: Bool = true) async throws -> RemoteReply {
        try await h.request(method, path, token: token, body: body, headers: far ? network : [:])
    }

    private func text(_ reply: RemoteReply) -> String { String(decoding: reply.data, as: UTF8.self) }
    private func code(_ reply: RemoteReply) -> String? { (reply.json["error"] as? [String: Any])?["code"] as? String }
    private func claude(_ reply: RemoteReply) -> [String: Any] { reply.json["claude"] as? [String: Any] ?? [:] }
    private func chatGPT(_ reply: RemoteReply) -> [String: Any] { (reply.json["builtin"] as? [String: Any])?["chatgpt"] as? [String: Any] ?? [:] }

    /// Reads the state as `far` until `check` holds, for at most five seconds.
    @discardableResult
    private func until(_ what: String, _ check: (RemoteReply) -> Bool) async throws -> RemoteReply {
        var last = try await call("GET", "/v1/settings/agent-setup", as: far)
        for _ in 0..<500 where !check(last) {
            try await Task.sleep(nanoseconds: 10_000_000)
            // The server limits a device to a burst of requests, and a second of its clock refills it.
            h.clock.advance(1)
            last = try await call("GET", "/v1/settings/agent-setup", as: far)
        }
        XCTAssertTrue(check(last), "\(what): \(text(last))")
        return last
    }

    // MARK: ChatGPT

    private func jwt(_ claims: [String: Any]) -> String {
        func part(_ object: [String: Any]) -> String { ChatGPTOAuth.base64URL(try! JSONSerialization.data(withJSONObject: object)) }
        return "\(part(["alg": "none"])).\(part(claims)).sig"
    }

    private func attachChatGPT() {
        let id = jwt(["email": "ada@example.test"])
        let access = jwt(["https://api.openai.com/auth": ["chatgpt_account_id": "acct_1"]])
        let transport: ChatGPTOAuth.Transport = { _ in
            (try JSONSerialization.data(withJSONObject: ["access_token": access, "refresh_token": "refresh-secret-value", "id_token": id, "expires_in": 3600]), 200)
        }
        let account = ChatGPTAccount(store: ChatGPTCredentialStore(store: secrets), transport: transport, deferringLoad: true)
        let used = hostBrowserUsed
        let setup = ClaudeAgentSetup(runtimeNeeded: { _ in false }, executableLookup: { nil }, userExecutableLookup: { nil }, authStatusCheck: { _, _ in .signedOut })
        h.api.attach(agentSetup: LiveAgentSetup(claude: setup, account: account, spawner: NoSpawns(), browser: {
            ChatGPTAccount.Browser(redirect: { used.set(); return ChatGPTOAuth.redirectURI }, authorize: { _ in
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw CancellationError()
            })
        }))
        h.api.attach(onboardingHost: FirstRunHost(spawner: NoSpawns(), creation: PetCreation(creator: NoPetCreation()) { _ in "x" }, config: config))
    }

    private func query(_ url: String, _ name: String) -> String? {
        URL(string: url).flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == name }?.value
    }

    private let chatGPTRedirect = "http://localhost:1455/auth/callback"

    func testChatGPTSignInFromAnotherComputerIsRelayedAndTheCredentialStaysOnTheServer() async throws {
        attachChatGPT()
        let started = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: far, ["redirect": chatGPTRedirect])
        XCTAssertEqual(started.status, 200, text(started))
        let url = try XCTUnwrap(started.json["url"] as? String)
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String)
        XCTAssertTrue(url.hasPrefix("https://auth.openai.com/oauth/authorize?"), url)
        XCTAssertEqual(query(url, "redirect_uri"), chatGPTRedirect, "the address OpenAI knows is the app's own")
        XCTAssertEqual(chatGPT(started)["state"] as? String, "signing_in")
        XCTAssertFalse(hostBrowserUsed.value, "the server does not listen itself")
        let state = try XCTUnwrap(query(url, "state"))

        // Another device, and a different callback, cannot finish it.
        let stranger = try await call("POST", "/v1/redirects/\(relay)", as: other, ["url": "\(chatGPTRedirect)?code=auth-code-secret&state=\(state)"])
        XCTAssertEqual(stranger.status, 404, text(stranger))
        let wrongPath = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:1455/elsewhere?code=auth-code-secret&state=\(state)"])
        XCTAssertEqual(wrongPath.status, 400, text(wrongPath))
        XCTAssertFalse(text(wrongPath).contains("auth-code-secret"), "an answer never repeats the code")
        XCTAssertNil(ChatGPTCredentialStore(store: secrets).load())
        let still = try await call("GET", "/v1/settings/agent-setup", as: far)
        XCTAssertEqual(chatGPT(still)["state"] as? String, "signing_in")

        var bodies = [text(started)]
        let posted = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(chatGPTRedirect)?code=auth-code-secret&state=\(state)"])
        XCTAssertEqual(posted.status, 200, text(posted))
        bodies.append(text(posted))
        let done = try await until("signed in") { self.chatGPT($0)["state"] as? String == "signed_in" }
        XCTAssertEqual(chatGPT(done)["account"] as? String, "ada@example.test")
        bodies.append(text(done))
        let saved = try XCTUnwrap(ChatGPTCredentialStore(store: secrets).load(), "the credential is in the secret store")
        XCTAssertEqual(saved.refreshToken, "refresh-secret-value")
        for body in bodies {
            XCTAssertFalse(body.contains("refresh-secret-value"))
            XCTAssertFalse(body.contains("auth-code-secret"))
            XCTAssertFalse(body.contains(saved.accessToken))
        }
        let again = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(chatGPTRedirect)?code=auth-code-secret&state=\(state)"])
        XCTAssertEqual(again.status, 409, "a relay finishes once")
    }

    func testOnlyOpenAIsAddressIsAcceptedAsTheRedirectAndCancelEndsTheRelay() async throws {
        attachChatGPT()
        for bad in ["http://127.0.0.1:1455/auth/callback", "http://localhost:1456/auth/callback", "http://localhost:1455/callback", "https://localhost:1455/auth/callback"] {
            let refused = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: far, ["redirect": bad])
            XCTAssertEqual(refused.status, 400, "\(bad): \(text(refused))")
        }
        let started = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: far, ["redirect": chatGPTRedirect])
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String)
        let state = try XCTUnwrap(query(try XCTUnwrap(started.json["url"] as? String), "state"))
        let cancelled = try await call("DELETE", "/v1/settings/agent-setup/chatgpt/sign-in", as: far)
        XCTAssertEqual(chatGPT(cancelled)["state"] as? String, "signed_out", text(cancelled))
        let late = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "\(chatGPTRedirect)?code=auth-code-secret&state=\(state)"])
        XCTAssertEqual(late.status, 409, text(late))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(ChatGPTCredentialStore(store: secrets).load(), "a cancelled sign-in saves nothing")
        // The button works again.
        let again = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: far, ["redirect": chatGPTRedirect])
        XCTAssertNotNil(again.json["redirect_id"] as? String, text(again))
    }

    func testAnExpiredRelayEndsTheChatGPTSignInWithItsReason() async throws {
        attachChatGPT()
        h.controller.server!.redirects = RemoteRedirects(timeout: 0.3)
        let started = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: far, ["redirect": chatGPTRedirect])
        XCTAssertNotNil(started.json["redirect_id"] as? String, text(started))
        let ended = try await until("ended") { self.chatGPT($0)["state"] as? String == "signed_out" }
        XCTAssertEqual(chatGPT(ended)["error"] as? String, "The sign-in was not finished in time.", text(ended))
    }

    func testAServerAndAppOnOneComputerKeepTheHostsOwnListener() async throws {
        attachChatGPT()
        let started = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: local, ["redirect": chatGPTRedirect], far: false)
        XCTAssertEqual(started.status, 200, text(started))
        XCTAssertNil(started.json["redirect_id"], "no relay on one computer")
        XCTAssertTrue(hostBrowserUsed.value)
        _ = try await call("DELETE", "/v1/settings/agent-setup/chatgpt/sign-in", as: local, far: false)
    }

    func testAWatchCannotStartEitherSignInAndAPhoneCan() async throws {
        attachChatGPT()
        for path in ["claude", "chatgpt"] {
            let body: [String: Any] = path == "claude" ? ["relay": true] : ["redirect": chatGPTRedirect]
            let refused = try await call("POST", "/v1/settings/agent-setup/\(path)/sign-in", as: plain, body)
            XCTAssertEqual(refused.status, 403, text(refused))
            XCTAssertEqual(code(refused), "desktop_only", text(refused))
        }
        let phoneStart = try await call("POST", "/v1/settings/agent-setup/chatgpt/sign-in", as: phone, ["redirect": chatGPTRedirect])
        XCTAssertNotEqual(phoneStart.status, 403, text(phoneStart))
        _ = try await call("DELETE", "/v1/settings/agent-setup/chatgpt/sign-in", as: phone)
    }

    // MARK: Claude

    private var pidFile: URL { dir.appendingPathComponent("login.pid") }
    private var requestFile: URL { dir.appendingPathComponent("request.txt") }

    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) } }
        XCTAssertEqual(bound, 0)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return UInt16(bigEndian: address.sin_port)
    }

    /// A `claude` that answers `auth status` from a marker file and runs `login` as `login`. Its pid goes to `login.pid`.
    private func fakeClaude(login: String) throws -> URL {
        let script = dir.appendingPathComponent("fake-claude")
        let body = """
        #!/bin/sh
        if [ "$2" = "status" ]; then
          if [ -f "\(dir.path)/signed-in" ]; then echo '{"loggedIn":true,"subscriptionType":"pro","email":"ada@example.test"}'; else echo '{"loggedIn":false}'; fi
          exit 0
        fi
        echo $$ > "\(pidFile.path)"
        \(login)
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private func attachClaude(_ program: URL, addressWait: TimeInterval = 5) {
        let marker = dir.appendingPathComponent("signed-in").path
        let setup = ClaudeAgentSetup(runtimeNeeded: { _ in false }, executableLookup: { program }, userExecutableLookup: { program },
                                     authStatusCheck: { _, _ in FileManager.default.fileExists(atPath: marker)
                                         ? .subscription(label: "Claude Pro", email: "ada@example.test") : .signedOut })
        setup.spawner = POSIXProcessSpawner()
        h.api.attach(agentSetup: LiveAgentSetup(claude: setup, account: ChatGPTAccount(store: .unsupported, deferringLoad: true), spawner: NoSpawns(),
                                                browser: { ChatGPTAccount.Browser(redirect: { "" }, authorize: { $0 }) }, addressWait: addressWait))
        h.api.attach(onboardingHost: FirstRunHost(spawner: NoSpawns(), creation: PetCreation(creator: NoPetCreation()) { _ in "x" }, config: config))
    }

    /// A login that prints an address returning to `localhost:<port>/callback`, waits for the one request there, and signs in.
    /// It answers only after `request.txt` holds the request (for at most five seconds), so the answer, the marker and the state
    /// `signed_in` all come after the request is on disk.
    private func listeningLogin(port: UInt16) -> String {
        """
        echo "Opening browser to sign in..."
        echo "If the browser did not open, visit: https://claude.example.test/oauth/authorize?code=true&client_id=c1&redirect_uri=http%3A%2F%2Flocalhost%3A\(port)%2Fcallback&state=st1"
        { i=0; while [ ! -s "\(requestFile.path)" ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done
          printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\nConnection: close\\r\\n\\r\\nok'; } | /usr/bin/nc -l 127.0.0.1 \(port) > "\(requestFile.path)"
        touch "\(dir.path)/signed-in"
        exit 0
        """
    }

    /// What Claude Code's fake listener wrote to `request.txt`, read every 10 ms for at most five seconds until it starts with `prefix`.
    /// Returns the last content read, so a request that never came shows what the file held.
    private func requestSeen(startingWith prefix: String) async -> String {
        var seen = (try? String(contentsOf: requestFile, encoding: .utf8)) ?? ""
        for _ in 0..<500 where !seen.hasPrefix(prefix) {
            try? await Task.sleep(nanoseconds: 10_000_000)
            seen = (try? String(contentsOf: requestFile, encoding: .utf8)) ?? ""
        }
        return seen
    }

    private var loginPID: Int32? { (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }

    /// Waits until the fake login has ended. A process that is still there at the end is stopped by its exact pid, so a failed test leaves none.
    private func expectLoginEnded(_ what: String) async throws {
        let pid = try XCTUnwrap(loginPID, what)
        for _ in 0..<300 where kill(pid, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        let alive = kill(pid, 0) == 0
        if alive { kill(pid, SIGKILL) }
        XCTAssertFalse(alive, "\(what): the sign-in is left running")
    }

    func testClaudeSignInFromAnotherComputerOpensTheAddressThereAndTheReturnReachesClaudeCodesListener() async throws {
        let port = try freePort()
        attachClaude(try fakeClaude(login: listeningLogin(port: port)))
        let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: far, ["relay": true])
        XCTAssertEqual(started.status, 200, text(started))
        let url = try XCTUnwrap(started.json["url"] as? String)
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String)
        XCTAssertTrue(url.hasPrefix("https://claude.example.test/oauth/authorize?"), url)
        XCTAssertEqual(started.json["port"] as? Int, Int(port))
        XCTAssertEqual(started.json["path"] as? String, "/callback")
        XCTAssertEqual(claude(started)["auth"] as? String, "signing_in")

        // Another device, and another path, cannot finish it.
        let stranger = try await call("POST", "/v1/redirects/\(relay)", as: other, ["url": "http://localhost:\(port)/callback?code=the-code&state=st1"])
        XCTAssertEqual(stranger.status, 404, text(stranger))
        let wrongPath = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:\(port)/other?code=the-code&state=st1"])
        XCTAssertEqual(wrongPath.status, 400, text(wrongPath))
        let wrongPort = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:\(port &+ 1)/callback?code=the-code&state=st1"])
        XCTAssertEqual(wrongPort.status, 400, text(wrongPort))
        XCTAssertEqual((try? String(contentsOf: requestFile, encoding: .utf8)) ?? "", "", "nothing reached Claude Code's listener")

        let posted = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:\(port)/callback?code=the-code&state=st1"])
        XCTAssertEqual(posted.status, 200, text(posted))
        XCTAssertFalse(text(posted).contains("the-code"))
        let done = try await until("signed in") { self.claude($0)["auth"] as? String == "signed_in" }
        XCTAssertEqual(claude(done)["account"] as? String, "Claude Pro (ada@example.test)")
        XCTAssertFalse(text(done).contains("the-code"))
        let line = "GET /callback?code=the-code&state=st1 HTTP/1.1"
        let seen = await requestSeen(startingWith: line)
        XCTAssertTrue(seen.hasPrefix(line), "\(requestFile.path) held: \(seen)")
        let again = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:\(port)/callback?code=the-code&state=st1"])
        XCTAssertEqual(again.status, 409)
    }

    func testAnAddressThatCannotBeRelayedEndsTheSignInAndAnswersWhy() async throws {
        let cases: [(String, String)] = [
            ("no address", "echo 'Opening browser to sign in...'\nexec sleep 600"),
            ("paste code", "echo 'Browser did not open? Use the URL below to sign in'\necho 'https://claude.example.test/oauth/authorize?client_id=c1&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&state=st1'\necho 'Paste code here if prompted >'\nexec sleep 600"),
            ("another host", "echo 'https://claude.example.test/oauth/authorize?redirect_uri=http%3A%2F%2Fexample.com%3A4000%2Fcallback&state=st1'\nexec sleep 600"),
        ]
        for (name, login) in cases {
            try? FileManager.default.removeItem(at: pidFile)
            attachClaude(try fakeClaude(login: login), addressWait: 1.5)
            let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: far, ["relay": true])
            XCTAssertEqual(started.status, 200, "\(name): \(text(started))")
            let reason = try XCTUnwrap(started.json["relay_unavailable"] as? String, "\(name): \(text(started))")
            XCTAssertFalse(reason.isEmpty)
            XCTAssertFalse(text(started).contains("claude.example.test"), "\(name): the reason holds no address")
            XCTAssertNil(started.json["redirect_id"], name)
            XCTAssertNotEqual(claude(started)["auth"] as? String, "signing_in", name)
            try await expectLoginEnded(name)
            h.clock.advance(1)
        }
    }

    func testCancelEndsTheClaudeRelayAndTheProcessAndTheButtonWorksAgain() async throws {
        let port = try freePort()
        attachClaude(try fakeClaude(login: listeningLogin(port: port)))
        let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: far, ["relay": true])
        let relay = try XCTUnwrap(started.json["redirect_id"] as? String, text(started))
        let cancelled = try await call("DELETE", "/v1/settings/agent-setup/claude/sign-in", as: far)
        XCTAssertEqual(claude(cancelled)["auth"] as? String, "signed_out", text(cancelled))
        try await expectLoginEnded("cancel")
        let late = try await call("POST", "/v1/redirects/\(relay)", as: far, ["url": "http://localhost:\(port)/callback?code=the-code&state=st1"])
        XCTAssertEqual(late.status, 409, text(late))
        XCTAssertEqual((try? String(contentsOf: requestFile, encoding: .utf8)) ?? "", "")
        try? FileManager.default.removeItem(at: pidFile)
        let again = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: far, ["relay": true])
        XCTAssertNotNil(again.json["redirect_id"] as? String, text(again))
        _ = try await call("DELETE", "/v1/settings/agent-setup/claude/sign-in", as: far)
        try await expectLoginEnded("second cancel")
    }

    func testAnExpiredClaudeRelayShowsTheReasonAndEndsTheProcess() async throws {
        let port = try freePort()
        attachClaude(try fakeClaude(login: listeningLogin(port: port)))
        h.controller.server!.redirects = RemoteRedirects(timeout: 0.3)
        let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: far, ["relay": true])
        XCTAssertNotNil(started.json["redirect_id"] as? String, text(started))
        let ended = try await until("failed") { self.claude($0)["auth"] as? String == "failed" }
        XCTAssertEqual(claude(ended)["auth_message"] as? String, "The sign-in was not finished in time.", text(ended))
        try await expectLoginEnded("expiry")
    }

    func testAServerAndAppOnOneComputerKeepClaudeCodesOwnBrowser() async throws {
        let port = try freePort()
        attachClaude(try fakeClaude(login: listeningLogin(port: port)))
        let started = try await call("POST", "/v1/settings/agent-setup/claude/sign-in", as: local, ["relay": true], far: false)
        XCTAssertEqual(started.status, 200, text(started))
        XCTAssertEqual(claude(started)["auth"] as? String, "signing_in")
        XCTAssertNil(started.json["redirect_id"])
        XCTAssertNil(started.json["url"])
        for _ in 0..<300 where loginPID == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        _ = try await call("DELETE", "/v1/settings/agent-setup/claude/sign-in", as: local, far: false)
        try await expectLoginEnded("one computer")
    }
}
