#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit

/// The model providers the built-in agent can use. Each one reads its API key from one environment variable, which ironpet sets
/// for the agent process only.
package enum BuiltinAgentProvider: String, CaseIterable, Identifiable, Sendable {
    case anthropic, openai, openrouter

    package var id: String { rawValue }

    package var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        case .openrouter: return "OpenRouter"
        }
    }

    /// The variable Pi reads the key from.
    package var environmentVariable: String {
        switch self {
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .openai: return "OPENAI_API_KEY"
        case .openrouter: return "OPENROUTER_API_KEY"
        }
    }

    package static let defaultProvider = BuiltinAgentProvider.anthropic

    /// Where users create an Anthropic Console API key (including monthly credits from Claude Max and Ultra plans).
    package static let anthropicKeysURL = URL(string: "https://platform.claude.com/settings/keys")!

    package static func resolve(_ raw: String?) -> BuiltinAgentProvider { raw.flatMap(Self.init(rawValue:)) ?? defaultProvider }
}

/// The built-in agent's API keys, kept in the secret store (service `ironpet.builtin-agent`, one account per provider). A key is
/// never written to `~/.ironpet`, to the agent's folder or to a log. It reaches the agent as an environment variable.
package struct BuiltinAgentKeys: Sendable {
    /// With `registry` a key is the one selected in Settings, API keys (or an older item that has not moved yet). Without it the key
    /// is the item of earlier versions, as on a host with no Settings.
    package init(store: SecretStore, registry: APIKeys? = nil) {
        self.store = store
        self.registry = registry
    }

    package static let service = "ironpet.builtin-agent"

    package var store: SecretStore
    package var registry: APIKeys?

    /// Keys that never find anything, for owners the app has not wired yet and for tests that need no key.
    package static var unsupported: BuiltinAgentKeys { BuiltinAgentKeys(store: UnsupportedSecretStore()) }

    package func load(_ provider: BuiltinAgentProvider) -> String? {
        if let registry { return registry.value(for: .builtin(provider)) }
        return store.text(service: Self.service, account: provider.rawValue)
    }

    package func isSet(_ provider: BuiltinAgentProvider) -> Bool { load(provider) != nil }

    /// Stores `key`, replacing any earlier one. A blank key removes it. Returns false when the store refused.
    @discardableResult
    package func save(_ key: String, for provider: BuiltinAgentProvider) -> Bool {
        if let registry { return registry.saveOnMain(key, for: .builtin(provider)) }
        return store.save(text: key, service: Self.service, account: provider.rawValue)
    }

    package func delete(_ provider: BuiltinAgentProvider) {
        if let registry { registry.clearOnMain(.builtin(provider)); return }
        try? store.delete(service: Self.service, account: provider.rawValue)
    }

    /// A key for display: its recognisable prefix (such as `sk-ant-`), bullets, then its last 4 characters. A key under 8
    /// characters shows only bullets, so a short key is never given away. The rest of the key never leaves this function.
    package static func masked(_ key: String) -> String {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let bullets = String(repeating: "\u{2022}", count: 8)
        guard key.count >= 8 else { return bullets }
        var prefix = ""
        for part in key.split(separator: "-", omittingEmptySubsequences: false).dropLast() {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isLetter }), prefix.count + part.count + 1 <= 8 else { break }
            prefix += part + "-"
        }
        if key.count < prefix.count + 8 { prefix = "" }
        return prefix + bullets + key.suffix(4)
    }

    /// The saved key for `provider` in display form, or nil when none is saved.
    package func maskedKey(_ provider: BuiltinAgentProvider) -> String? { load(provider).map(Self.masked) }
}

/// Why the built-in agent could not be downloaded or started. Every case says what happened and what the user can do.
package enum BuiltinAgentError: LocalizedError, Equatable {
    case offline(String)
    case server(String)
    case checksumMissing(String)
    case checksumMismatch
    case unpackFailed(String)
    case notInstalled
    case keyMissing(BuiltinAgentProvider)
    case chatGPTSignInRequired
    case chatGPTSignInExpired

    package var errorDescription: String? {
        switch self {
        case .offline(let why): return "ironpet could not reach GitHub to download the built-in agent (\(why)). Check your network connection, then try again, or pick another agent."
        case .server(let why): return "GitHub did not give ironpet the built-in agent: \(why). Try again in a few minutes."
        case .checksumMissing(let file): return "The release has no published checksum for \(file), so ironpet did not use the download. Try again later."
        case .checksumMismatch: return "The download did not match its published checksum, so ironpet refused it and deleted it. Try again."
        case .unpackFailed(let why): return "ironpet could not install the built-in agent: \(why)"
        case .notInstalled: return "The built-in agent is not downloaded yet."
        case .keyMissing(let provider): return "Add your \(provider.displayName) API key under Settings, General, Built-in agent."
        case .chatGPTSignInRequired: return "Sign in with ChatGPT under Settings, General, Built-in agent, or switch to an OpenAI API key."
        case .chatGPTSignInExpired: return "Your ChatGPT sign-in expired. Sign in again under Settings, General, Built-in agent."
        }
    }

    /// Network failures read as one message with the system's reason; everything else keeps its own words.
    package static func wrap(_ error: Error) -> BuiltinAgentError {
        if let known = error as? BuiltinAgentError { return known }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return .offline(url.localizedDescription)
            default: return .server(url.localizedDescription)
            }
        }
        return .unpackFailed(error.localizedDescription)
    }
}

/// How the app reaches the release files. The default uses `URLSession`; tests give it canned answers or a local server.
package protocol ReleaseFetcher: Sendable {
    func data(from url: URL) async throws -> Data
    /// Downloads to a temporary file and reports `(bytes so far, bytes expected)` while it runs. The caller deletes the file.
    func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL
}

package struct URLSessionFetcher: ReleaseFetcher {
    package init(configuration: URLSessionConfiguration = .default) { self.configuration = configuration }

    private let configuration: URLSessionConfiguration

    package func data(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        return data
    }

    package func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
        let handler = DownloadHandler(progress: progress)
        let session = URLSession(configuration: configuration, delegate: handler, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                handler.continuation = continuation
                let task = session.downloadTask(with: url)
                handler.task = task
                task.resume()
            }
        } onCancel: { handler.task?.cancel() }
    }

    fileprivate static func check(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw BuiltinAgentError.server("HTTP \(http.statusCode)")
        }
    }
}

/// Receives one download's progress and file. The delegate callbacks and the cancellation handler run on other threads, so the
/// fields they share sit behind `lock`.
private final class DownloadHandler: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    init(progress: @escaping @Sendable (Int64, Int64?) -> Void) { self.progress = progress }

    private let progress: @Sendable (Int64, Int64?) -> Void
    private let lock = NSLock()
    private var storedContinuation: CheckedContinuation<URL, Error>?
    private var storedTask: URLSessionTask?

    var continuation: CheckedContinuation<URL, Error>? {
        get { lock.withLock { storedContinuation } }
        set { lock.withLock { storedContinuation = newValue } }
    }

    var task: URLSessionTask? {
        get { lock.withLock { storedTask } }
        set { lock.withLock { storedTask = newValue } }
    }

    private func finish(_ result: Result<URL, Error>) {
        let pending = lock.withLock { () -> CheckedContinuation<URL, Error>? in
            defer { storedContinuation = nil }
            return storedContinuation
        }
        pending?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let response = downloadTask.response { try URLSessionFetcher.check(response) }
            // The system deletes `location` when this method returns, so move the file somewhere that stays.
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-download-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: location, to: kept)
            finish(.success(kept))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }
}

/// A Pi release for this Mac's chip.
package struct BuiltinAgentRelease: Equatable, Sendable {
    package init(tag: String, assetName: String, assetURL: URL, assetSize: Int64?, checksumsURL: URL) {
        self.tag = tag
        self.assetName = assetName
        self.assetURL = assetURL
        self.assetSize = assetSize
        self.checksumsURL = checksumsURL
    }

    package let tag: String
    package let assetName: String
    package let assetURL: URL
    package let assetSize: Int64?
    package let checksumsURL: URL
}

/// The built-in agent: Pi (github.com/badlogic/pi-mono), downloaded by ironpet into `~/.ironpet/agents/builtin` and run through
/// the same ACP adapter as a Pi the user installed. Its settings, sessions and keys are its own, never `~/.pi`.
package enum BuiltinAgent {
    /// The catalog id. Threads, agent records and automations store it like any other agent id.
    package static let id = "builtin"
    package static let name = "Built-in agent"
    package static let releaseAPI = URL(string: "https://api.github.com/repos/badlogic/pi-mono/releases/latest")!

    /// The runtime Pi's adapter needs when the Mac has no Node 20 or newer. `BunRuntime` downloads it.
    package static let runtimeSizeBytes: Int64 = 40_000_000

    /// The Pi release file for this computer: a tar.gz on a Mac and on Linux, a zip on Windows.
    package static var assetName: String {
        #if os(Windows)
        return "pi-windows-x64.zip"
        #elseif os(Linux)
        #if arch(arm64)
        return "pi-linux-arm64.tar.gz"
        #else
        return "pi-linux-x64.tar.gz"
        #endif
        #elseif arch(arm64)
        return "pi-darwin-arm64.tar.gz"
        #else
        return "pi-darwin-x64.tar.gz"
        #endif
    }

    /// The program's file name inside the unpacked release.
    package static var executableName: String {
        #if os(Windows)
        return "pi.exe"
        #else
        return "pi"
        #endif
    }

    // MARK: Folders

    /// `~/.ironpet/agents/builtin`. `IRONPET_ROOT` moves it with the rest of ironpet's data.
    package static var directory: URL { directoryOverride ?? Paths.root.appendingPathComponent("agents/builtin") }
    /// Tests point the agent at a temporary folder. Nothing else sets it.
    nonisolated(unsafe) package static var directoryOverride: URL? // Set only by tests, before they start work.
    /// The unpacked release, replaced as a whole on update.
    package static var installDirectory: URL { directory.appendingPathComponent("pi") }
    package static var executable: URL { installDirectory.appendingPathComponent(executableName) }
    /// The release tag of the unpacked build.
    package static var versionFile: URL { directory.appendingPathComponent("version") }
    /// When ironpet last asked GitHub for a newer release.
    package static var checkedFile: URL { directory.appendingPathComponent("checked") }
    /// Pi's session files (`PI_CODING_AGENT_SESSION_DIR`).
    package static var sessionsDirectory: URL { directory.appendingPathComponent("sessions") }
    /// Pi's settings folder (`PI_CODING_AGENT_DIR`) for the profile that has no caller and no scope.
    package static var configDirectory: URL { directory.appendingPathComponent("config") }

    package static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    package static var installedVersion: String? {
        guard isInstalled, let text = try? String(contentsOf: versionFile, encoding: .utf8) else { return nil }
        let tag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    /// The catalog entry. `command` is only a label: the program is always `executable`, whatever `chat.agentPrograms` holds.
    package static let agent = ACPAgent(id: id, name: name, command: "pi", args: [],
                                        helper: ACPAgent.Helper(adapter: "pi", pathVariable: "PI_ACP_PI_COMMAND"), builtin: true)

    /// The keys, set once at launch by the app. Until then no key is found.
    nonisolated(unsafe) package static var keys = BuiltinAgentKeys.unsupported // Written once at launch, before any chat starts.

    /// The provider the user picked in Settings.
    package static func provider(config: Config = Config.load().config) -> BuiltinAgentProvider {
        BuiltinAgentProvider.resolve(config.chat.builtinProvider)
    }

    /// How OpenAI authenticates when the built-in agent uses OpenAI.
    package static func openAIAuth(config: Config = Config.load().config) -> BuiltinOpenAIAuth {
        BuiltinOpenAIAuth.resolve(config.chat.builtinOpenAIAuth)
    }

    /// The Pi provider id for `settings.json`: `openai-codex` routes through OpenAI's ChatGPT subscription endpoint
    /// (`chatgpt.com/backend-api/codex/responses`), while `openai` uses the Platform API with an API key.
    package static func piProvider(for provider: BuiltinAgentProvider, openAIAuth: BuiltinOpenAIAuth = .apiKey) -> String {
        if provider == .openai && openAIAuth == .chatGPT { return "openai-codex" }
        return provider.rawValue
    }

    /// The child-process environment variable that carries the ChatGPT OAuth access token to Pi's `openai-codex` provider.
    /// `auth.json` holds only `"$IRONPET_OPENAI_CODEX_ACCESS_TOKEN"`, so the token itself never touches disk.
    package static let chatGPTTokenVariable = "IRONPET_OPENAI_CODEX_ACCESS_TOKEN"

    /// Synthetic `AuthMethod` id offered in the chat sign-in card when ChatGPT sign-in is missing or expired.
    package static let chatGPTAuthMethodID = "ironpet-chatgpt-signin"

    package static func chatGPTAuthMethod(detail: String = "Sign in with your ChatGPT Plus or Pro account.") -> AuthMethod {
        AuthMethod(json: [
            "id": chatGPTAuthMethodID,
            "name": "Sign in with ChatGPT",
            "description": detail,
            "type": "chatgpt",
        ])
    }

    // MARK: Launch

    /// The environment that keeps this agent apart from a Pi the user installed, plus the credential for the chosen provider.
    /// When `provider == .openai` and `openAIAuth == .chatGPT`, passes the refreshed ChatGPT OAuth access token via
    /// `IRONPET_OPENAI_CODEX_ACCESS_TOKEN` without touching `OPENAI_API_KEY` or writing any token to disk.
    package static func environment(provider: BuiltinAgentProvider, openAIAuth: BuiltinOpenAIAuth = .apiKey,
                                    keys: BuiltinAgentKeys, chatGPTCredential: ChatGPTCredential? = nil,
                                    configDirectory: URL, now: Date = Date()) throws -> [String: String] {
        var env: [String: String] = [
            "PI_CODING_AGENT_DIR": configDirectory.path,
            "PI_CODING_AGENT_SESSION_DIR": sessionsDirectory.path,
            // Pi checks its own version and updates itself over the network. ironpet updates the program, so Pi stays quiet.
            "PI_SKIP_VERSION_CHECK": "1",
        ]
        if provider == .openai && openAIAuth == .chatGPT {
            guard let credential = chatGPTCredential else { throw BuiltinAgentError.chatGPTSignInRequired }
            guard !credential.isExpired(now: now) else { throw BuiltinAgentError.chatGPTSignInExpired }
            env[chatGPTTokenVariable] = credential.accessToken
            return env
        }
        guard let key = keys.load(provider) else { throw BuiltinAgentError.keyMissing(provider) }
        env[provider.environmentVariable] = key
        return env
    }

    /// Writes the settings and MCP files for one launch and returns the folder to give Pi as `PI_CODING_AGENT_DIR`.
    ///
    /// Pi does not read the `mcpServers` an ACP client sends, so ironpet's own tools reach it through `mcp.json`. The file holds
    /// no secret. A launch whose servers carry a caller or scope (an automation, a job) gets a folder of its own, because Pi reads
    /// the file once per start and cannot see per-run values in its environment when they are empty.
    ///
    /// When `provider == .openai` and `openAIAuth == .chatGPT`, `settings.json` sets `defaultProvider` to `"openai-codex"` and
    /// `auth.json` maps `"openai-codex"` to `"$IRONPET_OPENAI_CODEX_ACCESS_TOKEN"` (an environment-variable reference, never a token).
    /// Switching back to API-key mode removes `auth.json` so Pi never sees a stale subscription entry.
    package static func prepareConfig(provider: BuiltinAgentProvider, openAIAuth: BuiltinOpenAIAuth = .apiKey,
                                      servers: [[String: Any]], root: URL? = nil) throws -> URL {
        let base = root ?? directory
        let mcp = mcpConfig(servers)
        let folder = mcp.profile.isEmpty ? base.appendingPathComponent("config") : base.appendingPathComponent("config-\(mcp.profile)")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        let defaultProvider = piProvider(for: provider, openAIAuth: openAIAuth)
        try writeIfChanged(JSONSerialization.data(withJSONObject: ["defaultProvider": defaultProvider], options: [.sortedKeys, .prettyPrinted]),
                           to: folder.appendingPathComponent("settings.json"))
        try writeIfChanged(JSONSerialization.data(withJSONObject: ["mcpServers": mcp.servers], options: [.sortedKeys, .prettyPrinted]),
                           to: folder.appendingPathComponent("mcp.json"))
        let authFile = folder.appendingPathComponent("auth.json")
        if provider == .openai && openAIAuth == .chatGPT {
            let authPayload: [String: Any] = [
                "openai-codex": [
                    "type": "api_key",
                    "key": "$\(chatGPTTokenVariable)",
                ],
            ]
            try writeIfChanged(JSONSerialization.data(withJSONObject: authPayload, options: [.sortedKeys, .prettyPrinted]), to: authFile)
        } else if fm.fileExists(atPath: authFile.path) {
            try? fm.removeItem(at: authFile)
        }
        return folder
    }

    /// Maps raw errors from Pi's `openai-codex` backend into clear user-facing messages when using Sign in with ChatGPT.
    /// Returns `(message, needsReauth)` or `nil` when the error is unrelated or API-key mode is active.
    package static func friendlyError(for raw: String, provider: BuiltinAgentProvider,
                                      openAIAuth: BuiltinOpenAIAuth) -> (message: String, needsReauth: Bool)? {
        guard provider == .openai && openAIAuth == .chatGPT else { return nil }
        let lower = raw.lowercased()
        let authSignals = [
            "401", "unauthorized", "token_expired", "token expired", "invalid_token", "invalid token",
            "invalid_grant", "refresh_token_reused", "failed to extract accountid",
            "no api key for provider: openai-codex", "authentication failed", "sign-in expired",
        ]
        if authSignals.contains(where: { lower.contains($0) }) {
            return ("Your ChatGPT sign-in expired or was revoked. Sign in again to continue.", true)
        }
        let limitSignals = [
            "429", "usage_limit", "usage limit", "rate_limit", "rate limit",
            "too many requests", "quota", "plan limit", "limit reached", "limit exceeded",
        ]
        if limitSignals.contains(where: { lower.contains($0) }) {
            return ("Your ChatGPT plan's usage limit has been reached. Wait for your limit to reset, or switch to an OpenAI API key under Settings, General, Built-in agent.", false)
        }
        return nil
    }

    /// ACP `mcpServers` entries (`name`, `command`, `args`, `env` as name and value pairs) in Pi's `mcp.json` shape, and a short
    /// profile name that is empty for a plain chat.
    package static func mcpConfig(_ servers: [[String: Any]]) -> (servers: [String: Any], profile: String) {
        var out: [String: Any] = [:]
        var distinct: [String] = []
        for server in servers {
            guard let name = server["name"] as? String, let command = server["command"] as? String else { continue }
            var entry: [String: Any] = ["command": command, "args": server["args"] as? [String] ?? []]
            var env: [String: String] = [:]
            for pair in server["env"] as? [[String: Any]] ?? [] {
                if let key = pair["name"] as? String, let value = pair["value"] as? String { env[key] = value }
            }
            if !env.isEmpty { entry["env"] = env }
            out[name] = entry
            // IRONPET_ROOT only moves the data folder, so it does not make a different profile.
            distinct += env.filter { $0.key != "IRONPET_ROOT" }.map { "\($0.key)=\($0.value)" }.sorted()
        }
        let profile = distinct.isEmpty ? "" : String(SHA256.hash(data: Data(distinct.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined().prefix(10))
        return (out, profile)
    }

    private static func writeIfChanged(_ data: Data, to url: URL) throws {
        if let existing = try? Data(contentsOf: url), existing == data { return }
        try data.write(to: url, options: .atomic)
    }

    // MARK: Release and install

    /// The latest Pi release and the asset for this Mac.
    package static func latestRelease(api: URL = releaseAPI, asset: String = assetName, fetcher: ReleaseFetcher = URLSessionFetcher()) async throws -> BuiltinAgentRelease {
        do {
            let data = try await fetcher.data(from: api)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]] else { throw BuiltinAgentError.server("the release list is not readable") }
            func url(_ name: String) -> (url: URL, size: Int64?)? {
                guard let entry = assets.first(where: { $0["name"] as? String == name }),
                      let text = entry["browser_download_url"] as? String, let url = URL(string: text) else { return nil }
                return (url, (entry["size"] as? NSNumber)?.int64Value)
            }
            guard let program = url(asset) else { throw BuiltinAgentError.server("release \(tag) has no \(asset)") }
            guard let sums = url("SHA256SUMS") else { throw BuiltinAgentError.checksumMissing(asset) }
            return BuiltinAgentRelease(tag: tag, assetName: asset, assetURL: program.url, assetSize: program.size, checksumsURL: sums.url)
        } catch {
            throw BuiltinAgentError.wrap(error)
        }
    }

    /// Bytes to download: the Pi release, plus the runtime when the Mac has no Node 20 or newer and no Bun from an earlier download.
    package static func downloadSize(of release: BuiltinAgentRelease, needsRuntime: Bool) -> Int64 {
        (release.assetSize ?? 50_000_000) + (needsRuntime ? runtimeSizeBytes : 0)
    }

    package static func sizeDescription(_ bytes: Int64) -> String {
        let megabytes = Int((Double(bytes) / 1_000_000).rounded())
        return megabytes >= 20 ? "about \(Int((Double(megabytes) / 10).rounded()) * 10) MB" : "\(megabytes) MB"
    }

    /// True when `ACPRuntime.resolve` finds nothing to run Pi's adapter with, so the install also downloads Bun.
    package static func needsRuntime(spawner: ProcessSpawner) -> Bool {
        ACPRuntime.resolve(adapter: "pi", spawner: spawner) == nil
    }

    /// The SHA-256 of a file, read in chunks so a 50 MB archive does not sit in memory.
    package static func sha256(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads `release`, checks it against the release's `SHA256SUMS`, unpacks it and replaces the installed build. Nothing in
    /// `directory` changes unless the checksum matches. `progress` gets the bytes of the Pi download so far and the total.
    package static func install(release: BuiltinAgentRelease, spawner: ProcessSpawner, directory: URL = BuiltinAgent.directory,
                                fetcher: ReleaseFetcher = URLSessionFetcher(),
                                progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws {
        do {
            let sums = String(decoding: try await fetcher.data(from: release.checksumsURL), as: UTF8.self)
            guard let expected = BunRuntime.expectedChecksum(in: sums, file: release.assetName) else {
                throw BuiltinAgentError.checksumMissing(release.assetName)
            }
            let archive = try await fetcher.file(from: release.assetURL, progress: progress)
            defer { try? FileManager.default.removeItem(at: archive) }
            guard try sha256(ofFile: archive) == expected else { throw BuiltinAgentError.checksumMismatch }
            try unpack(archive, tag: release.tag, into: directory, spawner: spawner)
        } catch {
            throw BuiltinAgentError.wrap(error)
        }
    }

    private static func unpack(_ archive: URL, tag: String, into directory: URL, spawner: ProcessSpawner) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("ironpet-builtin-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        #if os(Windows)
        // Windows 10 and later ship bsdtar as tar.exe, which also unpacks zip files.
        try run("tar.exe", ["-xf", archive.path, "-C", work.path], spawner: spawner)
        #else
        try run("/usr/bin/tar", ["-xzf", archive.path, "-C", work.path], spawner: spawner)
        #endif
        let unpacked = work.appendingPathComponent("pi")
        let program = unpacked.appendingPathComponent(executableName)
        guard fm.isExecutableFile(atPath: program.path) else { throw BuiltinAgentError.unpackFailed("the archive has no pi program") }
        // The checksum has passed, so the files are the release the Pi project published. Clear the quarantine flag so macOS
        // does not block the program the first time it runs.
        #if canImport(Darwin)
        _ = try? run("/usr/bin/xattr", ["-r", "-d", "com.apple.quarantine", unpacked.path], spawner: spawner)
        #endif
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("pi")
        let previous = directory.appendingPathComponent("pi.previous")
        try? fm.removeItem(at: previous)
        if fm.fileExists(atPath: target.path) { try fm.moveItem(at: target, to: previous) }
        do {
            try fm.moveItem(at: unpacked, to: target)
        } catch {
            // Put the working build back rather than leave the agent without a program.
            if fm.fileExists(atPath: previous.path) { try? fm.moveItem(at: previous, to: target) }
            throw error
        }
        try? fm.removeItem(at: previous)
        try Data(tag.utf8).write(to: directory.appendingPathComponent("version"), options: .atomic)
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], spawner: ProcessSpawner) throws -> String {
        let process = try spawner.spawn(ProcessSpec(executable: tool, arguments: args, error: .mergedIntoOutput))
        let data = process.output?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw BuiltinAgentError.unpackFailed(output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return output
    }

    // MARK: Updates

    /// How often ironpet asks GitHub whether Pi has a newer release.
    package static let updateInterval: TimeInterval = 24 * 3600

    package static func updateCheckDue(now: Date = Date(), directory: URL = BuiltinAgent.directory) -> Bool {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("checked"), encoding: .utf8), let last = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        return now.timeIntervalSince1970 - last >= updateInterval
    }

    /// True when `release` is a different tag than the installed one.
    package static func isNewer(_ release: BuiltinAgentRelease, than installed: String?) -> Bool { installed != release.tag }
}
