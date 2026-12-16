import Foundation

/// The built-in agent's download, as the chat card and the Settings section show it. One instance serves both, so a download started
/// in one place shows its progress in the other.
@MainActor
package final class BuiltinAgentSetup {
    /// `runtimeNeeded` says whether the Mac lacks something to run Pi's adapter with; `runtimeDirectory` is where Bun would go.
    package init(fetcher: ReleaseFetcher = URLSessionFetcher(), releaseAPI: URL = BuiltinAgent.releaseAPI, asset: String = BuiltinAgent.assetName,
                 runtimeNeeded: @escaping @Sendable (ProcessSpawner) -> Bool = { BuiltinAgent.needsRuntime(spawner: $0) },
                 runtimeDirectory: URL = BunRuntime.directory) {
        self.fetcher = fetcher
        self.releaseAPI = releaseAPI
        self.asset = asset
        self.runtimeNeeded = runtimeNeeded
        self.runtimeDirectory = runtimeDirectory
        state = BuiltinAgent.isInstalled ? .ready(BuiltinAgent.installedVersion ?? "") : .notInstalled
    }

    /// The one the app and the chat share.
    package static let shared = BuiltinAgentSetup()

    package struct Progress: Equatable, Sendable {
        package init(phase: String, fraction: Double?, detail: String) {
            self.phase = phase
            self.fraction = fraction
            self.detail = detail
        }

        package var phase: String
        /// 0 to 1, or nil while the total is unknown.
        package var fraction: Double?
        package var detail: String
    }

    package enum State: Equatable {
        case notInstalled
        case installing(Progress)
        case ready(String)
        case failed(String)
    }

    /// What the download would fetch, shown before it starts.
    package struct Offer: Equatable {
        package init(release: BuiltinAgentRelease, needsRuntime: Bool, totalBytes: Int64) {
            self.release = release
            self.needsRuntime = needsRuntime
            self.totalBytes = totalBytes
        }

        package var release: BuiltinAgentRelease
        package var needsRuntime: Bool
        package var totalBytes: Int64
        package var sizeDescription: String { BuiltinAgent.sizeDescription(totalBytes) }
    }

    /// Starts the unpack tools and the runtime probe. The app sets the Mac spawner at launch.
    package var spawner: ProcessSpawner = UnsupportedProcessSpawner()

    package let changes = ChangeSignal()
    package private(set) var state: State {
        willSet { changes.send() }
    }
    package private(set) var offer: Offer? {
        willSet { changes.send() }
    }

    private let fetcher: ReleaseFetcher
    private let runtimeNeeded: @Sendable (ProcessSpawner) -> Bool
    private let runtimeDirectory: URL
    private let releaseAPI: URL
    private let asset: String
    private var running: Task<Void, Never>?

    private var directory: URL { BuiltinAgent.directory }

    package var isInstalling: Bool { if case .installing = state { return true } else { return false } }
    package var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// Reads the state from disk. A running download keeps its state.
    package func refresh() {
        guard !isInstalling else { return }
        if BuiltinAgent.isInstalled { state = .ready(BuiltinAgent.installedVersion ?? "") }
        else if case .ready = state { state = .notInstalled }
    }

    /// Looks up the latest release and how much the download is, so the size shows before anything downloads.
    package func loadOffer() async {
        let spawner = spawner
        // An installed agent needs no offer, and a failed lookup must not show a download error for a working install.
        guard offer == nil, !isInstalling, !isReady else { return }
        do {
            let release = try await BuiltinAgent.latestRelease(api: releaseAPI, asset: asset, fetcher: fetcher)
            let needsRuntime = await Task.detached { [runtimeNeeded] in runtimeNeeded(spawner) }.value
            offer = Offer(release: release, needsRuntime: needsRuntime, totalBytes: BuiltinAgent.downloadSize(of: release, needsRuntime: needsRuntime))
        } catch {
            state = .failed(BuiltinAgentError.wrap(error).localizedDescription)
        }
    }

    /// Downloads and installs the built-in agent. A second call while one runs does nothing. Returns true when the agent is ready.
    @discardableResult
    package func install() async -> Bool {
        let spawner = spawner
        if let running { await running.value; return isReady }
        let task = Task { await self.runInstall(spawner: spawner) }
        running = task
        await task.value
        running = nil
        return isReady
    }

    private func runInstall(spawner: ProcessSpawner) async {
        state = .installing(Progress(phase: "Looking up the latest release", fraction: nil, detail: ""))
        do {
            let release: BuiltinAgentRelease
            let needsRuntime: Bool
            if let offer { (release, needsRuntime) = (offer.release, offer.needsRuntime) }
            else {
                release = try await BuiltinAgent.latestRelease(api: releaseAPI, asset: asset, fetcher: fetcher)
                needsRuntime = await Task.detached { [runtimeNeeded] in runtimeNeeded(spawner) }.value
            }
            let total = BuiltinAgent.downloadSize(of: release, needsRuntime: needsRuntime)
            let fetcher = fetcher
            let report: @Sendable (Int64, Int64, String) -> Void = { [weak self] done, offset, phase in
                let overall = min(1, Double(done + offset) / Double(max(total, 1)))
                let detail = "\(Self.megabytes(done + offset)) of \(Self.megabytes(total))"
                Task { @MainActor in self?.state = .installing(Progress(phase: phase, fraction: overall, detail: detail)) }
            }
            try await BuiltinAgent.install(release: release, spawner: spawner, directory: directory, fetcher: fetcher) { done, _ in
                report(done, 0, "Downloading the built-in agent")
            }
            if needsRuntime {
                let piBytes = release.assetSize ?? 50_000_000
                try await Self.installRuntime(spawner: spawner, directory: runtimeDirectory) { url in
                    if url.pathExtension == "zip" {
                        let file = try await fetcher.file(from: url) { done, _ in report(done, piBytes, "Downloading the runtime") }
                        defer { try? FileManager.default.removeItem(at: file) }
                        return try Data(contentsOf: file)
                    }
                    return try await fetcher.data(from: url)
                }
            }
            offer = nil
            state = .ready(release.tag)
        } catch {
            state = .failed(BuiltinAgentError.wrap(error).localizedDescription)
        }
    }

    /// Node.js on Windows and Bun elsewhere, into `directory`, fetching through `fetch`.
    private static func installRuntime(spawner: ProcessSpawner, directory: URL, fetch: @escaping (URL) async throws -> Data) async throws {
        #if os(Windows)
        try await NodeRuntime.install(spawner: spawner, directory: directory, fetch: fetch)
        #else
        try await BunRuntime.install(spawner: spawner, directory: directory, fetch: fetch)
        #endif
    }

    /// Sample states for `--render-previews`.
    package func loadPreview(_ state: State, offer: Offer? = nil) {
        self.offer = offer
        self.state = state
    }

    /// Clears a failure so the Download button comes back.
    package func dismissFailure() {
        if case .failed = state { state = BuiltinAgent.isInstalled ? .ready(BuiltinAgent.installedVersion ?? "") : .notInstalled }
    }

    /// Installs a newer Pi release when the daily check is due. Runs quietly: a failure only logs, and the installed build keeps working.
    package func updateIfDue(now: Date = Date()) async {
        let spawner = spawner
        guard BuiltinAgent.isInstalled, !isInstalling, BuiltinAgent.updateCheckDue(now: now, directory: directory) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(String(Int(now.timeIntervalSince1970)).utf8).write(to: directory.appendingPathComponent("checked"), options: .atomic)
        do {
            let release = try await BuiltinAgent.latestRelease(api: releaseAPI, asset: asset, fetcher: fetcher)
            guard BuiltinAgent.isNewer(release, than: BuiltinAgent.installedVersion) else { return }
            try await BuiltinAgent.install(release: release, spawner: spawner, directory: directory, fetcher: fetcher)
            state = .ready(release.tag)
        } catch {
            NSLog("ironpet: built-in agent update skipped: \(error.localizedDescription)")
        }
    }

    nonisolated private static func megabytes(_ bytes: Int64) -> String { "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
}

#if canImport(Combine)
import Combine

extension BuiltinAgentSetup: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
