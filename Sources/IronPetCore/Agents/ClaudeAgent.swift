#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why Claude Code could not be downloaded, installed or signed in. Every case says what happened and what the user can do.
package enum ClaudeAgentError: LocalizedError, Equatable {
    case offline(String)
    case server(String)
    case invalidVersion(String)
    case checksumMissing(String)
    case checksumMismatch
    case installFailed(String)
    case notInstalled
    case signInFailed(String)
    case signInTimedOut
    case signInCancelled

    package var errorDescription: String? {
        switch self {
        case .offline(let why):
            return "ironpet could not reach downloads.claude.ai to download Claude Code (\(why)). Check your network connection, then try again."
        case .server(let why):
            return "Anthropic's download server did not give ironpet Claude Code: \(why). Try again in a few minutes."
        case .invalidVersion(let raw):
            return "The download server returned an unexpected version (\(raw)), so ironpet stopped."
        case .checksumMissing(let platform):
            return "The release manifest has no valid SHA-256 checksum for \(platform), so ironpet did not use the download. Try again later."
        case .checksumMismatch:
            return "The Claude Code download did not match its published SHA-256 checksum, so ironpet refused it and deleted it. Try again."
        case .installFailed(let why):
            return "ironpet could not install Claude Code: \(why)"
        case .notInstalled:
            return "Claude Code is not installed yet."
        case .signInFailed(let why):
            return why.isEmpty ? "Claude sign-in did not finish. Try again, or use Sign in in Terminal." : "Claude sign-in failed: \(why)"
        case .signInTimedOut:
            return "Claude sign-in timed out waiting for the browser. Try again, or use Sign in in Terminal."
        case .signInCancelled:
            return "Claude sign-in was cancelled."
        }
    }

    package static func wrap(_ error: Error) -> ClaudeAgentError {
        if let known = error as? ClaudeAgentError { return known }
        if let builtin = error as? BuiltinAgentError {
            switch builtin {
            case .offline(let why): return .offline(why)
            case .server(let why): return .server(why)
            case .checksumMissing(let what): return .checksumMissing(what)
            case .checksumMismatch: return .checksumMismatch
            case .unpackFailed(let why): return .installFailed(why)
            case .notInstalled: return .notInstalled
            case .keyMissing, .chatGPTSignInRequired, .chatGPTSignInExpired:
                return .installFailed(builtin.localizedDescription)
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return .offline(url.localizedDescription)
            default: return .server(url.localizedDescription)
            }
        }
        return .installFailed(error.localizedDescription)
    }
}

/// A Claude Code native release for this Mac's chip, read from Anthropic's `manifest.json`.
package struct ClaudeAgentRelease: Equatable, Sendable {
    package init(version: String, platform: String, binaryURL: URL, checksum: String, size: Int64?) {
        self.version = version
        self.platform = platform
        self.binaryURL = binaryURL
        self.checksum = checksum
        self.size = size
    }

    package let version: String
    package let platform: String
    package let binaryURL: URL
    package let checksum: String
    package let size: Int64?
}

/// IronPet-managed Claude Code binary (`~/.ironpet/agents/claude/claude`), downloaded on request from Anthropic's official
/// release server (`downloads.claude.ai/claude-code-releases`) and verified against its published SHA-256 manifest.
/// A `claude` the user already installed on PATH or set in `chat.agentPrograms` always takes precedence over this copy.
package enum ClaudeAgent {
    package static let id = "claude"
    package static let name = "Claude Code"
    package static let releaseBaseURL = URL(string: "https://downloads.claude.ai/claude-code-releases")!
    package static let claudeDesktopAppPath = "/Applications/Claude.app"

    /// The runtime the Claude adapter needs when the Mac has no Node 22 or newer. `BunRuntime` downloads it.
    package static let runtimeSizeBytes: Int64 = BuiltinAgent.runtimeSizeBytes

    package static var platform: String {
        #if arch(arm64)
        return "darwin-arm64"
        #else
        return "darwin-x64"
        #endif
    }

    // MARK: Detection & Folders

    /// Tests set this to simulate whether Claude Desktop is installed without touching `/Applications`.
    nonisolated(unsafe) package static var claudeDesktopOverride: Bool? // Set only by tests, before they start work.

    package static var hasClaudeDesktop: Bool {
        claudeDesktopOverride ?? FileManager.default.fileExists(atPath: claudeDesktopAppPath)
    }

    /// `~/.ironpet/agents/claude`. `IRONPET_ROOT` moves it with the rest of ironpet's data.
    package static var directory: URL { directoryOverride ?? Paths.root.appendingPathComponent("agents/claude") }
    /// Tests point the agent at a temporary folder. Nothing else sets it.
    nonisolated(unsafe) package static var directoryOverride: URL? // Set only by tests, before they start work.
    /// The managed binary's file name. Windows runs a program by its extension, so it is `claude.exe` there.
    package static var executableName: String {
        #if os(Windows)
        return "claude.exe"
        #else
        return "claude"
        #endif
    }
    package static var executable: URL { directory.appendingPathComponent(executableName) }
    package static var versionFile: URL { directory.appendingPathComponent("version") }
    package static var checkedFile: URL { directory.appendingPathComponent("checked") }

    package static var isInstalled: Bool { isInstalled(in: directory) }

    package static func isInstalled(in directory: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent(executableName).path)
    }

    package static var installedVersion: String? { installedVersion(in: directory) }

    package static func installedVersion(in directory: URL) -> String? {
        guard isInstalled(in: directory),
              let text = try? String(contentsOf: directory.appendingPathComponent("version"), encoding: .utf8) else { return nil }
        let tag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return tag.isEmpty ? nil : tag
    }

    /// The user's own `claude` on PATH or configured in `chat.agentPrograms`, ignoring IronPet's managed copy.
    package static func userExecutable(programs: [String: String] = Config.load().config.chat.agentPrograms,
                                       path: String = LoginShell.path) -> URL? {
        if let configured = ACPAgent.configuredProgram(for: id, programs: programs) {
            return LoginShell.find(configured, path: path)
        }
        return LoginShell.find("claude", path: path)
    }

    /// Any usable `claude` executable: the user's own first, then IronPet's managed download.
    package static func resolvedExecutable(programs: [String: String] = Config.load().config.chat.agentPrograms,
                                           path: String = LoginShell.path) -> URL? {
        if let configured = ACPAgent.configuredProgram(for: id, programs: programs) {
            return LoginShell.find(configured, path: path)
        }
        if let onPath = LoginShell.find("claude", path: path) { return onPath }
        return isInstalled ? executable : nil
    }

    // MARK: Validation

    /// Matches semver tags like `2.1.332` or `2.1.332-beta.1` and rejects HTML error pages or path traversal.
    package static func isValidVersion(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.contains("..") else { return false }
        return trimmed.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9._-]+)?$"#, options: .regularExpression) != nil
    }

    /// Matches a 64-character hexadecimal SHA-256 digest.
    package static func isValidChecksum(_ raw: String) -> Bool {
        raw.count == 64 && raw.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
        }
    }

    // MARK: Release & Install

    /// Reads the latest `stable` version and its `manifest.json` entry for `platform`.
    package static func latestRelease(baseURL: URL = releaseBaseURL, platform: String = ClaudeAgent.platform,
                                      fetcher: ReleaseFetcher = URLSessionFetcher()) async throws -> ClaudeAgentRelease {
        do {
            let versionData = try await fetcher.data(from: baseURL.appendingPathComponent("stable"))
            let version = String(decoding: versionData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidVersion(version) else {
                let snippet = String(version.prefix(40))
                throw ClaudeAgentError.invalidVersion(snippet.isEmpty ? "empty" : snippet)
            }
            let manifestURL = baseURL.appendingPathComponent(version).appendingPathComponent("manifest.json")
            let manifestData = try await fetcher.data(from: manifestURL)
            guard let json = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
                  let platforms = json["platforms"] as? [String: Any],
                  let entry = platforms[platform] as? [String: Any] else {
                throw ClaudeAgentError.checksumMissing(platform)
            }
            guard let rawChecksum = entry["checksum"] as? String, isValidChecksum(rawChecksum) else {
                throw ClaudeAgentError.checksumMissing(platform)
            }
            let binaryName = (entry["binary"] as? String) ?? "claude"
            guard !binaryName.isEmpty, !binaryName.contains("/"), !binaryName.contains("..") else {
                throw ClaudeAgentError.server("manifest named an invalid binary")
            }
            let size = (entry["size"] as? NSNumber)?.int64Value
            let binaryURL = baseURL.appendingPathComponent(version).appendingPathComponent(platform).appendingPathComponent(binaryName)
            return ClaudeAgentRelease(version: version, platform: platform, binaryURL: binaryURL, checksum: rawChecksum.lowercased(), size: size)
        } catch {
            throw ClaudeAgentError.wrap(error)
        }
    }

    package static func downloadSize(of release: ClaudeAgentRelease, needsRuntime: Bool) -> Int64 {
        (release.size ?? 385_000_000) + (needsRuntime ? runtimeSizeBytes : 0)
    }

    package static func sizeDescription(_ bytes: Int64) -> String { BuiltinAgent.sizeDescription(bytes) }

    package static func needsRuntime(spawner: ProcessSpawner) -> Bool {
        ACPRuntime.resolve(adapter: "claude", spawner: spawner) == nil
    }

    /// Downloads `release`, verifies its SHA-256 against `release.checksum`, and atomically swaps it into `directory`.
    /// Nothing in `directory` changes unless the checksum matches.
    package static func install(release: ClaudeAgentRelease, spawner: ProcessSpawner, directory: URL = ClaudeAgent.directory,
                                fetcher: ReleaseFetcher = URLSessionFetcher(),
                                progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws {
        do {
            guard isValidChecksum(release.checksum) else { throw ClaudeAgentError.checksumMissing(release.platform) }
            let expected = release.checksum.lowercased()
            let downloaded = try await fetcher.file(from: release.binaryURL, progress: progress)
            defer { try? FileManager.default.removeItem(at: downloaded) }
            // A cancelled download places nothing, even when the fetcher finished the file first.
            try Task.checkCancellation()
            guard try BuiltinAgent.sha256(ofFile: downloaded) == expected else { throw ClaudeAgentError.checksumMismatch }
            try place(downloaded, version: release.version, into: directory, spawner: spawner)
        } catch {
            throw ClaudeAgentError.wrap(error)
        }
    }

    private static func place(_ downloaded: URL, version: String, into directory: URL, spawner: ProcessSpawner) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent("\(executableName).staging-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: downloaded, to: staged)
        #if !os(Windows)
        // Windows has no executable bit: the `.exe` extension makes the file runnable.
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        #endif
        // The checksum has passed, so the binary is the release Anthropic published. Clear quarantine so macOS does not block it.
        #if canImport(Darwin)
        _ = try? run("/usr/bin/xattr", ["-d", "com.apple.quarantine", staged.path], spawner: spawner)
        #endif
        let target = directory.appendingPathComponent(executableName)
        let previous = directory.appendingPathComponent("\(executableName).previous")
        try? fm.removeItem(at: previous)
        if fm.fileExists(atPath: target.path) { try fm.moveItem(at: target, to: previous) }
        do {
            try fm.moveItem(at: staged, to: target)
        } catch {
            if fm.fileExists(atPath: previous.path) { try? fm.moveItem(at: previous, to: target) }
            throw error
        }
        try? fm.removeItem(at: previous)
        try Data(version.utf8).write(to: directory.appendingPathComponent("version"), options: .atomic)
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], spawner: ProcessSpawner) throws -> String {
        let process = try spawner.spawn(ProcessSpec(executable: tool, arguments: args, error: .mergedIntoOutput))
        let data = process.output?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw ClaudeAgentError.installFailed(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }

    // MARK: Updates

    package static let updateInterval: TimeInterval = BuiltinAgent.updateInterval

    package static func updateCheckDue(now: Date = Date(), directory: URL = ClaudeAgent.directory) -> Bool {
        guard let text = try? String(contentsOf: directory.appendingPathComponent("checked"), encoding: .utf8),
              let last = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        return now.timeIntervalSince1970 - last >= updateInterval
    }

    package static func isNewer(_ release: ClaudeAgentRelease, than installed: String?) -> Bool { installed != release.version }
}

/// The sign-in state reported by `claude auth status --json`.
package enum ClaudeAuthStatus: Equatable, Sendable {
    case signedOut
    case subscription(label: String, email: String?)
    case apiKey(detail: String?)
    case external(label: String)
    case unknown

    package var isSignedIn: Bool {
        switch self {
        case .subscription, .apiKey, .external: return true
        case .signedOut, .unknown: return false
        }
    }

    /// Short description shown in onboarding and Settings.
    package var displaySummary: String {
        switch self {
        case .signedOut: return "Not signed in"
        case .subscription(let label, let email):
            if let email, !email.isEmpty { return "\(label) (\(email))" }
            return label
        case .apiKey(let detail):
            if let detail, !detail.isEmpty { return "Anthropic API key (\(detail))" }
            return "Anthropic API key"
        case .external(let label): return label
        case .unknown: return "Sign-in status unknown"
        }
    }

    /// Parses the JSON output of `claude auth status --json`. Mirrors `claude-agent-acp`'s precedence rules:
    /// external cloud backends first, then API key sources, then Claude subscription plans.
    package static func parse(jsonData: Data) -> ClaudeAuthStatus {
        guard let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let loggedIn = json["loggedIn"] as? Bool else {
            return .unknown
        }
        let apiProvider = nonEmpty(json["apiProvider"] as? String)
        let apiKeySource = nonEmpty(json["apiKeySource"] as? String)
        let subscriptionType = nonEmpty(json["subscriptionType"] as? String)
        let planTier = nonEmpty(json["planTier"] as? String)
        let email = nonEmpty(json["email"] as? String)

        if let provider = apiProvider, provider != "firstParty" {
            return .external(label: externalProviderLabels[provider] ?? provider)
        }
        if !loggedIn && apiKeySource == nil {
            return .signedOut
        }
        if let source = apiKeySource {
            return .apiKey(detail: apiKeySourceLabels[source] ?? source)
        }
        if let subscription = subscriptionType {
            return .subscription(label: planLabel(subscription, tier: planTier), email: email)
        }
        if loggedIn {
            return .subscription(label: "Claude subscription", email: email)
        }
        return .signedOut
    }

    private static let externalProviderLabels: [String: String] = [
        "bedrock": "AWS Bedrock",
        "vertex": "Google Vertex AI",
        "foundry": "Azure AI Foundry",
        "anthropicAws": "Anthropic on AWS",
        "anthropicGoogleCloud": "Anthropic on Google Cloud",
        "mantle": "Mantle",
    ]

    private static let apiKeySourceLabels: [String: String] = [
        "apiKeyHelper": "API key helper",
        "env": "env",
        "ANTHROPIC_API_KEY": "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN": "ANTHROPIC_AUTH_TOKEN",
    ]

    private static func planLabel(_ plan: String, tier: String?) -> String {
        let titled = plan.split(separator: " ").map { word in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        let label = titled.lowercased().hasPrefix("claude") ? titled : "Claude \(titled)"
        if label.lowercased() == "claude max", tier == "max_20x" { return "Claude Ultra" }
        return label
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Runs `claude auth status`, `claude auth login --claudeai` and `claude auth logout` on a GCD queue so blocking pipe
/// reads and process waits never pin Swift's cooperative thread pool.
package enum ClaudeAuth {
    /// Checks whether the Claude CLI at `executable` is currently signed in. Returns `.unknown` on timeout or launch error.
    package static func status(executable: URL, spawner: ProcessSpawner, timeout: TimeInterval = 5) async -> ClaudeAuthStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let env = LoginShell.environment()
                guard let process = try? spawner.spawn(ProcessSpec(
                    executable: executable.path,
                    arguments: ["auth", "status", "--json"],
                    environment: env,
                    input: .null,
                    output: .pipe,
                    error: .null,
                    ownProcessGroup: true
                )) else {
                    continuation.resume(returning: .unknown)
                    return
                }
                let finished = DispatchSemaphore(value: 0)
                let timer = Thread {
                    if finished.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
                        process.signalGroup(SIGKILL)
                    }
                }
                timer.start()
                let data = process.output?.readDataToEndOfFile() ?? Data()
                process.waitUntilExit()
                finished.signal()
                continuation.resume(returning: ClaudeAuthStatus.parse(jsonData: data))
            }
        }
    }

    /// Runs `claude auth login --claudeai`, which opens the user's browser for Claude subscription OAuth and exits when done.
    /// Cancelling the surrounding Swift Task terminates the child process group (SIGTERM, then SIGKILL after 0.5 s).
    /// `onOutput`, when given, gets every complete line the command has printed so far (without terminal escapes) each time it prints more, so a
    /// caller can read the sign-in address while the command waits for the browser.
    package static func signIn(executable: URL, spawner: ProcessSpawner, timeout: TimeInterval = 300,
                               onOutput: (@Sendable (String) -> Void)? = nil) async throws -> ClaudeAuthStatus {
        let holder = ActiveProcess()
        return try await withTaskCancellationHandler {
            let (exit, output) = try await runInteractive(executable: executable, arguments: ["auth", "login", "--claudeai"],
                                                          spawner: spawner, timeout: timeout, holder: holder, onOutput: onOutput)
            if Task.isCancelled { throw ClaudeAgentError.signInCancelled }
            guard case .code(0) = exit else {
                let message = stripANSI(output).trimmingCharacters(in: .whitespacesAndNewlines)
                throw ClaudeAgentError.signInFailed(message)
            }
            let current = await status(executable: executable, spawner: spawner)
            if current.isSignedIn { return current }
            if case .signedOut = current {
                throw ClaudeAgentError.signInFailed("Claude Code reported that sign-in did not complete.")
            }
            // Older or unexpected `claude auth status --json` shapes fall back to a generic signed-in label once login exited 0.
            return .subscription(label: "Claude subscription", email: nil)
        } onCancel: {
            holder.cancel()
        }
    }

    /// Runs `claude auth logout` to clear Claude Code's stored sign-in.
    package static func signOut(executable: URL, spawner: ProcessSpawner, timeout: TimeInterval = 15) async throws {
        let holder = ActiveProcess()
        let (exit, output) = try await runInteractive(executable: executable, arguments: ["auth", "logout"],
                                                      spawner: spawner, timeout: timeout, holder: holder)
        guard case .code(0) = exit else {
            let message = stripANSI(output).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClaudeAgentError.signInFailed(message.isEmpty ? "Could not sign out of Claude." : message)
        }
    }

    private static func runInteractive(executable: URL, arguments: [String], spawner: ProcessSpawner,
                                       timeout: TimeInterval, holder: ActiveProcess,
                                       onOutput: (@Sendable (String) -> Void)? = nil) async throws -> (ProcessExit, String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let env = LoginShell.environment()
                let process: RunningProcess
                do {
                    process = try spawner.spawn(ProcessSpec(
                        executable: executable.path,
                        arguments: arguments,
                        environment: env,
                        input: .null,
                        output: .pipe,
                        error: .mergedIntoOutput,
                        ownProcessGroup: true
                    ))
                } catch {
                    continuation.resume(throwing: ClaudeAgentError.signInFailed(error.localizedDescription))
                    return
                }
                holder.set(process)
                defer { holder.clear() }
                if holder.wasCancelled {
                    Self.terminateWithEscalation(process)
                    continuation.resume(throwing: ClaudeAgentError.signInCancelled)
                    return
                }
                let finished = DispatchSemaphore(value: 0)
                let timedOut = LockedFlag()
                let timer = Thread {
                    if finished.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
                        timedOut.set()
                        Self.terminateWithEscalation(process)
                    }
                }
                timer.start()
                var data = Data()
                if let onOutput, let pipe = process.output {
                    while true {
                        let chunk = pipe.availableData
                        if chunk.isEmpty { break }
                        data.append(chunk)
                        // Only whole lines: a chunk that ends inside the address must not pass as the address.
                        let text = stripANSI(String(decoding: data, as: UTF8.self))
                        if let end = text.lastIndex(where: \.isNewline) { onOutput(String(text[...end])) }
                    }
                } else {
                    data = process.output?.readDataToEndOfFile() ?? Data()
                }
                process.waitUntilExit()
                finished.signal()
                if holder.wasCancelled {
                    continuation.resume(throwing: ClaudeAgentError.signInCancelled)
                    return
                }
                if timedOut.isSet {
                    continuation.resume(throwing: ClaudeAgentError.signInTimedOut)
                    return
                }
                let exit = process.exit ?? .code(process.terminationStatus)
                continuation.resume(returning: (exit, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    fileprivate static func terminateWithEscalation(_ process: RunningProcess) {
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            if process.isRunning { process.signalGroup(SIGKILL) }
        }
    }

    /// What Claude Code's sign-in printed about where the browser goes.
    package enum SignInAddress: Equatable, Sendable {
        /// The address to open, and the loopback port and path Claude Code's own listener waits on for the return.
        case relayable(url: URL, port: UInt16, path: String)
        /// An address the return of which cannot be relayed. `reason` is a sentence fragment that holds no address.
        case notRelayable(reason: String)
    }

    /// Reads the sign-in address from what `claude auth login --claudeai` printed: the first `https://` address with a `redirect_uri`
    /// query. A `redirect_uri` of `http://localhost:<port>/<path>` or `http://127.0.0.1:<port>/<path>` can be relayed to Claude Code's
    /// listener. Any other return (Claude's own page, where the code is pasted) cannot. Nil while nothing like an address was printed.
    package static func signInAddress(in output: String) -> SignInAddress? {
        let text = stripANSI(output)
        guard let pattern = try? NSRegularExpression(pattern: "https://[^\\s\"'<>\u{1B}]+") else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in pattern.matches(in: text, range: range) {
            guard let span = Range(match.range, in: text), let url = URL(string: String(text[span])),
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let target = parts.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  let back = URLComponents(string: target), let scheme = back.scheme else { continue }
            guard scheme == "http", let host = back.host, host == "localhost" || host == "127.0.0.1" else {
                return .notRelayable(reason: "Claude Code returns this sign-in to its own page, not to a loopback address that can be passed on")
            }
            guard let port = back.port, (1024...65535).contains(port), back.path.hasPrefix("/"), back.path.count <= 200 else {
                return .notRelayable(reason: "Claude Code's sign-in returns to a loopback address without a usable port or path")
            }
            return .relayable(url: url, port: UInt16(port), path: back.path)
        }
        return nil
    }

    /// Removes terminal escape sequences so CLI errors read cleanly in UI banners.
    package static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }
}

/// Bridges task cancellation onto a `RunningProcess` started on a background queue. Protected by `lock`.
private final class ActiveProcess: @unchecked Sendable { // Protected by `lock`.
    private let lock = NSLock()
    private var process: RunningProcess?
    private var cancelled = false

    var wasCancelled: Bool { lock.withLock { cancelled } }

    func set(_ process: RunningProcess) {
        let shouldTerminate = lock.withLock { () -> Bool in
            self.process = process
            return cancelled
        }
        if shouldTerminate { ClaudeAuth.terminateWithEscalation(process) }
    }

    func clear() { lock.withLock { process = nil } }

    func cancel() {
        let current = lock.withLock { () -> RunningProcess? in
            cancelled = true
            return process
        }
        if let current { ClaudeAuth.terminateWithEscalation(current) }
    }
}

private final class LockedFlag: @unchecked Sendable { // Protected by `lock`.
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
