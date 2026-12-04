import Foundation

/// A provider that downloads nothing: it counts up in small steps and marks the model as present. The UI tests use it so the setup can
/// be walked in the simulator without fetching hundreds of megabytes, and unit tests use it to check what the screens do.
// @unchecked Sendable: `present` and `pendingFailure` are only touched while `lock` is held.
public final class FixtureSpeechModels: SpeechModelProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var present: Set<SpeechModelID>
    private var pendingFailure: String?
    private let steps: Int
    private let delay: Duration
    /// Set to make the next download fail with this message, then cleared.
    public var failure: String? {
        get { lock.withLock { pendingFailure } }
        set { lock.withLock { pendingFailure = newValue } }
    }

    public init(present: Set<SpeechModelID> = [], steps: Int = 4, delay: Duration = .milliseconds(150)) {
        self.present = present
        self.steps = steps
        self.delay = delay
    }

    public func isDownloaded(_ id: SpeechModelID) -> Bool { lock.withLock { present.contains(id) } }

    public func download(_ id: SpeechModelID, progress: @escaping @Sendable (Double) -> Void) async throws {
        for step in 0...steps {
            try Task.checkCancellation()
            progress(Double(step) / Double(steps))
            if step < steps { try await Task.sleep(for: delay) }
        }
        if let message = lock.withLock({ () -> String? in defer { pendingFailure = nil }; return pendingFailure }) { throw OnDeviceSpeechError.failed(message) }
        lock.withLock { _ = present.insert(id) }
    }

    public func remove(_ id: SpeechModelID) throws { lock.withLock { _ = present.remove(id) } }

    public func bytesOnDisk(_ id: SpeechModelID) -> Int64 { isDownloaded(id) ? SpeechModelCatalog.model(id).estimatedBytes : 0 }
}
