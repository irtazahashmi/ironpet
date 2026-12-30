import Foundation

/// Screen history on a server that does not read its own screen: the Windows and Linux server, where desktop apps send the text and the
/// active time they read on their own computers. It keeps those in the same `CaptureStore` and `TimeLedger` the Mac server uses, so
/// search, the Screen view, the MCP tools, the journal, the time ledger, the weekly review and the writing style learning read them
/// the same way.
///
/// Nothing here polls or reads a screen. It answers posts and the reads of other services, and `prune` runs on the host's schedule.
/// `config` is read on each call, so a change in Settings applies at once. With `screenCapture.enabled` off a post stores nothing.
package final class ClientCaptureService: CaptureControl, @unchecked Sendable { // `model` is touched only on the main actor.
    package let store: CaptureStore
    package let ledger: TimeLedger
    package let privacy: CapturePrivacy
    @MainActor package let model = CaptureStatusModel()
    /// The current capture settings.
    package let live: () -> Config.ScreenCapture
    /// The user's project rules, read when `time_report` runs.
    package var projectRules: () -> [Config.Review.ProjectRule] = { [] }
    private let now: () -> Date

    package init(store: CaptureStore, config: @escaping () -> Config.ScreenCapture, privacy: CapturePrivacy = CapturePrivacy(),
                 now: @escaping () -> Date = { Date() }) {
        self.store = store
        self.live = config
        self.privacy = privacy
        self.now = now
        self.ledger = TimeLedger(database: store.database)
        privacy.setExcluded(config().excludedApps)
    }

    package var isSupported: Bool { true }
    package var timeLedger: TimeLedger? { ledger }
    package var takesClientCaptures: Bool { live().enabled }

    /// Applies the never-capture list of the settings, which the privacy gate reads.
    package func apply(_ new: Config.ScreenCapture? = nil) {
        privacy.setExcluded((new ?? live()).excludedApps)
        refreshModel()
    }

    // MARK: Status

    package func refreshModel() { refreshModel(captured: false) }

    private func refreshModel(captured: Bool) {
        let enabled = live().enabled
        let count = store.captureCount
        let paused = privacy.isPaused()
        let until = privacy.pausedUntilDate
        let at = now()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let model = self?.model else { return }
                model.running = enabled
                // A server that reads no screen needs no permission from this computer.
                model.accessibility = true
                model.screenRecording = false
                model.captureCount = count
                model.paused = paused
                model.pausedUntil = until
                if captured { model.lastCapture = at }
            }
        }
    }

    /// Deletes captures and spans older than the retention setting. The host calls it on its schedule, never per post.
    @discardableResult
    package func prune(now: Date? = nil) -> Int {
        let days = live().retentionDays, at = now ?? self.now()
        ledger.prune(olderThanDays: days, now: at)
        return store.prune(olderThanDays: days, now: at)
    }

    // MARK: Pause

    package func pause(for seconds: TimeInterval) throws {
        privacy.pause(for: seconds)
        refreshModel()
    }

    package func pauseUntilTomorrow() throws {
        privacy.pauseUntilTomorrow()
        refreshModel()
    }

    package func resume() throws {
        privacy.resume()
        refreshModel()
    }

    package func clearCaptures() throws {
        store.clear()
        ledger.clear()
        refreshModel()
    }

    // MARK: Read

    package func recentCaptures(limit: Int) -> [StoredCapture] { store.recent(limit: limit) }

    package func recentCaptures(limit: Int, device: String) -> [StoredCapture] { store.recent(limit: limit, device: device) }

    package func searchCaptures(_ query: String, app: String?, since: Date?, until: Date?, limit: Int) -> [CaptureHit] {
        store.search(query, app: app, since: since, until: until, limit: limit)
    }

    package func captureText(_ id: Int64) -> String? { store.capture(id: id)?.text }

    package func captureRef(_ id: Int64) -> String? { store.records.ref(.screen, String(id)) }

    package func seenApps() -> [(bundleId: String, name: String, captures: Int)] { store.seenApps() }

    /// Empty with capture off, as drafts read no sent message then. The never-capture list applies as it does to drafts.
    package func sentScopes() -> [WritingScopeOption] {
        let config = live()
        guard config.enabled else { return [] }
        privacy.setExcluded(config.excludedApps)
        return store.sentScopes(privacy: privacy)
    }

    package func replyRuns() -> [StoredReplyRun] { live().enabled ? store.replyRuns() : [] }

    package func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> {
        ScreenMCP.call(name, args, store: store, projectRules: projectRules())
    }

    // MARK: Ingest

    /// With capture off nothing is stored and every capture counts as skipped.
    package func ingest(_ captures: [ClientCapture], device: String?) throws -> ScreenIngestResult {
        guard live().enabled else { return ScreenIngestResult(stored: 0, unchanged: 0, skipped: captures.count) }
        privacy.setExcluded(live().excludedApps)
        let result = try ClientIngest.captures(captures, device: device, store: store, privacy: privacy)
        refreshModel(captured: result.stored > 0)
        return result
    }

    package func ingest(spans: [ClientSpan], device: String?) throws -> Int {
        guard live().enabled else { return 0 }
        privacy.setExcluded(live().excludedApps)
        return ClientIngest.spans(spans, device: device, privacy: privacy, ledger: ledger, now: now()).stored
    }
}
