import Foundation
import IronPetCore

/// The Mac adapter for `CaptureControl` is the capture service. Each member does what `ScreenAPI` did itself before, in the same order.
extension CaptureService: CaptureControl {
    package var isSupported: Bool { true }

    package func refreshModel() { refreshModel(captured: false) }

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

    package var timeLedger: TimeLedger? { ledger }

    package func clearCaptures() throws {
        store.clear()
        ledger.clear()
        refreshModel()
    }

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

    /// Empty with capture off. Runs are deleted with capture's retention and "Delete all", so none outlive the switch for long.
    package func replyRuns() -> [StoredReplyRun] { live().enabled ? store.replyRuns() : [] }

    package func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> {
        ScreenMCP.call(name, args, store: store, projectRules: projectRules())
    }

    /// Captures another client took and redacted. They pass the same privacy gate as a capture taken here, then the store, which
    /// redacts again and keeps the tree and what is new.
    package func ingest(_ captures: [ClientCapture], device: String? = nil) throws -> ScreenIngestResult {
        var result = ScreenIngestResult(stored: 0, unchanged: 0, skipped: 0)
        for capture in captures {
            let app = CaptureApp(bundleId: capture.app, name: capture.appName)
            let at = capture.at ?? Date()
            guard privacy.checkClient(capture, now: at) == nil, let trigger = CaptureTrigger(rawValue: capture.trigger) else { result.skipped += 1; continue }
            switch try store.ingest(app: app, title: capture.title, url: capture.url, trigger: trigger, lines: capture.lines,
                                    inputLines: capture.inputLines ?? [], device: device, now: at) {
            case .stored: result.stored += 1
            case .unchanged: result.unchanged += 1
            case .empty: result.skipped += 1
            }
        }
        refreshModel()
        return result
    }
}
