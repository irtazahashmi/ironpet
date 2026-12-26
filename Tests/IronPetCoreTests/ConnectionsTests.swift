@testable import IronPetKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore

/// Scenarios S1 to S8 of the MCP connections work. The network is a fake server and the local command is a small Python script, so no
/// test needs an account or the internet.
@MainActor
final class ConnectionsTests: XCTestCase {
    // MARK: Fake server

    /// An MCP server with OAuth in front of it. It records every request.
    private final class FakeServer: @unchecked Sendable { // everything is touched only under `lock`.
        private let lock = NSLock()
        private var log: [URLRequest] = []
        var host = "https://mcp.example.com"
        var protectedResourceAtPath = true
        var revocation = true
        var sse = false
        var sessions = false
        var failRevoke = false
        var tokenAccepted = "access-1"
        var dropSessionOnce = false
        private var sessionCounter = 0
        private var currentSession: String?

        var requests: [URLRequest] { lock.withLock { log } }
        func bodies(_ path: String) -> [[String: Any]] {
            requests.filter { $0.url?.path == path }.map { (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any] ?? [:] }
        }
        func form(_ request: URLRequest) -> [String: String] {
            var fields: [String: String] = [:]
            for pair in String(decoding: request.httpBody ?? Data(), as: UTF8.self).split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2 { fields[parts[0]] = parts[1].removingPercentEncoding }
            }
            return fields
        }

        func transport() -> MCPHTTPClient.Transport {
            { [self] request in lock.withLock { answer(request) } }
        }

        private func answer(_ request: URLRequest) -> MCPHTTPResponse {
            log.append(request)
            let path = request.url?.path ?? ""
            func json(_ object: [String: Any], _ status: Int = 200, headers: [String: String] = [:]) -> MCPHTTPResponse {
                MCPHTTPResponse(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), status: status, headers: headers)
            }
            switch path {
            case "/.well-known/oauth-protected-resource/mcp":
                return protectedResourceAtPath ? json(["authorization_servers": ["https://auth.example.com"]]) : json([:], 404)
            case "/.well-known/oauth-protected-resource": return json([:], 404)
            case "/.well-known/oauth-authorization-server":
                var metadata: [String: Any] = ["authorization_endpoint": "https://auth.example.com/authorize", "token_endpoint": "https://auth.example.com/token",
                                               "registration_endpoint": "https://auth.example.com/register"]
                if revocation { metadata["revocation_endpoint"] = "https://auth.example.com/revoke" }
                return request.url?.host == "auth.example.com" ? json(metadata) : json([:], 404)
            case "/register": return json(["client_id": "client-1"], 201)
            case "/token":
                let fields = form(request)
                if fields["grant_type"] == "refresh_token" { return json(["access_token": "access-2", "expires_in": 3600]) }
                return json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 3600])
            case "/revoke":
                return failRevoke ? json([:], 500) : MCPHTTPResponse(data: Data(), status: 200)
            case "/mcp": return mcp(request)
            default: return json([:], 404)
            }
        }

        private func mcp(_ request: URLRequest) -> MCPHTTPResponse {
            let auth = request.value(forHTTPHeaderField: "Authorization")
            if auth != "Bearer \(tokenAccepted)" && tokenAccepted != "" {
                return MCPHTTPResponse(data: Data(#"{"error":"unauthorized"}"#.utf8), status: 401)
            }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            let method = body["method"] as? String ?? ""
            var headers: [String: String] = [:]
            if method == "initialize", sessions { sessionCounter += 1; currentSession = "session-\(sessionCounter)"; headers["mcp-session-id"] = currentSession }
            if sessions, method != "initialize" {
                let sent = request.value(forHTTPHeaderField: "Mcp-Session-Id")
                if dropSessionOnce { dropSessionOnce = false; currentSession = nil }
                if sent == nil || sent != currentSession { return MCPHTTPResponse(data: Data(), status: 404) }
            }
            guard let id = body["id"] else { return MCPHTTPResponse(data: Data(), status: 202, headers: headers) }
            var result: [String: Any] = [:]
            switch method {
            case "initialize": result = ["protocolVersion": "2025-03-26", "capabilities": [:], "serverInfo": ["name": "fake", "version": "1"]]
            case "tools/list":
                let cursor = (body["params"] as? [String: Any])?["cursor"] as? String
                result = cursor == nil ? ["tools": [["name": "first", "description": "One", "inputSchema": ["type": "object"], "annotations": ["readOnlyHint": true]]], "nextCursor": "page2"]
                                       : ["tools": [["name": "second"]]]
            case "tools/call":
                let name = (body["params"] as? [String: Any])?["name"] as? String ?? ""
                result = ["content": [["type": "text", "text": "called \(name)"]], "isError": false]
            default: break
            }
            let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
            if sse {
                let note = #"data: {"jsonrpc":"2.0","method":"notifications/message","params":{}}"#
                headers["content-type"] = "text/event-stream"
                return MCPHTTPResponse(data: Data("event: message\n\(note)\n\nevent: message\ndata: \(String(decoding: data, as: UTF8.self))\n\n".utf8), status: 200, headers: headers)
            }
            return MCPHTTPResponse(data: data, status: 200, headers: headers)
        }
    }

    private let server = FakeServer()
    private let secretStore = InMemorySecretStore()
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    // Linux runs tearDown off the main actor, so the folder is a nonisolated constant.
    private nonisolated let temporary: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("connections-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    override func tearDown() { try? FileManager.default.removeItem(at: temporary) }

    private var catalog: ComposioCatalog {
        ComposioCatalog(json: #"[{"slug":"notion","name":"Notion","sign_in":"browser","order":0,"route":"direct","url":"https://mcp.example.com/mcp"},{"slug":"slack","name":"Slack","sign_in":"browser","order":1}]"#)
    }

    private func api(file: URL? = nil, composio: ComposioAPI? = nil) -> ConnectionsAPI {
        let clock = self.clock
        return ConnectionsAPI(store: ConnectionStore(file: file), secrets: ConnectionSecrets(store: secretStore), transport: server.transport(),
                              now: { [unowned self] in _ = clock; return self.clock }, catalog: catalog, composio: composio)
    }

    private var browser: ComposioAccount.Browser {
        ComposioAccount.Browser(redirect: { "http://127.0.0.1:5000/callback" }, authorize: { url in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "http://127.0.0.1:5000/callback?code=code-1&state=\(state)")!
        })
    }

    // MARK: S1

    func testSignInDiscoversRegistersAndExchangesWithTheServersURLAsResource() async throws {
        let connections = api()
        let connection = try await connections.connectDirect(app: "notion", browser: browser)
        let paths = server.requests.map { $0.url?.path ?? "" }
        XCTAssertEqual(paths, ["/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-authorization-server", "/register", "/token"])
        let token = try XCTUnwrap(server.requests.last)
        let fields = server.form(token)
        XCTAssertEqual(fields["resource"], "https://mcp.example.com/mcp")
        XCTAssertEqual(fields["client_id"], "client-1")
        XCTAssertEqual(fields["grant_type"], "authorization_code")
        XCTAssertEqual(MCPOAuth.challenge(for: try XCTUnwrap(fields["code_verifier"])).count, 43)
        let secret = try XCTUnwrap(ConnectionSecrets(store: secretStore).load(connection.id))
        XCTAssertEqual(secret.accessToken, "access-1")
        XCTAssertEqual(secret.refreshToken, "refresh-1")
        XCTAssertEqual(secret.expiresAt, clock.addingTimeInterval(3600))
        XCTAssertEqual(secret.clientID, "client-1")
        XCTAssertEqual(secret.tokenEndpoint?.absoluteString, "https://auth.example.com/token")
        XCTAssertEqual(secret.revocationEndpoint?.absoluteString, "https://auth.example.com/revoke")
        XCTAssertEqual(connection.route, .direct)
    }

    func testAuthorizationURLCarriesTheResource() async throws {
        let seen = ConnectionsTestBox<URL?>(nil)
        let browser = ComposioAccount.Browser(redirect: { "http://127.0.0.1:5000/callback" }, authorize: { url in
            seen.value = url
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "http://127.0.0.1:5000/callback?code=c&state=\(state)")!
        })
        _ = try await api().connectDirect(app: "notion", browser: browser)
        let items = URLComponents(url: try XCTUnwrap(seen.value), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "resource" }?.value, "https://mcp.example.com/mcp")
        XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
    }

    func testDiscoveryFallsBackToTheRootDocumentAndTheChallengeHeader() async throws {
        XCTAssertEqual(MCPOAuth.resourceMetadata(inChallenge: #"Bearer realm="x", resource_metadata="https://a.example/.well-known/oauth-protected-resource/x", error="invalid_token""#)?.absoluteString,
                       "https://a.example/.well-known/oauth-protected-resource/x")
        XCTAssertNil(MCPOAuth.resourceMetadata(inChallenge: "Bearer realm=\"OAuth\""))
        // No protected-resource document anywhere and no challenge hint: the authorization server is at the root, as Atlassian's is.
        server.protectedResourceAtPath = false
        let url = URL(string: "https://auth.example.com/mcp")!
        let oauth = MCPOAuth(resource: url, name: "Example", transport: server.transport())
        let endpoints = try await oauth.discover()
        XCTAssertEqual(endpoints.token.absoluteString, "https://auth.example.com/token")
    }

    // MARK: S2

    func testComposioSignInSendsTheSameRequestsAsBefore() async throws {
        // Composio's discovery asks for the root documents only.
        let composioServer = FakeServer()
        let plain = ComposioOAuth(transport: { request in
            let response = try await composioServer.transport()(request)
            return (response.data, response.status)
        })
        _ = try? await plain.discover()
        let urls = composioServer.requests.map { "\($0.httpMethod ?? "GET") \($0.url?.absoluteString ?? "") \($0.value(forHTTPHeaderField: "Accept") ?? "")" }
        XCTAssertEqual(urls, ["GET https://connect.composio.dev/.well-known/oauth-protected-resource application/json",
                              "GET https://connect.composio.dev/.well-known/oauth-authorization-server application/json"])
        let endpoints = ComposioOAuth.Endpoints(authorization: URL(string: "https://a/authorize")!, token: URL(string: "https://a/token")!)
        let url = plain.authorizationURL(endpoints: endpoints, clientID: "c", redirect: "r", challenge: "ch", state: "s")
        XCTAssertEqual(url.absoluteString, "https://a/authorize?response_type=code&client_id=c&redirect_uri=r&code_challenge=ch&code_challenge_method=S256&state=s&resource=https://connect.composio.dev/mcp")
        XCTAssertEqual(ComposioOAuth.mcpURL.absoluteString, "https://connect.composio.dev/mcp")
        XCTAssertThrowsError(try ComposioOAuth.code(from: URL(string: "http://x/?state=a")!, expectedState: "a")) {
            XCTAssertEqual(($0 as? ComposioOAuth.Failure)?.message, "Composio sent no sign-in code.")
        }
    }

    // MARK: S3

    func testAnExpiredTokenIsRenewedBeforeListingAndSurvivesARestart() async throws {
        let file = temporary.appendingPathComponent("connections.json")
        let first = api(file: file)
        let connection = try await first.connectDirect(app: "notion", browser: browser)
        clock = clock.addingTimeInterval(4000)
        server.tokenAccepted = "access-2"
        let tools = try await first.tools(of: connection.id)
        XCTAssertEqual(tools.map(\.name), ["first", "second"])
        XCTAssertEqual(tools.first?.readOnlyHint, true)
        XCTAssertEqual(server.requests.filter { $0.url?.path == "/token" }.count, 2, "one exchange and one renewal, no new sign-in")
        XCTAssertEqual(server.requests.filter { $0.url?.path == "/register" }.count, 1)
        // A restart: a new API reads the record from the file and the token from the secret store.
        let second = api(file: file)
        XCTAssertEqual(second.connections.map(\.id), [connection.id])
        let again = try await second.tools(of: connection.id)
        XCTAssertEqual(again.map(\.name), ["first", "second"])
        XCTAssertEqual(server.requests.filter { $0.url?.path == "/token" }.count, 2)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("access-"))
    }

    func testAFailedRenewalAfterA401AsksToSignInAgain() async throws {
        let connections = api()
        let connection = try await connections.connectDirect(app: "notion", browser: browser)
        server.tokenAccepted = "never"
        do { _ = try await connections.tools(of: connection.id); XCTFail("expected a failure") } catch {
            XCTAssertTrue(error.localizedDescription.contains("401") || error.localizedDescription.contains("Sign in again"), error.localizedDescription)
        }
    }

    // MARK: S4

    func testDisconnectRevokesAndDeletes() async throws {
        let file = temporary.appendingPathComponent("connections.json")
        let connections = api(file: file)
        let connection = try await connections.connectDirect(app: "notion", browser: browser)
        await connections.remove(connection.id)
        let revoke = try XCTUnwrap(server.requests.first { $0.url?.path == "/revoke" })
        XCTAssertEqual(server.form(revoke)["token"], "refresh-1")
        XCTAssertEqual(server.form(revoke)["client_id"], "client-1")
        XCTAssertNil(ConnectionSecrets(store: secretStore).load(connection.id))
        XCTAssertTrue(connections.connections.isEmpty)
        XCTAssertTrue(api(file: file).connections.isEmpty)
    }

    func testDisconnectStillDeletesWithoutARevocationEndpointOrWhenItFails() async throws {
        server.revocation = false
        let a = api()
        let one = try await a.connectDirect(app: "notion", browser: browser)
        await a.remove(one.id)
        XCTAssertFalse(server.requests.contains { $0.url?.path == "/revoke" })
        XCTAssertNil(ConnectionSecrets(store: secretStore).load(one.id))
        XCTAssertTrue(a.connections.isEmpty)

        server.revocation = true
        server.failRevoke = true
        let b = api()
        let two = try await b.connectDirect(app: "notion", browser: browser)
        await b.remove(two.id)
        XCTAssertTrue(server.requests.contains { $0.url?.path == "/revoke" })
        XCTAssertNil(ConnectionSecrets(store: secretStore).load(two.id))
        XCTAssertTrue(b.connections.isEmpty)
    }

    // MARK: S5

    func testCustomServersWithATokenAHeaderOrNothingListTools() async throws {
        server.tokenAccepted = "tok"
        let url = URL(string: "https://mcp.example.com/mcp")!
        let connections = api(file: temporary.appendingPathComponent("connections.json"))
        let viaToken = try await connections.test(.init(name: "T", url: url, auth: .token, token: "tok"), confirmed: false)
        XCTAssertEqual(viaToken.count, 2)
        XCTAssertEqual(server.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")

        let header = ConnectionsAPI.Draft(name: "H", url: url, auth: .header, headerName: "X-Api-Key", headerValue: "k-123")
        server.tokenAccepted = ""
        _ = try await connections.test(header, confirmed: false)
        XCTAssertEqual(server.requests.last?.value(forHTTPHeaderField: "X-Api-Key"), "k-123")
        _ = try await connections.test(.init(name: "N", url: url, auth: .none), confirmed: false)
        XCTAssertNil(server.requests.last?.value(forHTTPHeaderField: "Authorization"))

        let saved = try await connections.addCustom(header)
        let file = String(decoding: try Data(contentsOf: temporary.appendingPathComponent("connections.json")), as: UTF8.self)
        XCTAssertFalse(file.contains("k-123"), "the header value is in the secret store only")
        XCTAssertTrue(file.contains("X-Api-Key"))
        XCTAssertEqual(ConnectionSecrets(store: secretStore).load(saved.id)?.value, "k-123")
    }

    func testCustomServerErrorsNameWhatFailed() async throws {
        let connections = api()
        let url = URL(string: "https://mcp.example.com/mcp")!
        server.tokenAccepted = "right"
        do { _ = try await connections.test(.init(name: "Srv", url: url, auth: .token, token: "wrong"), confirmed: false); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("401"), error.localizedDescription) }
        do { _ = try await connections.test(.init(name: "Srv", url: URL(string: "https://mcp.example.com/other")!, auth: .none), confirmed: false); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("404"), error.localizedDescription) }
        let unreachable = ConnectionsAPI(store: ConnectionStore(), secrets: ConnectionSecrets(store: secretStore), transport: { _ in throw URLError(.cannotConnectToHost) })
        do { _ = try await unreachable.test(.init(name: "Srv", url: url, auth: .none), confirmed: false); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("could not reach Srv"), error.localizedDescription) }
        let notMCP = ConnectionsAPI(store: ConnectionStore(), secrets: ConnectionSecrets(store: secretStore),
                                    transport: { _ in MCPHTTPResponse(data: Data("<html>hi</html>".utf8), status: 200) })
        do { _ = try await notMCP.test(.init(name: "Srv", url: url, auth: .none), confirmed: false); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("not like an MCP server"), error.localizedDescription) }
        XCTAssertThrowsError(try ConnectionsAPI.validate(.init(name: "x", url: URL(string: "http://example.com/mcp")!)))
    }

    /// A fake MCP server that runs on every platform: a sh script on Mac and Linux (the Linux container has no python3), and a
    /// PowerShell script on Windows, which has no sh. Returns the command and its arguments, with `extra` after the script.
    private func fakeCommand(sh: String, powershell: String, extra: [String] = []) throws -> (command: String, arguments: [String]) {
        #if os(Windows)
        let path = temporary.appendingPathComponent("server-\(UUID().uuidString).ps1")
        try powershell.write(to: path, atomically: true, encoding: .utf8)
        return ("powershell", ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", path.path] + extra)
        #else
        let path = temporary.appendingPathComponent("server-\(UUID().uuidString).sh")
        try sh.write(to: path, atomically: true, encoding: .utf8)
        return ("/bin/sh", [path.path] + extra)
        #endif
    }

    /// A tiny MCP server. It answers each request that has an id. The tool's description is `$TINY_VALUE` and then the script's own
    /// arguments.
    private static let shServer = """
    while IFS= read -r line; do
      case "$line" in *'"id"'*) ;; *) continue ;; esac
      id=$(printf '%s' "$line" | sed 's/.*"id":\\([0-9][0-9]*\\).*/\\1/')
      case "$line" in
        *'"method":"initialize"'*) result='{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"tiny","version":"1"}}' ;;
        *'"method":"tools/list"'*) result="{\\"tools\\":[{\\"name\\":\\"env\\",\\"description\\":\\"$TINY_VALUE $*\\"}]}" ;;
        *) result='{}' ;;
      esac
      printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$result"
    done
    """

    private static let powershellServer = """
    while ($null -ne ($line = [Console]::In.ReadLine())) {
      if ($line -notmatch '"id":(\\d+)') { continue }
      $id = $Matches[1]
      if ($line -match '"method":"initialize"') { $result = '{"protocolVersion":"2025-03-26","capabilities":{},"serverInfo":{"name":"tiny","version":"1"}}' }
      elseif ($line -match '"method":"tools/list"') { $result = '{"tools":[{"name":"env","description":"' + $env:TINY_VALUE + ' ' + ($args -join ' ') + '"}]}' }
      else { $result = '{}' }
      [Console]::Out.WriteLine('{"jsonrpc":"2.0","id":' + $id + ',"result":' + $result + '}')
      [Console]::Out.Flush()
    }
    """

    func testALocalCommandListsToolsWithItsArgumentsAndEnvironment() async throws {
        let fake = try fakeCommand(sh: Self.shServer, powershell: Self.powershellServer, extra: ["extra-arg"])
        let connections = api(file: temporary.appendingPathComponent("connections.json"))
        let draft = ConnectionsAPI.Draft(name: "Tiny", command: fake.command, arguments: fake.arguments, environment: ["TINY_VALUE": "secret-42"])
        do { _ = try await connections.test(draft, confirmed: false); XCTFail("must not run unconfirmed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Confirm")) }
        let tools = try await connections.test(draft, confirmed: true)
        XCTAssertEqual(tools.map(\.name), ["env"])
        XCTAssertTrue(tools.first?.description?.hasPrefix("secret-42") == true)
        XCTAssertTrue(tools.first?.description?.hasSuffix("extra-arg") == true)

        let saved = try await connections.addCustom(draft)
        XCTAssertTrue(saved.deviceLocal)
        XCTAssertEqual(saved.environmentNames, ["TINY_VALUE"])
        let file = String(decoding: try Data(contentsOf: temporary.appendingPathComponent("connections.json")), as: UTF8.self)
        XCTAssertFalse(file.contains("secret-42"))
        XCTAssertEqual(ConnectionSecrets(store: secretStore).load(saved.id)?.environment, ["TINY_VALUE": "secret-42"])
        do { _ = try await connections.tools(of: saved.id); XCTFail("must not run unconfirmed") } catch {}
        let listed = try await connections.tools(of: saved.id, confirmed: true)
        XCTAssertEqual(listed.map(\.name), ["env"])
        await connections.remove(saved.id)
    }

    func testACommandThatExitsReportsItsStderrTail() async throws {
        let fake = try fakeCommand(sh: "echo 'boom: missing token' >&2\nexit 3\n",
                                   powershell: "[Console]::Error.WriteLine('boom: missing token')\nexit 3\n")
        let draft = ConnectionsAPI.Draft(name: "Bad", command: fake.command, arguments: fake.arguments)
        do { _ = try await api().test(draft, confirmed: true); XCTFail() } catch {
            XCTAssertTrue(error.localizedDescription.contains("exited with status 3"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("boom: missing token"), error.localizedDescription)
        }
        do { _ = try await api().test(.init(name: "Gone", command: "ironpet-no-such-command-xyz"), confirmed: true); XCTFail() } catch {
            XCTAssertTrue(error.localizedDescription.contains("was not found"), error.localizedDescription)
        }
    }

    func testWindowsSystemVariablesAreFoundInAnyCaseAndUserValuesReplaceThemWithoutDuplicates() {
        // Git Bash hands Windows programs these names in upper case.
        let found = MCPStdioClient.windowsSystemVariables(from: ["SYSTEMROOT": "C:\\Windows", "WINDIR": "C:\\Windows", "pathext": ".EXE", "Comspec": "cmd.exe", "OTHER": "x"])
        XCTAssertEqual(found, ["SystemRoot": "C:\\Windows", "windir": "C:\\Windows", "PATHEXT": ".EXE", "ComSpec": "cmd.exe"])
        let merged = MCPStdioClient.merged(["PATH": "/base", "HOME": "/h"], with: ["HOME": "/user", "TINY": "1"])
        XCTAssertEqual(merged, ["PATH": "/base", "HOME": "/user", "TINY": "1"])
        let base = MCPStdioClient.baseEnvironment(path: "/p", source: ["HOME": "/h", "USER": "u", "SECRET_TOKEN": "no"])
        XCTAssertNil(base["SECRET_TOKEN"], "nothing of the app's environment leaks in")
        XCTAssertEqual(base["HOME"], "/h")
    }

    func testStderrFromPowerShellLosesItsNULs() {
        let utf16 = Data("boom: failed".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        XCTAssertEqual(MCPStdioClient.text(fromStderr: utf16), "boom: failed")
        XCTAssertEqual(MCPStdioClient.text(fromStderr: Data("plain é".utf8)), "plain é")
    }

    // MARK: S6

    func testStreamableHTTPKeepsTheSessionAndReadsEventStreams() async throws {
        server.sessions = true
        server.sse = true
        server.tokenAccepted = ""
        let client = MCPHTTPClient(url: URL(string: "https://mcp.example.com/mcp")!, name: "Fake", transport: server.transport())
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["first", "second"])
        let result = try await client.callTool("first", ["a": 1])
        XCTAssertEqual(result, MCPToolResult(text: "called first", isError: false))
        XCTAssertEqual(client.sessionID, "session-1")
        let later = server.requests.filter { ($0.value(forHTTPHeaderField: "Mcp-Session-Id")) != nil }
        XCTAssertGreaterThanOrEqual(later.count, 3)
        XCTAssertTrue(later.allSatisfy { $0.value(forHTTPHeaderField: "Mcp-Session-Id") == "session-1" })
        XCTAssertNil(server.requests.first?.value(forHTTPHeaderField: "Mcp-Session-Id"), "the first request opens the session")
        XCTAssertEqual(server.bodies("/mcp").compactMap { $0["method"] as? String }.prefix(2), ["initialize", "notifications/initialized"])
    }

    func testA404WithASessionStartsANewSessionOnce() async throws {
        server.sessions = true
        server.tokenAccepted = ""
        let client = MCPHTTPClient(url: URL(string: "https://mcp.example.com/mcp")!, name: "Fake", transport: server.transport())
        _ = try await client.listTools()
        server.dropSessionOnce = true
        let result = try await client.callTool("second", [:])
        XCTAssertEqual(result.text, "called second")
        XCTAssertEqual(client.sessionID, "session-2")
        let initializes = server.bodies("/mcp").filter { $0["method"] as? String == "initialize" }.count
        XCTAssertEqual(initializes, 2)
    }

    // MARK: S7 and S8

    func testAnAppComposioReportsConnectedStaysOnComposio() async throws {
        let entry = catalog.entry("notion")
        XCTAssertEqual(ConnectionsAPI.effectiveRoute(entry: entry, hasDirectConnection: false, composioConnected: false), .direct)
        XCTAssertEqual(ConnectionsAPI.effectiveRoute(entry: entry, hasDirectConnection: false, composioConnected: true), .composio)
        XCTAssertEqual(ConnectionsAPI.effectiveRoute(entry: entry, hasDirectConnection: true, composioConnected: true), .direct)
        XCTAssertEqual(ConnectionsAPI.effectiveRoute(entry: catalog.entry("slack"), hasDirectConnection: false, composioConnected: false), .composio)
        XCTAssertEqual(ConnectionsAPI.effectiveRoute(entry: nil, hasDirectConnection: false, composioConnected: false), .composio)
    }

    func testTheStoreReportsComposioForNotionWhenComposioHasItConnected() async throws {
        let credentials = ComposioCredentialStore(store: secretStore)
        credentials.save(ComposioCredential(kind: .apiKey, secret: "ck"))
        let composio = ComposioAPI(store: credentials, transport: { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            func reply(_ result: [String: Any]) -> (Data, Int) { ((try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "result": result])) ?? Data(), 200) }
            guard body["method"] as? String == "tools/call" else { return reply([:]) }
            let answer = #"{"data":{"results":{"notion":{"toolkit":"notion","status":"active","accounts":[{"id":"n1","status":"active"}]}}}}"#
            return reply(["content": [["type": "text", "text": answer]], "isError": false])
        })
        await composio.loadCredential()
        let connections = api(composio: composio)
        XCTAssertEqual(connections.effectiveRoute(of: "notion"), .direct, "before Composio reports it")
        await composio.refreshApps()
        XCTAssertEqual(composio.apps.first { $0.slug == "notion" }?.connected, true)
        XCTAssertEqual(connections.effectiveRoute(of: "notion"), .composio)
    }

    func testCatalogEntryDecodesRouteAndURLWithDefaults() {
        let entries = catalog.entries
        XCTAssertEqual(entries.first { $0.slug == "notion" }?.route, .direct)
        XCTAssertEqual(entries.first { $0.slug == "notion" }?.url?.absoluteString, "https://mcp.example.com/mcp")
        XCTAssertEqual(entries.first { $0.slug == "slack" }?.route, .composio)
        XCTAssertNil(entries.first { $0.slug == "slack" }?.url)
        let shipped = ComposioCatalog.shared
        XCTAssertEqual(shipped.entry("notion")?.route, .direct)
        XCTAssertEqual(shipped.entry("jira")?.url, shipped.entry("confluence")?.url)
        XCTAssertEqual(shipped.entry("slack")?.route, .composio)
        XCTAssertEqual(shipped.entry("figma")?.route, .composio, "Figma refused client registration")
        for entry in shipped.entries where entry.route == .direct { XCTAssertEqual(entry.url?.scheme, "https", entry.slug) }
    }
}

private final class ConnectionsTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}
