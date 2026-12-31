import Foundation

/// Claude Code's download and Claude subscription sign-in state, shared by onboarding, the chat card and Settings → General.
@MainActor
package final class ClaudeAgentSetup {
    package init(
        fetcher: ReleaseFetcher = URLSessionFetcher(),
        releaseBaseURL: URL = ClaudeAgent.releaseBaseURL,
        platform: String = ClaudeAgent.platform,
        runtimeNeeded: @escaping @Sendable (ProcessSpawner) -> Bool = { ClaudeAgent.needsRuntime(spawner: $0) },
        runtimeDirectory: URL = BunRuntime.directory,
        executableLookup: @escaping @Sendable () -> URL? = { ClaudeAgent.resolvedExecutable() },
        userExecutableLookup: @escaping @Sendable () -> URL? = { ClaudeAgent.userExecutable() },
        authStatusCheck: @escaping @Sendable (URL, ProcessSpawner) async -> ClaudeAuthStatus = { await ClaudeAuth.status(executable: $0, spawner: $1) },
        authSignIn: @escaping @Sendable (URL, ProcessSpawner) async throws -> ClaudeAuthStatus = { try await ClaudeAuth.signIn(executable: $0, spawner: $1) },
        authSignOut: @escaping @Sendable (URL, ProcessSpawner) async throws -> Void = { try await ClaudeAuth.signOut(executable: $0, spawner: $1) },
        authSignInReporting: @escaping @Sendable (URL, ProcessSpawner, @escaping @Sendable (String) -> Void) async throws -> ClaudeAuthStatus = {
            try await ClaudeAuth.signIn(executable: $0, spawner: $1, onOutput: $2)
        }
    ) {
        self.fetcher = fetcher
        self.releaseBaseURL = releaseBaseURL
        self.platform = platform
        self.runtimeNeeded = runtimeNeeded
        self.runtimeDirectory = runtimeDirectory
        self.executableLookup = executableLookup
        self.userExecutableLookup = userExecutableLookup
        self.authStatusCheck = authStatusCheck
        self.authSignIn = authSignIn
        self.authSignOut = authSignOut
        self.authSignInReporting = authSignInReporting
        // Never touch LoginShell.path or Config.load() synchronously in init(): launch runs LoginShell.prepare() off the
        // main thread, and callers refresh user-installed state asynchronously via `refresh()`.
        let installed = ClaudeAgent.isInstalled
        let version = installed ? (ClaudeAgent.installedVersion ?? "") : ""
        state = installed ? .ready(version) : .notInstalled
        cachedSource = installed ? .managed(version) : .notInstalled
        cachedNeedsCLIInstall = !installed
    }

    package static let shared = ClaudeAgentSetup()

    package struct Progress: Equatable, Sendable {
        package init(phase: String, fraction: Double?, detail: String) {
            self.phase = phase
            self.fraction = fraction
            self.detail = detail
        }

        package var phase: String
        package var fraction: Double?
        package var detail: String
    }

    package enum State: Equatable {
        case notInstalled
        case installing(Progress)
        case ready(String)
        case failed(String)
    }

    package enum AuthState: Equatable {
        case unknown
        case checking
        case signedOut
        case signingIn
        case signedIn(ClaudeAuthStatus)
        case failed(String)

        package var isSignedIn: Bool {
            if case .signedIn = self { return true }
            return false
        }

        package var isSigningIn: Bool {
            if case .signingIn = self { return true }
            return false
        }
    }

    /// Where the active `claude` binary comes from.
    package enum Source: Equatable {
        case userInstalled(String)
        case managed(String)
        case notInstalled
    }

    /// What the download would fetch, shown before anything downloads.
    package struct Offer: Equatable {
        package init(release: ClaudeAgentRelease, needsRuntime: Bool, totalBytes: Int64) {
            self.release = release
            self.needsRuntime = needsRuntime
            self.totalBytes = totalBytes
        }

        package var release: ClaudeAgentRelease
        package var needsRuntime: Bool
        package var totalBytes: Int64
        package var sizeDescription: String { ClaudeAgent.sizeDescription(totalBytes) }
    }

    /// Starts xattr, Bun unpack and `claude auth` commands. The app sets the Mac spawner at launch.
    package var spawner: ProcessSpawner = UnsupportedProcessSpawner()

    package let changes = ChangeSignal()
    package private(set) var state: State { willSet { changes.send() } }
    package private(set) var authState: AuthState = .unknown { willSet { changes.send() } }
    package private(set) var offer: Offer? { willSet { changes.send() } }
    package private(set) var sourceOverride: Source? { willSet { changes.send() } }
    private var cachedSource: Source { willSet { changes.send() } }
    private var cachedNeedsCLIInstall: Bool { willSet { changes.send() } }

    private let fetcher: ReleaseFetcher
    private let releaseBaseURL: URL
    private let platform: String
    private let runtimeNeeded: @Sendable (ProcessSpawner) -> Bool
    private let runtimeDirectory: URL
    private let executableLookup: @Sendable () -> URL?
    private let userExecutableLookup: @Sendable () -> URL?
    private let authStatusCheck: @Sendable (URL, ProcessSpawner) async -> ClaudeAuthStatus
    private let authSignIn: @Sendable (URL, ProcessSpawner) async throws -> ClaudeAuthStatus
    private let authSignOut: @Sendable (URL, ProcessSpawner) async throws -> Void
    private let authSignInReporting: @Sendable (URL, ProcessSpawner, @escaping @Sendable (String) -> Void) async throws -> ClaudeAuthStatus
    private var installTask: Task<Void, Never>?
    private var installGeneration: UInt64 = 0
    private var signInTask: Task<Bool, Never>?
    private var signInGeneration: UInt64 = 0

    private var directory: URL { ClaudeAgent.directory }

    package var isInstalling: Bool { if case .installing = state { return true } else { return false } }
    package var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// Cached install source; refreshed asynchronously off the main thread so SwiftUI `body` never does disk or PATH I/O.
    package var source: Source { sourceOverride ?? cachedSource }

    /// True when no usable `claude` binary exists yet (neither user-installed nor IronPet-managed).
    package var needsCLIInstall: Bool { cachedNeedsCLIInstall }

    /// Reads the install state off the main thread without disturbing a running download or a preview snapshot.
    package func refresh() async {
        guard sourceOverride == nil, !isInstalling else { return }
        let userLookup = userExecutableLookup
        let execLookup = executableLookup
        let directory = directory
        let snapshot = await Task.detached(priority: .userInitiated) { () -> (user: URL?, any: URL?, managed: Bool, version: String) in
            let user = userLookup()
            let any = user ?? execLookup()
            let managed = ClaudeAgent.isInstalled(in: directory)
            let version = managed ? (ClaudeAgent.installedVersion(in: directory) ?? "") : ""
            return (user, any, managed, version)
        }.value
        guard sourceOverride == nil, !isInstalling else { return }
        cachedNeedsCLIInstall = snapshot.any == nil
        if let user = snapshot.user {
            cachedSource = .userInstalled(user.path)
            state = .ready("")
        } else if snapshot.managed {
            cachedSource = .managed(snapshot.version)
            state = .ready(snapshot.version)
        } else {
            cachedSource = .notInstalled
            if case .ready = state { state = .notInstalled }
        }
    }

    /// Looks up the latest stable release and total download size so the UI shows it before anything downloads.
    package func loadOffer() async {
        let spawner = spawner
        guard sourceOverride == nil, offer == nil, !isInstalling, !isReady else { return }
        do {
            let release = try await ClaudeAgent.latestRelease(baseURL: releaseBaseURL, platform: platform, fetcher: fetcher)
            let needsRuntime = await Task.detached { [runtimeNeeded] in runtimeNeeded(spawner) }.value
            offer = Offer(release: release, needsRuntime: needsRuntime, totalBytes: ClaudeAgent.downloadSize(of: release, needsRuntime: needsRuntime))
        } catch {
            state = .failed(ClaudeAgentError.wrap(error).localizedDescription)
        }
    }

    /// Downloads and verifies Claude Code (and Bun when Node 22+ is missing). Returns true when ready.
    @discardableResult
    package func install() async -> Bool {
        let spawner = spawner
        if let installTask { await installTask.value; return isReady }
        let task = Task { await self.runInstall(spawner: spawner) }
        installTask = task
        await task.value
        if installTask == task { installTask = nil }
        return isReady
    }

    /// Stops a running download from Settings. The partial file goes with the task (the fetcher's caller deletes it), nothing is
    /// placed, and the state goes back to what it was before: not downloaded, or ready when Claude Code is already there.
    package func cancelInstall() {
        guard isInstalling, let task = installTask else { return }
        installGeneration &+= 1
        task.cancel()
        installTask = nil
        if cachedNeedsCLIInstall {
            state = .notInstalled
        } else {
            let version = ClaudeAgent.isInstalled ? (ClaudeAgent.installedVersion ?? "") : ""
            state = .ready(version)
        }
    }

    private func runInstall(spawner: ProcessSpawner) async {
        installGeneration &+= 1
        let generation = installGeneration
        state = .installing(Progress(phase: "Looking up Claude Code", fraction: nil, detail: ""))
        do {
            let execLookup = executableLookup
            let needsCLI = await Task.detached(priority: .userInitiated) { execLookup() == nil }.value
            cachedNeedsCLIInstall = needsCLI
            let needsRuntime: Bool
            let release: ClaudeAgentRelease?
            if needsCLI {
                if let offer {
                    release = offer.release
                    needsRuntime = offer.needsRuntime
                } else {
                    release = try await ClaudeAgent.latestRelease(baseURL: releaseBaseURL, platform: platform, fetcher: fetcher)
                    needsRuntime = await Task.detached { [runtimeNeeded] in runtimeNeeded(spawner) }.value
                }
            } else {
                release = nil
                needsRuntime = await Task.detached { [runtimeNeeded] in runtimeNeeded(spawner) }.value
            }
            let claudeBytes = release.map { $0.size ?? 385_000_000 } ?? 0
            let total = claudeBytes + (needsRuntime ? ClaudeAgent.runtimeSizeBytes : 0)
            let fetcher = fetcher
            let report: @Sendable (Int64, Int64, String) -> Void = { [weak self] done, offset, phase in
                let overall = min(1, Double(done + offset) / Double(max(total, 1)))
                let detail = "\(Self.megabytes(done + offset)) of \(Self.megabytes(total))"
                Task { @MainActor in
                    guard let self, self.isInstalling else { return }
                    self.state = .installing(Progress(phase: phase, fraction: overall, detail: detail))
                }
            }
            if let release {
                try await ClaudeAgent.install(release: release, spawner: spawner, directory: directory, fetcher: fetcher) { done, _ in
                    report(done, 0, "Downloading Claude Code")
                }
            }
            if needsRuntime {
                try await DownloadedRuntime.install(spawner: spawner, directory: runtimeDirectory) { url in
                    if url.pathExtension == "zip" {
                        let file = try await fetcher.file(from: url) { done, _ in report(done, claudeBytes, "Downloading the runtime") }
                        defer { try? FileManager.default.removeItem(at: file) }
                        return try Data(contentsOf: file)
                    }
                    return try await fetcher.data(from: url)
                }
            }
            offer = nil
            let installedVersion = release?.version ?? ClaudeAgent.installedVersion ?? ""
            cachedNeedsCLIInstall = false
            if release != nil {
                cachedSource = .managed(installedVersion)
            }
            state = .ready(installedVersion)
            await refreshAuth()
        } catch {
            // A cancel has already put the state back; a late error of the stopped download must not show as a failure.
            guard generation == installGeneration else { return }
            state = .failed(ClaudeAgentError.wrap(error).localizedDescription)
        }
    }

    // MARK: Authentication

    /// Probes `claude auth status --json` using whichever `claude` executable is active.
    package func refreshAuth() async {
        guard sourceOverride == nil, !authState.isSigningIn else { return }
        let execLookup = executableLookup
        guard let executable = await Task.detached(priority: .userInitiated, operation: { execLookup() }).value else {
            authState = .signedOut
            return
        }
        guard spawner.isSupported else { return }
        authState = .checking
        let status = await authStatusCheck(executable, spawner)
        guard !authState.isSigningIn else { return }
        switch status {
        case .subscription, .apiKey, .external:
            authState = .signedIn(status)
        case .signedOut:
            authState = .signedOut
        case .unknown:
            authState = .unknown
        }
    }

    /// Runs `claude auth login --claudeai` so Claude Code opens the user's browser for subscription sign-in.
    /// Returns true once sign-in succeeded.
    ///
    /// `onOutput` gets what the command has printed so far each time it prints more. The sign-in of a desktop app on another computer
    /// reads the address from it.
    @discardableResult
    package func signIn(onOutput: (@Sendable (String) -> Void)? = nil) async -> Bool {
        if let signInTask { return await signInTask.value }
        let execLookup = executableLookup
        guard let executable = await Task.detached(priority: .userInitiated, operation: { execLookup() }).value else {
            authState = .failed(ClaudeAgentError.notInstalled.localizedDescription)
            return false
        }
        let spawner = spawner
        let runner: @Sendable (URL, ProcessSpawner) async throws -> ClaudeAuthStatus
        if let onOutput {
            let reporting = authSignInReporting
            runner = { try await reporting($0, $1, onOutput) }
        } else {
            runner = authSignIn
        }
        signInGeneration &+= 1
        let generation = signInGeneration
        authState = .signingIn
        let task = Task<Bool, Never> { [weak self] in
            do {
                let status = try await runner(executable, spawner)
                guard let self, self.signInGeneration == generation else { return false }
                self.authState = .signedIn(status)
                return true
            } catch let error as ClaudeAgentError where error == .signInCancelled {
                guard let self, self.signInGeneration == generation else { return false }
                self.authState = .signedOut
                return false
            } catch {
                guard let self, self.signInGeneration == generation else { return false }
                self.authState = .failed(ClaudeAgentError.wrap(error).localizedDescription)
                return false
            }
        }
        signInTask = task
        let ok = await task.value
        if signInGeneration == generation {
            signInTask = nil
        }
        return ok
    }

    /// Cancels an in-flight browser sign-in and terminates the child `claude auth login` process.
    package func cancelSignIn() {
        signInGeneration &+= 1
        signInTask?.cancel()
        signInTask = nil
        if case .signingIn = authState { authState = .signedOut }
    }

    /// Ends a sign-in that cannot finish (the browser's return never came) and shows `message` as the reason.
    package func failSignIn(_ message: String) {
        signInGeneration &+= 1
        signInTask?.cancel()
        signInTask = nil
        authState = .failed(message)
    }

    /// Signs out via `claude auth logout` and refreshes the status.
    package func signOut() async {
        let execLookup = executableLookup
        guard let executable = await Task.detached(priority: .userInitiated, operation: { execLookup() }).value else {
            authState = .signedOut
            return
        }
        let spawner = spawner
        let runner = authSignOut
        do {
            try await runner(executable, spawner)
            authState = .signedOut
        } catch {
            authState = .failed(ClaudeAgentError.wrap(error).localizedDescription)
        }
    }

    // MARK: Preview, Dismissal, Daily Update

    package func loadPreview(_ state: State, auth: AuthState = .signedOut, offer: Offer? = nil,
                             source: Source? = nil, needsCLIInstall: Bool? = nil) {
        self.offer = offer
        self.state = state
        self.authState = auth
        self.sourceOverride = source
        if let source { self.cachedSource = source }
        if let needsCLIInstall {
            self.cachedNeedsCLIInstall = needsCLIInstall
        } else if case .ready = state {
            self.cachedNeedsCLIInstall = false
        } else {
            self.cachedNeedsCLIInstall = true
        }
    }

    package func dismissFailure() {
        if case .failed = state {
            if !cachedNeedsCLIInstall {
                let version = ClaudeAgent.isInstalled ? (ClaudeAgent.installedVersion ?? "") : ""
                state = .ready(version)
            } else {
                state = .notInstalled
            }
        }
    }

    /// Installs a newer stable Claude Code release when the daily check is due. Runs only for IronPet's managed copy,
    /// never touches a user-installed `claude`, and leaves the working build untouched on failure.
    package func updateIfDue(now: Date = Date()) async {
        let spawner = spawner
        guard ClaudeAgent.isInstalled, !isInstalling, ClaudeAgent.updateCheckDue(now: now, directory: directory) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(String(Int(now.timeIntervalSince1970)).utf8).write(to: directory.appendingPathComponent("checked"), options: .atomic)
        do {
            let release = try await ClaudeAgent.latestRelease(baseURL: releaseBaseURL, platform: platform, fetcher: fetcher)
            guard ClaudeAgent.isNewer(release, than: ClaudeAgent.installedVersion) else { return }
            try await ClaudeAgent.install(release: release, spawner: spawner, directory: directory, fetcher: fetcher)
            state = .ready(release.version)
        } catch {
            NSLog("ironpet: managed Claude Code update skipped: \(error.localizedDescription)")
        }
    }

    nonisolated private static func megabytes(_ bytes: Int64) -> String { "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
}

#if canImport(Combine)
import Combine

extension ClaudeAgentSetup: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
