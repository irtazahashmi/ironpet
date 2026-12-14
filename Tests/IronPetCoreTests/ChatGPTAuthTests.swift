import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetKit

final class ChatGPTAuthTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("chatgpt-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeJWT(payload: [String: Any]) -> String {
        let header = ChatGPTOAuth.base64URL(Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8))
        let body = ChatGPTOAuth.base64URL(try! JSONSerialization.data(withJSONObject: payload))
        return "\(header).\(body).signature"
    }

    // MARK: Config & Provider Routing

    func testBuiltinOpenAIAuthDefaultsToAPIKeyAndClampsUnknownValues() {
        XCTAssertEqual(BuiltinOpenAIAuth.resolve(nil), .apiKey)
        XCTAssertEqual(BuiltinOpenAIAuth.resolve("bogus"), .apiKey)
        XCTAssertEqual(BuiltinOpenAIAuth.resolve("chatgpt"), .chatGPT)
        XCTAssertEqual(BuiltinOpenAIAuth.resolve("apiKey"), .apiKey)

        XCTAssertEqual(BuiltinAgent.piProvider(for: .openai, openAIAuth: .apiKey), "openai")
        XCTAssertEqual(BuiltinAgent.piProvider(for: .openai, openAIAuth: .chatGPT), "openai-codex")
        XCTAssertEqual(BuiltinAgent.piProvider(for: .anthropic, openAIAuth: .chatGPT), "anthropic")
        XCTAssertEqual(BuiltinAgent.piProvider(for: .openrouter, openAIAuth: .chatGPT), "openrouter")
    }

    func testAnthropicKeysURLMatchesConsoleKeysPage() {
        XCTAssertEqual(BuiltinAgentProvider.anthropicKeysURL.absoluteString, "https://platform.claude.com/settings/keys")
    }

    // MARK: JWT Parsing & Keychain Store

    func testCredentialExtractsAccountIdAndEmailFromJWT() {
        let access = makeJWT(payload: [
            "https://api.openai.com/auth": ["chatgpt_account_id": "acct_12345"],
            "https://api.openai.com/profile": ["email": "alex@example.com"],
        ])
        XCTAssertEqual(ChatGPTCredential.extractAccountId(from: access), "acct_12345")
        XCTAssertEqual(ChatGPTCredential.extractEmail(from: access), "alex@example.com")

        let fallback = makeJWT(payload: ["email": "sam@example.com"])
        XCTAssertEqual(ChatGPTCredential.extractEmail(from: fallback), "sam@example.com")
        XCTAssertNil(ChatGPTCredential.extractAccountId(from: "not-a-jwt"))
    }

    func testCredentialStoreRoundTripsAndDeletesInSecretStore() {
        let secrets = InMemorySecretStore()
        let store = ChatGPTCredentialStore(store: secrets)
        XCTAssertNil(store.load())

        let cred = ChatGPTCredential(
            accessToken: "at_123",
            refreshToken: "rt_456",
            expiresAt: Date(timeIntervalSince1970: 2_000_000),
            accountId: "acct_1",
            account: "alex@example.com"
        )
        XCTAssertTrue(store.save(cred))
        XCTAssertEqual(store.load(), cred)

        store.delete()
        XCTAssertNil(store.load())
    }

    // MARK: OAuth PKCE, Callback & Token Exchange

    func testAuthorizationURLAndCallbackStateValidation() throws {
        let oauth = ChatGPTOAuth()
        let verifier = ChatGPTOAuth.verifier()
        let challenge = ChatGPTOAuth.challenge(for: verifier)
        let url = oauth.authorizationURL(challenge: challenge, state: "state-xyz")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["client_id"], ChatGPTOAuth.clientID)
        XCTAssertEqual(items["redirect_uri"], ChatGPTOAuth.redirectURI)
        XCTAssertEqual(items["code_challenge"], challenge)
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], "state-xyz")

        let okCallback = URL(string: "http://localhost:1455/auth/callback?code=auth_code_1&state=state-xyz")!
        XCTAssertEqual(try ChatGPTOAuth.code(from: okCallback, expectedState: "state-xyz"), "auth_code_1")

        let badState = URL(string: "http://localhost:1455/auth/callback?code=auth_code_1&state=wrong")!
        XCTAssertThrowsError(try ChatGPTOAuth.code(from: badState, expectedState: "state-xyz"))

        let errorCallback = URL(string: "http://localhost:1455/auth/callback?error=access_denied&error_description=User+cancelled")!
        XCTAssertThrowsError(try ChatGPTOAuth.code(from: errorCallback, expectedState: "state-xyz"))
    }

    // MARK: ChatGPTAccount Lifecycle & Refresh

    @MainActor
    func testSignInExchangesCodeStoresInKeychainAndSignOutClearsIt() async {
        let secrets = InMemorySecretStore()
        let store = ChatGPTCredentialStore(store: secrets)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let jwt = makeJWT(payload: [
            "https://api.openai.com/auth": ["chatgpt_account_id": "acct_abc"],
            "email": "alex@example.com",
        ])
        let account = ChatGPTAccount(
            store: store,
            transport: { request in
                XCTAssertEqual(request.url, ChatGPTOAuth.tokenURL)
                let body = try JSONSerialization.data(withJSONObject: [
                    "access_token": jwt,
                    "refresh_token": "rt_initial",
                    "expires_in": 3600,
                ])
                return (body, 200)
            },
            now: { now }
        )

        let browser = ChatGPTAccount.Browser(
            redirect: { ChatGPTOAuth.redirectURI },
            authorize: { authURL in
                let state = URLComponents(url: authURL, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "state" })?.value ?? ""
                return URL(string: "\(ChatGPTOAuth.redirectURI)?code=code_ok&state=\(state)")!
            }
        )

        let ok = await account.signIn(browser: browser)
        XCTAssertTrue(ok)
        XCTAssertEqual(account.state, .signedIn(account: "alex@example.com"))
        XCTAssertEqual(store.load()?.accessToken, jwt)
        XCTAssertEqual(store.load()?.refreshToken, "rt_initial")

        account.signOut()
        XCTAssertEqual(account.state, .signedOut)
        XCTAssertNil(store.load())
    }

    @MainActor
    func testRenewIfNeededRefreshesExpiredTokenAndMarksExpiredOnRejection() async {
        let secrets = InMemorySecretStore()
        let store = ChatGPTCredentialStore(store: secrets)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let expired = ChatGPTCredential(
            accessToken: "old_access",
            refreshToken: "rt_1",
            expiresAt: now.addingTimeInterval(-60),
            accountId: "acct_1",
            account: "alex@example.com"
        )
        store.save(expired)

        // Successful refresh
        let account = ChatGPTAccount(
            store: store,
            transport: { _ in
                let body = try JSONSerialization.data(withJSONObject: [
                    "access_token": "new_access",
                    "refresh_token": "rt_2",
                    "expires_in": 7200,
                ])
                return (body, 200)
            },
            now: { now }
        )
        let renewed = await account.renewIfNeeded()
        XCTAssertEqual(renewed?.accessToken, "new_access")
        XCTAssertEqual(renewed?.refreshToken, "rt_2")
        XCTAssertEqual(store.load()?.accessToken, "new_access")
        XCTAssertEqual(account.state, .signedIn(account: "alex@example.com"))

        // Rejected refresh marks account expired
        let failingStore = ChatGPTCredentialStore(store: InMemorySecretStore())
        failingStore.save(expired)
        let failing = ChatGPTAccount(
            store: failingStore,
            transport: { _ in
                let body = Data(#"{"error":"invalid_grant","error_description":"Refresh token revoked"}"#.utf8)
                return (body, 401)
            },
            now: { now }
        )
        let result = await failing.renewIfNeeded()
        XCTAssertNil(result)
        XCTAssertEqual(failing.state, .expired(account: "alex@example.com"))
        XCTAssertNotNil(failing.error)
    }

    // MARK: BuiltinAgent Config, Environment & Friendly Errors

    func testPrepareConfigAndEnvironmentKeepChatGPTTokenOffDisk() throws {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cred = ChatGPTCredential(
            accessToken: "secret_oauth_token_value",
            refreshToken: "rt_secret",
            expiresAt: now.addingTimeInterval(3600),
            accountId: "acct_1",
            account: "alex@example.com"
        )

        let folder = try BuiltinAgent.prepareConfig(provider: .openai, openAIAuth: .chatGPT, servers: [], root: dir)
        let settings = try String(contentsOf: folder.appendingPathComponent("settings.json"), encoding: .utf8)
        let auth = try String(contentsOf: folder.appendingPathComponent("auth.json"), encoding: .utf8)
        XCTAssertTrue(settings.contains("openai-codex"))
        XCTAssertTrue(auth.contains("$\(BuiltinAgent.chatGPTTokenVariable)"))
        XCTAssertFalse(auth.contains("secret_oauth_token_value"), "OAuth token must never be written to disk")

        let env = try BuiltinAgent.environment(
            provider: .openai,
            openAIAuth: .chatGPT,
            keys: keys,
            chatGPTCredential: cred,
            configDirectory: folder,
            now: now
        )
        XCTAssertEqual(env[BuiltinAgent.chatGPTTokenVariable], "secret_oauth_token_value")
        XCTAssertNil(env["OPENAI_API_KEY"])

        // Switching back to API key removes auth.json so Pi never sees a stale subscription entry.
        _ = try BuiltinAgent.prepareConfig(provider: .openai, openAIAuth: .apiKey, servers: [], root: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("auth.json").path))
    }

    func testEnvironmentThrowsSpecificErrorsWhenChatGPTMissingOrExpired() throws {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertThrowsError(try BuiltinAgent.environment(provider: .openai, openAIAuth: .chatGPT, keys: keys, chatGPTCredential: nil, configDirectory: dir, now: now)) { error in
            XCTAssertEqual(error as? BuiltinAgentError, .chatGPTSignInRequired)
        }
        let expired = ChatGPTCredential(accessToken: "a", refreshToken: "r", expiresAt: now.addingTimeInterval(-10))
        XCTAssertThrowsError(try BuiltinAgent.environment(provider: .openai, openAIAuth: .chatGPT, keys: keys, chatGPTCredential: expired, configDirectory: dir, now: now)) { error in
            XCTAssertEqual(error as? BuiltinAgentError, .chatGPTSignInExpired)
        }
    }

    func testFriendlyErrorClassifiesExpiredSignInAndUsageLimits() {
        let expired = BuiltinAgent.friendlyError(for: "HTTP 401 Unauthorized: token_expired", provider: .openai, openAIAuth: .chatGPT)
        XCTAssertEqual(expired?.needsReauth, true)

        let limit = BuiltinAgent.friendlyError(for: "429 Too Many Requests: usage_limit_reached", provider: .openai, openAIAuth: .chatGPT)
        XCTAssertEqual(limit?.needsReauth, false)
        XCTAssertTrue(limit?.message.contains("usage limit") ?? false)

        // API key mode is untouched.
        XCTAssertNil(BuiltinAgent.friendlyError(for: "HTTP 401 Unauthorized", provider: .openai, openAIAuth: .apiKey))
    }
}
