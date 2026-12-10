import Foundation

/// Holds the one question a dashboard's script is waiting on: `await ironpet.confirm(text)`.
///
/// The script's thread calls `ask`, which blocks until a client answers with `answer`, the gate closes, or `timeout` passes. A closed
/// gate and a timeout answer false, so a script never waits forever. Nothing in the gate decides who may answer; the dashboards API
/// hands the pending question to the client that has the dashboard open.
package final class ConfirmGate: @unchecked Sendable {
    package struct Question: Equatable, Sendable {
        package var id: String
        package var text: String
    }

    private let condition = NSCondition()
    private var question: Question?
    private var answered: Bool?
    private var closed = false
    private var changeHandler: (@Sendable () -> Void)?
    private let timeout: TimeInterval

    package init(timeout: TimeInterval = 600) { self.timeout = timeout }

    /// Called after a question appears and after it is gone, from any thread.
    package func onChange(_ handler: @escaping @Sendable () -> Void) {
        condition.lock()
        changeHandler = handler
        condition.unlock()
    }

    /// The question the script waits on now, or nil.
    package var pending: Question? {
        condition.lock()
        defer { condition.unlock() }
        return question
    }

    /// Blocks the calling thread until the question is answered. Returns false when the gate is closed or nobody answers in time.
    package func ask(_ text: String) -> Bool {
        condition.lock()
        guard !closed else { condition.unlock(); return false }
        let mine = Question(id: UUID().uuidString, text: text)
        question = mine
        answered = nil
        let handler = changeHandler
        condition.unlock()
        handler?()

        condition.lock()
        let end = Date().addingTimeInterval(timeout)
        while answered == nil, !closed, question == mine, Date() < end { _ = condition.wait(until: end) }
        let result = question == mine ? (answered ?? false) : false
        if question == mine { question = nil }
        answered = nil
        let after = changeHandler
        condition.unlock()
        after?()
        return result
    }

    /// Answers the pending question `id`. False when that question is not pending, such as a second tap or an answer that came late.
    @discardableResult
    package func answer(id: String, _ yes: Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard question?.id == id, answered == nil else { return false }
        answered = yes
        condition.broadcast()
        return true
    }

    /// Releases a waiting `ask` with false, and makes every later `ask` return false at once.
    package func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }
}
