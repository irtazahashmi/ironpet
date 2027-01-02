import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Reports the database calls that run on the main thread. `Database.read`, `write`, `checkpoint` and `vacuumIncremental` ask
/// `begin(_:)` for a token and end it when they return. With no observer set, `begin` returns nil after one lock-guarded check, so a
/// shipping build pays nothing else. Two things set an observer: `record` (a unit test asserts a code path is off the main thread) and
/// `MainThreadProbe` (the run loop probe, which attaches the calls to the pass that ran them).
///
/// A call keeps only its return addresses while it runs, which costs microseconds. Turning them into a function name (`dladdr` and a
/// demangle) is slow, so it happens afterwards, off the main thread for the run loop probe, and never inside the time the probe measures.
package enum MainThreadIOProbe {
    package enum Kind: String, Codable, Sendable { case read, write }

    package struct Call: Codable, Equatable, Sendable, CustomStringConvertible {
        package init(kind: Kind, milliseconds: Double, function: String?, count: Int = 1) {
            self.kind = kind
            self.milliseconds = milliseconds
            self.function = function
            self.count = count
        }

        package var kind: Kind
        package var milliseconds: Double
        /// The first stack frame outside `Database` and `SyncLog`, without its arguments. Nil where the stack cannot be read.
        package var function: String?
        /// How many calls of this kind and function the entry sums. The run loop probe groups a pass's calls, since one pass can hold
        /// tens of thousands.
        package var count: Int

        package var description: String { "\(kind.rawValue) \(String(format: "%.1f", milliseconds)) ms in \(function ?? "unknown")" }
    }

    /// A call whose function is not yet named.
    package struct RawCall: Sendable {
        package let kind: Kind
        package let milliseconds: Double
        let addresses: [UInt]

        /// Names the calling function. Slow: call it off the main thread.
        package func resolved() -> Call { Call(kind: kind, milliseconds: milliseconds, function: StackNames.callingFunction(addresses)) }
    }

    /// A started call. `Database` calls `end()` when the call returns.
    package struct Token {
        let kind: Kind
        let addresses: [UInt]
        let start: UInt64

        package func end() {
            let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
            MainThreadIOProbe.deliver(RawCall(kind: kind, milliseconds: ms, addresses: addresses))
        }
    }

    // @unchecked Sendable: `lock` guards every field.
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var observers: [Int: @Sendable (RawCall) -> Void] = [:]
        var next = 0
    }

    private static let registry = Registry()

    /// True while any observer is set. Nothing is installed otherwise.
    package static var isActive: Bool {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return !registry.observers.isEmpty
    }

    /// The function `Database` calls for each main-thread call, or nil while no observer is set.
    package static var hook: (@Sendable (RawCall) -> Void)? {
        guard isActive else { return nil }
        let send: @Sendable (RawCall) -> Void = { MainThreadIOProbe.deliver($0) }
        return send
    }

    /// Adds an observer and returns the id that removes it.
    package static func addObserver(_ observer: @escaping @Sendable (RawCall) -> Void) -> Int {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.next += 1
        registry.observers[registry.next] = observer
        return registry.next
    }

    package static func removeObserver(_ id: Int) {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        registry.observers[id] = nil
    }

    /// Called by `Database` on entry. Returns nil unless an observer is set and the caller is the main thread.
    package static func begin(_ kind: Kind) -> Token? {
        guard isActive, Thread.isMainThread else { return nil }
        let addresses = Thread.callStackReturnAddresses.prefix(24).map { $0.uintValue }
        return Token(kind: kind, addresses: addresses, start: DispatchTime.now().uptimeNanoseconds)
    }

    fileprivate static func deliver(_ call: RawCall) {
        registry.lock.lock()
        let observers = Array(registry.observers.values)
        registry.lock.unlock()
        for observer in observers { observer(call) }
    }

    /// Runs `body` and returns every database call it made on the main thread. Calls on other threads are not listed.
    @discardableResult
    package static func record(_ body: () throws -> Void) rethrows -> [Call] {
        let box = CallBox()
        let id = addObserver { box.append($0) }
        defer { removeObserver(id) }
        try body()
        return box.calls.map { $0.resolved() }
    }

    /// Like `record` for a body that awaits. The calls of any other main-thread code that runs while it waits are listed too.
    @discardableResult
    package static func record(_ body: () async throws -> Void) async rethrows -> [Call] {
        let box = CallBox()
        let id = addObserver { box.append($0) }
        defer { removeObserver(id) }
        try await body()
        return box.calls.map { $0.resolved() }
    }

    // @unchecked Sendable: `lock` guards `stored`.
    private final class CallBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [RawCall] = []
        func append(_ call: RawCall) { lock.lock(); stored.append(call); lock.unlock() }
        var calls: [RawCall] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    #if DEBUG
    // @unchecked Sendable: `lock` guards `functions`.
    private final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var functions: Set<String> = []
    }

    /// Logs each calling function once with `NSLog`, so a developer sees main-thread database calls in the console. `MainThreadProbe`
    /// calls it in a debug build, so the console shows them while the probe runs. Returns the observer id.
    package static func logToConsole() -> Int {
        let seen = Seen()
        return addObserver { raw in
            let key = raw.addresses.dropFirst(3).first.map { String($0) } ?? "none"
            seen.lock.lock()
            let first = seen.functions.insert(key).inserted
            seen.lock.unlock()
            if first { NSLog("ironpet: main-thread database %@", raw.resolved().description) }
        }
    }
    #endif
}

/// Turns return addresses into the name of the first function outside the database layer.
enum StackNames {
    #if canImport(Darwin)
    @_silgen_name("swift_demangle")
    private static func swiftDemangle(_ name: UnsafePointer<CChar>?, _ length: UInt, _ output: UnsafeMutablePointer<CChar>?,
                                      _ outputSize: UnsafeMutablePointer<UInt>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

    private static let lock = NSLock()
    // nonisolated(unsafe): every access to `cache` holds `lock`.
    private nonisolated(unsafe) static var cache: [UInt: String] = [:]
    private static let discriminator = try? NSRegularExpression(pattern: #"\((\w+) in _[0-9A-Fa-f]+\)"#)

    private static func demangled(_ symbol: String) -> String {
        guard let raw = symbol.withCString({ swiftDemangle($0, UInt(strlen($0)), nil, nil, 0) }) else { return symbol }
        defer { free(raw) }
        return String(cString: raw)
    }

    /// Names that belong to the call itself: the probe, `Database` and `SyncLog`. `PhoneCacheDatabase` and other types that contain the
    /// word are callers, so the match is on the module-qualified type.
    private static func isInternal(_ name: String) -> Bool {
        name.contains("MainThreadIOProbe") || name.contains("IronPetKit.Database.") || name.contains("IronPetKit.SyncLog")
            || name.contains("IronPetKit.Database ")
    }

    private static func name(of address: UInt) -> String? {
        lock.lock()
        if let known = cache[address] { lock.unlock(); return known.isEmpty ? nil : known }
        lock.unlock()
        var info = Dl_info()
        var result = ""
        if let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0, let symbol = info.dli_sname {
            var name = demangled(String(cString: symbol))
            // A private function demangles as "Type.(name in _HASH)(args)".
            name = discriminator?.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: "$1") ?? name
            result = name
        }
        lock.lock()
        cache[address] = result
        lock.unlock()
        return result.isEmpty ? nil : result
    }

    static func callingFunction(_ addresses: [UInt]) -> String? {
        for address in addresses {
            guard let name = name(of: address), !isInternal(name) else { continue }
            // "closure #1 (A) -> B in Module.Type.function(args) -> R" is named by the function that holds the closure.
            var core = name.components(separatedBy: " in ").last ?? name
            if let open = core.firstIndex(of: "(") { core = String(core[..<open]) }
            if let arrow = core.range(of: " -> ") { core = String(core[..<arrow.lowerBound]) }
            return core
        }
        return nil
    }
    #else
    static func callingFunction(_ addresses: [UInt]) -> String? { nil }
    #endif
}
