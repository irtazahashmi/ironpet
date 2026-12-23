import Foundation
import IronPetKit

/// One open class dashboard: `export default class extends Dashboard { init(ctx, cx) {...}; render(ctx) {...} }`.
///
/// The instance owns a script context and a thread for as long as the dashboard is open. `init` runs once, the fields the class
/// sets live on `this`, and `cx.timer.every`, `cx.timer.after` and `cx.spawn` keep running until `close()`. `cx.notify()` tells the
/// owner (`onChange`) that the view should be drawn again; the owner then calls `render`. Every step (a render, a handler, a timer
/// callback, each async continuation) has its own time limit. A step that goes over, or throws, ends the instance: its timers stop and
/// `failure` holds the reason.
///
/// Nothing is shared between instances. Two open dashboards, or one dashboard open twice, are separate contexts.
package final class DashboardInstance: @unchecked Sendable {
    package struct Failed: Error, LocalizedError {
        package let message: String
        package var errorDescription: String? { message }
    }

    private let lock = NSCondition()
    private var commands: [Command] = []

    private struct Command {
        var run: () -> Void
        /// Called instead of `run` when the instance closes first, so no caller waits forever.
        var cancel: () -> Void
    }
    private var closed = false
    private var nextDue: Date?
    private var changes = 0
    private var sandbox: DashboardRuntime.Sandbox?
    private var failureMessage: String?
    private var changeHandler: (@Sendable () -> Void)?
    /// The version of the data in the context's `__data`, and how many times data was pushed there. Both are read from any thread.
    private var pushedVersion: Int?
    private var pushes = 0

    package let script: String
    package let allowed: Set<String>
    private let host: DashboardRuntime.Host
    private let gate: ConfirmGate
    private let stepDeadline: TimeInterval
    private let minTimerMilliseconds: Int

    package init(script: String, allowed: Set<String>, host: DashboardRuntime.Host,
                 stepDeadline: TimeInterval = DashboardRuntime.stepDeadline, minTimerMilliseconds: Int = DashboardRuntime.minTimerMilliseconds) {
        self.script = script
        self.allowed = allowed
        var host = host
        let gate = ConfirmGate()
        self.gate = gate
        host.confirm = { gate.ask($0) }
        self.host = host
        self.stepDeadline = stepDeadline
        self.minTimerMilliseconds = minTimerMilliseconds
        // A question appearing or going away is a change the owner should look at, as `cx.notify()` is.
        gate.onChange { [weak self] in
            guard let self else { return }
            lock.lock()
            let handler = changeHandler
            lock.unlock()
            handler?()
        }
    }

    /// What the script waits on: the question `await ironpet.confirm(text)` asked. The thread that runs the script is blocked until
    /// `answer` or `close()`, so the owner reads this without queueing behind a render.
    package var pendingConfirm: ConfirmGate.Question? { gate.pending }

    /// Answers the pending question. False when it is not the pending one any more.
    @discardableResult
    package func answer(id: String, _ yes: Bool) -> Bool { gate.answer(id: id, yes) }

    /// Called on the instance's thread after a step ran `cx.notify()`, and once when the instance fails. Set before `start`.
    package func onChange(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        changeHandler = handler
        lock.unlock()
    }

    /// How many times `render` put data into the context. A render whose data version is the one already there pushes nothing.
    package var dataPushes: Int {
        lock.lock()
        defer { lock.unlock() }
        return pushes
    }

    package var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return failureMessage
    }

    package var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    // MARK: Entry points

    /// Loads the script and runs `init(ctx, cx)` once. Throws when the script does not load or `init` fails.
    /// `version` names `data` (`DashboardStore.snapshot`), so a later `render` with the same version does not send it again.
    package func start(data: [String: Any], version: Int? = nil) async throws {
        spawnThread()
        try await run { instance in
            let sandbox = try DashboardRuntime.Sandbox(script: instance.script, data: data, allowed: instance.allowed, host: instance.host,
                                                       deadline: instance.stepDeadline, effectsEnabled: false,
                                                       minTimerMilliseconds: instance.minTimerMilliseconds)
            guard sandbox.isClass else { throw Failed(message: "this dashboard is not a class that extends Dashboard") }
            instance.sandbox = sandbox
            instance.lock.lock()
            instance.pushedVersion = version
            instance.lock.unlock()
            _ = try instance.step { try sandbox.evaluate("__start()") }
        }
    }

    /// Draws the view again with the dashboard's current saved data. The instance's fields and timers stay as they are. `version` names
    /// `data`: when it is the one the context already holds, the data is not encoded and parsed again. Nil always sends it, which a
    /// render with data of its own (a screenshot's overlay) needs.
    package func render(data: [String: Any], version: Int? = nil) async throws -> DashboardRuntime.Rendered {
        try await run { instance in
            guard let sandbox = instance.sandbox else { throw Failed(message: "the dashboard is not running") }
            instance.lock.lock()
            let current = version != nil && instance.pushedVersion == version
            instance.lock.unlock()
            let text = try instance.step {
                if !current {
                    let dataText = (try? JSONSerialization.data(withJSONObject: data)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    _ = try sandbox.evaluate("(globalThis.__data = JSON.parse(\(DashboardRuntime.jsonStringLiteral(dataText))), 'ok')")
                    instance.lock.lock()
                    instance.pushedVersion = version
                    instance.pushes += 1
                    instance.lock.unlock()
                }
                return try sandbox.evaluate("__render()")
            }
            return try DashboardRuntime.decodeRendered(text, logs: sandbox.logs, allowed: instance.allowed)
        }
    }

    /// Runs the handler a view named, with `cx`, and returns what it asked for. `value` is the text of an input, for its change and submit handlers.
    package func click(handler: String, value: String? = nil) async throws -> DashboardRuntime.Clicked {
        try await run { instance in
            guard let sandbox = instance.sandbox else { throw Failed(message: "the dashboard is not running") }
            let text = try instance.step {
                sandbox.enableEffects()
                defer { sandbox.enableEffects(false) }
                _ = try sandbox.evaluate("(__effects.length = 0, __patch = {}, 'ok')")
                _ = try sandbox.evaluate("__click(\(DashboardRuntime.jsonStringLiteral(handler)), \(DashboardRuntime.valueArgument(value)))")
                return try sandbox.evaluate("__outcome()")
            }
            return try DashboardRuntime.decodeClicked(text, logs: sandbox.logs)
        }
    }

    /// Runs the class's `back(cx)`, under the same time limit as a click. A class without `back` does nothing. The script calls
    /// `cx.notify()` itself, and the owner draws the view again. Effects stay off, so a back gesture writes no saved data.
    package func back() async throws {
        try await run { instance in
            guard instance.sandbox != nil else { throw Failed(message: "the dashboard is not running") }
            _ = try instance.step { try instance.sandbox!.evaluate("__back()") }
        }
    }

    /// Stops the timers and async work and releases the context. Safe to call more than once.
    package func close() {
        lock.lock()
        closed = true
        changeHandler = nil
        lock.broadcast()
        lock.unlock()
        // A question nobody answered resolves false, so the script's thread finishes its step and sees the close.
        gate.close()
    }

    // MARK: Thread

    private func spawnThread() {
        let thread = Thread { [self] in loop() }
        thread.stackSize = 8 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func run<T>(_ body: @escaping (DashboardInstance) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let queued = enqueue(run: { [self] in
                if let message = failure {
                    continuation.resume(throwing: Failed(message: message))
                    return
                }
                do { continuation.resume(returning: try body(self)) } catch {
                    let message = DashboardRuntime.Sandbox.describe(error)
                    fail(message)
                    continuation.resume(throwing: Failed(message: message))
                }
            }, cancel: { continuation.resume(throwing: Failed(message: "the dashboard was closed")) })
            if !queued { continuation.resume(throwing: Failed(message: "the dashboard was closed")) }
        }
    }

    private func enqueue(run: @escaping () -> Void, cancel: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        commands.append(Command(run: run, cancel: cancel))
        lock.broadcast()
        return true
    }

    private func loop() {
        while true {
            lock.lock()
            while !closed, commands.isEmpty, !(nextDue.map { $0 <= Date() } ?? false) {
                if let due = nextDue { _ = lock.wait(until: due) } else { lock.wait() }
            }
            if closed {
                let pending = commands
                commands.removeAll()
                lock.unlock()
                for command in pending { command.cancel() }
                break
            }
            let command = commands.isEmpty ? nil : commands.removeFirst()
            lock.unlock()
            if let command { command.run() } else { runDueTimers() }
        }
        sandbox = nil
    }

    /// How many times the script asked to draw again (`cx.notify()`) or failed. Screenshots compare it before and after a wait.
    package var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return changes
    }

    /// A timer is due now or earlier. It stays true while that timer's callback runs, until its step has finished.
    package var hasOverdueTimer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return nextDue.map { $0 <= Date() } ?? false
    }

    private func runDueTimers() {
        guard let sandbox, failure == nil else { return }
        do { _ = try step { try sandbox.evaluate("__runDue()") } } catch { fail(DashboardRuntime.Sandbox.describe(error)) }
    }

    /// One step with its own time limit. Afterwards it reads what `cx.notify()`, an async failure and the timers did.
    private func step(_ body: () throws -> String) throws -> String {
        guard let sandbox else { throw Failed(message: "the dashboard is not running") }
        sandbox.beginStep(deadline: stepDeadline)
        let result: String
        do { result = try body() } catch {
            if sandbox.stepOver { throw Failed(message: "the script ran too long and was stopped") }
            throw error
        }
        sandbox.beginStep(deadline: stepDeadline)
        let status = try sandbox.evaluate("__status()")
        if let object = (try? JSONSerialization.jsonObject(with: Data(status.utf8))) as? [String: Any] {
            let dirty = object["dirty"] as? Bool == true
            lock.lock()
            let next = (object["next"] as? Double).flatMap { $0 >= 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
            nextDue = next
            if dirty { changes += 1 }
            let handler = changeHandler
            lock.unlock()
            if let message = object["failure"] as? String { throw Failed(message: message) }
            if dirty { handler?() }
        }
        return result
    }

    private func fail(_ message: String) {
        lock.lock()
        guard failureMessage == nil else { lock.unlock(); return }
        failureMessage = message
        nextDue = nil
        changes += 1
        let handler = changeHandler
        lock.unlock()
        handler?()
    }
}
