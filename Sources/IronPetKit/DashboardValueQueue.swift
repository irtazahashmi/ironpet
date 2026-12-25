import Foundation

/// What a `textfield` or `search` tells the script: the id of the handler and the text it runs with. `isSubmit` is true for Return.
public struct DashboardValueEvent: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var action: String
    /// The text. For a secret event it is a password: send it as `secret`, never log or save it.
    public var value: String
    public var isSubmit: Bool
    /// True for the submit of a `securefield`. Such an event is never collapsed into another one.
    public var isSecret: Bool

    public init(action: String, value: String, isSubmit: Bool = false, isSecret: Bool = false) {
        self.action = action
        self.value = value
        self.isSubmit = isSubmit
        self.isSecret = isSecret
    }

    public var description: String {
        "DashboardValueEvent(action: \(action), value: \(isSecret ? "[password]" : value), isSubmit: \(isSubmit), isSecret: \(isSecret))"
    }

    public var debugDescription: String { description }
}

/// Sends the value events of one open dashboard to the Mac one at a time, in the order the person made them. Each send is an async
/// call, and two calls in flight can arrive in either order, which would leave the script with an older text than the field shows.
/// Changes to one field that wait behind a send in progress collapse into the newest one (a change to another field keeps its own place), so fast typing sends fewer requests but never an older
/// text after a newer one. A submit always keeps its place after the changes before it.
@MainActor
public final class DashboardValueQueue {
    private var pending: [DashboardValueEvent] = []
    private var draining = false

    public init() {}

    /// Events not sent yet, for tests.
    public var waiting: [DashboardValueEvent] { pending }

    public func enqueue(_ event: DashboardValueEvent, send: @escaping (DashboardValueEvent) async -> Void) {
        if !event.isSubmit, !event.isSecret, let last = pending.last, !last.isSubmit, last.action == event.action {
            pending[pending.count - 1] = event
        } else {
            pending.append(event)
        }
        guard !draining else { return }
        draining = true
        Task { [weak self] in
            while let next = self?.take() { await send(next) }
            self?.draining = false
        }
    }

    private func take() -> DashboardValueEvent? { pending.isEmpty ? nil : pending.removeFirst() }
}
