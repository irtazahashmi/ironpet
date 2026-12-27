import Foundation

/// A value a main-actor store shows, loaded off the main thread. `reload` runs `load` in a detached task and applies the result on the
/// main actor. The latest reload wins. A reload that started before a `change` is dropped and run again, so a stale load never
/// overwrites a newer local change.
///
/// `load` and `mutate` must not capture main-actor objects other than through values.
@MainActor
public final class LoadedSnapshot<Value: Sendable> {
    public private(set) var value: Value
    /// False until the first reload has been applied. Views show the last known data or a loading state, never "nothing here".
    public private(set) var isLoaded = false
    /// Called on the main actor after a reload or a change was applied.
    public var onChange: (() -> Void)?

    /// How many reloads were applied. A caller that waits for a load it asked for compares it with the value it saw before asking.
    public private(set) var reloadsApplied = 0

    private var requestCounter = 0
    private var changeCounter = 0
    private var lastLoader: (@Sendable () async throws -> Value)?

    public init(initial: Value) { value = initial }

    /// Starts a load. It returns at once; the result is applied when it arrives, unless a newer reload or a change came first.
    public func reload(_ load: @escaping @Sendable () async throws -> Value) {
        lastLoader = load
        start(load)
    }

    private func start(_ load: @escaping @Sendable () async throws -> Value) {
        requestCounter += 1
        let request = requestCounter
        let changes = changeCounter
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = try? await load()
            await self?.finish(result, request: request, changes: changes)
        }
    }

    private func finish(_ result: Value?, request: Int, changes: Int) {
        // A newer reload is in flight: only it may apply.
        guard request == requestCounter else { return }
        if changes != changeCounter {
            // A change ran while this load was in flight, so the result lacks it. Load again.
            if let lastLoader { start(lastLoader) }
            return
        }
        guard let result else { return }
        value = result
        isLoaded = true
        reloadsApplied += 1
        onChange?()
    }

    /// Puts a value that was loaded on the calling thread in place of the snapshot and counts it as a load. For a preview that renders
    /// at once; a store does not call it.
    public func applyLoaded(_ loaded: Value) {
        requestCounter += 1
        value = loaded
        isLoaded = true
        reloadsApplied += 1
        onChange?()
    }

    /// Changes the value at once and tells `onChange`. A reload in flight is dropped and run again.
    public func change(_ mutate: (inout Value) -> Void) {
        mutate(&value)
        changeCounter += 1
        onChange?()
    }
}
