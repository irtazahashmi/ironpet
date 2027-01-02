import Foundation
#if canImport(Darwin)
import CoreFoundation
#endif

/// Measures how long each pass of the main run loop takes, to find work that blocks the main thread. A pass runs from the loop waking
/// (or entering) to its going back to sleep. A pass of 16 ms or more is one JSON line in the output file:
///
///     {"start":1766800000.123,"milliseconds":20.4,"database":[{"kind":"read","milliseconds":20.1,"function":"IronPetKit.CachedChatStore.messages"}]}
///
/// `start` is seconds since 1970. `database` lists the `Database` calls that ran on the main thread during the pass, one entry for each
/// kind and calling function with its summed time and `count`, so a pass the database explains needs no profiler. Off by default: nothing is installed until `start` or `startIfRequested` finds a file path.
/// The Mac app reads `IRONPET_MAIN_THREAD_PROBE=<file>`, the iPhone app the launch argument `-mainThreadProbe <file>`. A debug build may
/// be slower while it runs; a pass the probe itself adds is under a millisecond.
public enum MainThreadProbe {
    public static let environmentKey = "IRONPET_MAIN_THREAD_PROBE"
    public static let defaultsKey = "mainThreadProbe"
    public static let defaultThresholdMilliseconds: Double = 16

    /// True while the probe observes the run loop.
    public static var isRunning: Bool { state.lock.withLock { state.running != nil } }

    /// Starts the probe when the environment names an output file. Returns whether it started.
    @discardableResult
    public static func startIfRequested(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let path = environment[environmentKey], !path.isEmpty else { return false }
        return start(file: URL(fileURLWithPath: path))
    }

    /// Starts the probe when `defaults` has a string at `mainThreadProbe`. A launch argument `-mainThreadProbe <file>` puts one there.
    @discardableResult
    public static func startIfRequested(defaults: UserDefaults) -> Bool {
        guard let path = defaults.string(forKey: defaultsKey), !path.isEmpty else { return false }
        return start(file: URL(fileURLWithPath: path))
    }

    #if canImport(Darwin)
    private final class Running {
        let observer: CFRunLoopObserver
        let observerID: Int
        let handle: FileHandle
        var logID: Int?
        let queue = DispatchQueue(label: "ironpet.main-thread-probe")
        init(observer: CFRunLoopObserver, observerID: Int, handle: FileHandle) {
            self.observer = observer
            self.observerID = observerID
            self.handle = handle
        }
    }

    // @unchecked Sendable: `lock` guards `running` and `calls`; `passStart` and `passWall` are touched only on the main thread.
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var running: Running?
        // Touched only on the main thread, by the observer callback.
        var passStart: UInt64 = 0
        var passWall: Double = 0
        var calls: [MainThreadIOProbe.RawCall] = []
    }

    private static let state = State()

    private struct Pass: Codable {
        var start: Double
        var milliseconds: Double
        var database: [MainThreadIOProbe.Call]
    }

    /// Names and groups a pass's calls: one entry for each kind and function, with the summed time and the count.
    private static func grouped(_ raw: [MainThreadIOProbe.RawCall]) -> [MainThreadIOProbe.Call] {
        var order: [String] = []
        var groups: [String: MainThreadIOProbe.Call] = [:]
        for call in raw.map({ $0.resolved() }) {
            let key = "\(call.kind.rawValue) \(call.function ?? "")"
            if var group = groups[key] {
                group.milliseconds += call.milliseconds
                group.count += 1
                groups[key] = group
            } else {
                order.append(key)
                groups[key] = call
            }
        }
        return order.compactMap { groups[$0] }.map { var c = $0; c.milliseconds = (c.milliseconds * 100).rounded() / 100; return c }
    }

    /// Starts the probe, appending to `file`. Call it on the main thread. Does nothing when it already runs.
    @discardableResult
    public static func start(file: URL, thresholdMilliseconds: Double = defaultThresholdMilliseconds) -> Bool {
        precondition(Thread.isMainThread, "MainThreadProbe.start belongs on the main thread")
        guard state.lock.withLock({ state.running == nil }) else { return false }
        // Appends, so an app that a test relaunches keeps its earlier lines. The bench deletes the file before a run.
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file), (try? handle.seekToEnd()) != nil else { return false }
        let id = MainThreadIOProbe.addObserver { call in state.lock.withLock { state.calls.append(call) } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let activities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 0) { _, activity in
            if activity == .entry || activity == .afterWaiting {
                state.passStart = DispatchTime.now().uptimeNanoseconds
                state.passWall = Date().timeIntervalSince1970
                state.lock.withLock { state.calls.removeAll(keepingCapacity: true) }
                return
            }
            // A loop that exits right after `beforeWaiting` (a nested loop ends) must not count its sleep as a pass.
            let began = state.passStart
            state.passStart = 0
            guard began != 0 else { return }
            let ms = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1_000_000
            guard ms >= thresholdMilliseconds else { return }
            let calls = state.lock.withLock { state.calls }
            guard let running = state.lock.withLock({ state.running }) else { return }
            let start = state.passWall, length = (ms * 10).rounded() / 10
            // Naming the calling functions is slow, so it happens on the probe's own queue.
            running.queue.async {
                let pass = Pass(start: start, milliseconds: length, database: grouped(calls))
                guard var line = try? encoder.encode(pass) else { return }
                line.append(0x0A)
                try? running.handle.write(contentsOf: line)
            }
        }
        guard let observer else {
            MainThreadIOProbe.removeObserver(id)
            return false
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let running = Running(observer: observer, observerID: id, handle: handle)
        #if DEBUG
        running.logID = MainThreadIOProbe.logToConsole()
        #endif
        state.lock.withLock { state.running = running }
        return true
    }

    /// Waits for the lines the probe has queued to reach the file.
    public static func flush() {
        guard let running = state.lock.withLock({ state.running }) else { return }
        running.queue.sync {}
    }

    /// Removes the observer and closes the file.
    public static func stop() {
        guard let running = state.lock.withLock({ () -> Running? in
            defer { state.running = nil }
            return state.running
        }) else { return }
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), running.observer, .commonModes)
        MainThreadIOProbe.removeObserver(running.observerID)
        if let logID = running.logID { MainThreadIOProbe.removeObserver(logID) }
        running.queue.sync { try? running.handle.close() }
    }
    #else
    private final class State { let lock = NSLock(); var running: Bool? }
    private static let state = State()
    /// The run loop probe needs Core Foundation's run loop observers, so elsewhere it does nothing.
    public static func start(file: URL, thresholdMilliseconds: Double = defaultThresholdMilliseconds) -> Bool { false }
    public static func flush() {}
    public static func stop() {}
    #endif
}
