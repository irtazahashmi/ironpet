import Foundation

/// How long an `/mcp` call may run before the caller gets a timeout error. A tool that only reads, and `initialize` and `ping`, get
/// `quick`. Everything else may wait for a person (an approval, an app, another device), so it gets `long`, which stays under the stdio
/// bridge's own 120 s timeout.
package struct MCPDeadlines: Sendable {
    package var quick: TimeInterval
    package var long: TimeInterval

    package init(quick: TimeInterval = 30, long: TimeInterval = 110) {
        self.quick = quick
        self.long = long
    }

    package static let standard = MCPDeadlines()

    /// What to do with a message: answer a bad one or a notification at once, or run the call under a deadline.
    package enum Plan {
        case parseError
        case notification
        case call(id: Any, what: String, isToolCall: Bool, seconds: TimeInterval)
    }

    /// Reads the message. It lives in this file, which has no main-actor marker, because the parse must not run on the main thread.
    package func plan(for body: Data) -> Plan {
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], let method = message["method"] as? String else {
            return .parseError
        }
        guard let id = message["id"] else { return .notification }
        let isCall = method == "tools/call"
        let what = isCall ? ((message["params"] as? [String: Any])?["name"] as? String ?? "tool") : method
        return .call(id: id, what: what, isToolCall: isCall, seconds: seconds(for: message))
    }

    /// The seconds for a parsed JSON-RPC message.
    package func seconds(for message: [String: Any]) -> TimeInterval {
        switch message["method"] as? String {
        case "initialize", "ping": return quick
        case "tools/call":
            let name = (message["params"] as? [String: Any])?["name"] as? String ?? ""
            return MCPEndpoint.quickTools.contains(name) ? quick : long
        default: return long
        }
    }
}

/// Lets a call answer once, whichever of the work and the deadline finishes first. Two answers would write two HTTP responses on one connection.
final class AnswerOnce: @unchecked Sendable { // every field is guarded by `lock`
    private let lock = NSLock()
    private var answered = false
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private let respond: (String, Data) -> Void

    init(_ respond: @escaping (String, Data) -> Void) { self.respond = respond }

    func attach(work: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock(); defer { lock.unlock() }
        if answered {
            // One side answered before the tasks were attached, so neither could cancel the other. Stop both: the answered one is a no-op.
            work.cancel()
            timer.cancel()
            return
        }
        self.work = work
        self.timer = timer
    }

    /// True for the first caller only.
    private func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if answered { return false }
        answered = true
        return true
    }

    /// The answer of the work. Stops the timer.
    func finish(_ status: String, _ body: Data) {
        guard claim() else { return }
        lock.lock(); let timer = self.timer; lock.unlock()
        timer?.cancel()
        respond(status, body)
    }

    /// The deadline passed. Answers with the timeout and cancels the work, unless the work answered first.
    func expire(_ status: String, _ body: Data, onWin: () -> Void) {
        guard claim() else { return }
        lock.lock(); let work = self.work; lock.unlock()
        work?.cancel()
        onWin()
        respond(status, body)
    }
}
