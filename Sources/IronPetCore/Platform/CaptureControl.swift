import Foundation

/// The screen-capture controls `ScreenAPI` needs: the status the Screen section shows, pausing, and reading or clearing what was
/// stored. The Mac adapter is `CaptureService`, which reads windows through the Accessibility API.
package protocol CaptureControl: AnyObject, Sendable {
    /// False for the `Unsupported` adapter, which `Platform.capabilities` reports.
    var isSupported: Bool { get }
    /// Whether capture runs, what macOS allows it, whether it is paused, how many captures are stored.
    @MainActor var model: CaptureStatusModel { get }
    /// Reads the state again, for example after the user changed a permission.
    func refreshModel()

    /// Pauses capture for `seconds`. Throws `CapabilityError.unsupported` where nothing captures.
    func pause(for seconds: TimeInterval) throws
    func pauseUntilTomorrow() throws
    func resume() throws
    /// Deletes every stored capture.
    func clearCaptures() throws

    func recentCaptures(limit: Int) -> [StoredCapture]
    /// The newest captures read on one computer: its name, or `CaptureStore.thisComputer` for the server's own.
    func recentCaptures(limit: Int, device: String) -> [StoredCapture]
    func searchCaptures(_ query: String, app: String?, since: Date?, until: Date?, limit: Int) -> [CaptureHit]
    /// The text stored for one capture. Nil when it was deleted.
    func captureText(_ id: Int64) -> String?
    /// The capture's public `screen_` id. Nil where captures have no ids.
    func captureRef(_ id: Int64) -> String?
    func seenApps() -> [(bundleId: String, name: String, captures: Int)]
    /// The apps and websites the user sent messages in, as writing rule scopes. Empty where nothing is captured.
    func sentScopes() -> [WritingScopeOption]
    /// The latest reply hotkey runs, newest first. Empty with screen capture off and where nothing is captured.
    func replyRuns() -> [StoredReplyRun]
    /// The active-time ledger that capture feeds. Nil where nothing counts time.
    var timeLedger: TimeLedger? { get }
    /// The MCP tools `screen_search` and `screen_window`, which read loose JSON arguments.
    func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure>

    /// Stores captures a client took on its own screen and already redacted. `device` is the name of that computer as the server knows it,
    /// nil for a client with no device. Applies pause and the app deny lists, as for a capture taken here. Throws `CapabilityError.unsupported` where nothing stores captures.
    func ingest(_ captures: [ClientCapture], device: String?) throws -> ScreenIngestResult
    /// Records active time a client measured on its own computer, under `device`, and returns how many spans it kept. Pause and the deny
    /// lists apply as for a capture. Throws `CapabilityError.unsupported` where nothing counts time.
    func ingest(spans: [ClientSpan], device: String?) throws -> Int
    /// Whether the host takes captures and spans from other computers now. False with `screenCapture.enabled` off: a batch is then
    /// answered and nothing is stored.
    var takesClientCaptures: Bool { get }
}

extension CaptureControl {
    package func recentCaptures(limit: Int, device: String) -> [StoredCapture] {
        recentCaptures(limit: 100).filter { capture in
            device == CaptureStore.thisComputer ? capture.device == nil : capture.device?.caseInsensitiveCompare(device) == .orderedSame
        }.prefix(limit).map { $0 }
    }

    package var isSupported: Bool { true }

    package var takesClientCaptures: Bool { true }

    /// An adapter that does not count time says so.
    package func ingest(spans: [ClientSpan], device: String?) throws -> Int {
        throw CapabilityError.unsupported(capability: "CaptureControl.ingest(spans:)", platform: PlatformName.current)
    }

    /// The active-time ledger. Nil where nothing counts time.
    package var timeLedger: TimeLedger? { nil }

    package func captureRef(_ id: Int64) -> String? { nil }

    package func sentScopes() -> [WritingScopeOption] { [] }

    package func replyRuns() -> [StoredReplyRun] { [] }

    /// An adapter that does not take captures from other clients says so.
    package func ingest(_ captures: [ClientCapture], device: String?) throws -> ScreenIngestResult {
        throw CapabilityError.unsupported(capability: "CaptureControl.ingest", platform: PlatformName.current)
    }
}

/// Captures nothing and stores nothing.
package final class UnsupportedCaptureControl: CaptureControl, @unchecked Sendable { // `model` is touched only on the main actor.
    package var platform = PlatformName.current
    package var isSupported: Bool { false }
    @MainActor package let model = CaptureStatusModel()

    package init() {}

    private var error: CapabilityError { .unsupported(capability: "CaptureControl", platform: platform) }

    package func refreshModel() {}
    package func pause(for seconds: TimeInterval) throws { throw error }
    package func pauseUntilTomorrow() throws { throw error }
    package func resume() throws { throw error }
    package func clearCaptures() throws { throw error }
    package func recentCaptures(limit: Int) -> [StoredCapture] { [] }
    package func searchCaptures(_ query: String, app: String?, since: Date?, until: Date?, limit: Int) -> [CaptureHit] { [] }
    package func captureText(_ id: Int64) -> String? { nil }
    package func seenApps() -> [(bundleId: String, name: String, captures: Int)] { [] }
    package func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> {
        .failure(ScreenMCP.Failure(message: error.localizedDescription))
    }
    package func ingest(_ captures: [ClientCapture], device: String?) throws -> ScreenIngestResult { throw error }
    package func ingest(spans: [ClientSpan], device: String?) throws -> Int { throw error }
}
