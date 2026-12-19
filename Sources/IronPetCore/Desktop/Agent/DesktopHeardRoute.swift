import Foundation

/// What the agent is doing when a sentence arrives. The helper listens in every one of these states while the mode is on.
package enum DesktopHeardState: Equatable, CaseIterable {
    case idle
    /// A model request is in flight.
    case requestInFlight
    /// An action runs.
    case acting
    /// A `wait` is running.
    case waiting
    /// A yes or no question is open.
    case approvalPending
    /// The turn after the last action, which checks the result.
    case checkTurn
    /// The helper's own voice is playing.
    case speaking
    /// A single command with no model turn runs.
    case fastPath
}

/// What a heard sentence does in each agent state. Real words are never ignored: they stop, answer, wake a wait, join the queue or start
/// a request. Only noise is dropped, and it is marked as not sent.
package enum DesktopHeardRoute {
    package enum Outcome: Equatable {
        /// A stop word: the request stops at once. `rest` is a new request when the sentence had more after the stop word.
        case stop(rest: String)
        /// A bare wait word: the request pauses at once.
        case pause
        /// A clear yes or no to the open question.
        case answer(Bool)
        /// Not delivered, with the reason the card and the Helper log give.
        case notSent(String)
        /// Joins the running task's queue, delivered at its next step.
        case queue
        /// Wakes the `wait`, and is delivered with the wake.
        case wakeWait
        /// Joins the queue as the next command, run when the single command ends.
        case queueNext
        /// Nothing runs: it starts a request.
        case start
        /// Noise: dropped and marked.
        case drop
        /// A lone hold-on word with nothing running: nothing to wait for, so no request starts. The Helper log says so.
        case ignoredIdle
    }

    package static let waitingForAnswer = "I was waiting for yes or no."

    /// `taskRunning` matters for `.speaking`: the helper's voice can play with no task behind it.
    package static func outcome(transcript: String, verdict: VoiceGateVerdict, state: DesktopHeardState, taskRunning: Bool = true) -> Outcome {
        // Stop and wait words interrupt a running task only. With nothing running, the whole sentence is words ("pause it", "stop the
        // music"), except a lone hold-on word, which has nothing to act on. These sentences skip the gate, as in every state.
        if state == .idle || (state == .speaking && !taskRunning), DesktopInterrupt.isInterruptWord(transcript) {
            return DesktopInterrupt.isLoneHoldOn(transcript) ? .ignoredIdle : .start
        }
        switch DesktopInterrupt.classify(transcript) {
        case .stop(let rest): return .stop(rest: rest)
        case .wait(let rest) where rest.isEmpty: return .pause
        case .wait(let rest): return words(rest, verdict: verdict, state: state)
        case .none, .retry: return words(transcript, verdict: verdict, state: state)
        }
    }

    private static func words(_ text: String, verdict: VoiceGateVerdict, state: DesktopHeardState) -> Outcome {
        guard verdict.sends else { return .drop }
        switch state {
        case .idle: return .start
        case .approvalPending:
            switch DesktopAnswer.verdict(text) {
            case .yes: return .answer(true)
            case .no: return .answer(false)
            case .unclear: return .notSent(waitingForAnswer)
            }
        case .waiting: return .wakeWait
        case .fastPath: return .queueNext
        case .requestInFlight, .acting, .checkTurn, .speaking: return .queue
        }
    }
}

/// The sentences heard while a task runs, in order. Each item ends exactly once: delivered to the model at a step, run as the next
/// command, or marked not sent. The queue holds at most `limit` items, and a sixth is refused.
package struct DesktopHeardQueue: Equatable, ExpressibleByArrayLiteral {
    package static let limit = 5
    package static let tooManyText = "too many at once; say it again."

    package enum End: Equatable {
        case delivered
        case started
        case notSent(String)
    }

    package struct Item: Equatable {
        package var id: Int
        package var text: String
        package var arrived: Date
        package var end: End?
    }

    package enum Added: Equatable {
        case queued(id: Int)
        case tooMany
    }

    package private(set) var items: [Item] = []
    private var nextID = 1

    package init() {}
    package init(arrayLiteral elements: DesktopSpoken...) {
        for element in elements { _ = add(element.text, arrived: element.arrived) }
    }

    /// The items nobody has read, run or dropped yet.
    package var pending: [Item] { items.filter { $0.end == nil } }
    package var isEmpty: Bool { pending.isEmpty }
    package var count: Int { pending.count }

    @discardableResult
    package mutating func add(_ text: String, arrived: Date) -> Added {
        guard pending.count < Self.limit else {
            let id = nextID
            nextID += 1
            items.append(Item(id: id, text: text, arrived: arrived, end: .notSent(Self.tooManyText)))
            return .tooMany
        }
        let id = nextID
        nextID += 1
        items.append(Item(id: id, text: text, arrived: arrived))
        return .queued(id: id)
    }

    /// The pending items, in order, for the model's next step. Each is delivered once.
    package mutating func deliver() -> [DesktopSpoken] {
        var taken: [DesktopSpoken] = []
        for index in items.indices where items[index].end == nil {
            items[index].end = .delivered
            taken.append(DesktopSpoken(text: items[index].text, arrived: items[index].arrived))
        }
        return taken
    }

    /// The pending items as one new command, run when the request ends. Each is started once.
    package mutating func startNext() -> String? {
        var texts: [String] = []
        for index in items.indices where items[index].end == nil {
            items[index].end = .started
            texts.append(items[index].text)
        }
        return texts.isEmpty ? nil : texts.joined(separator: " ")
    }

    /// Ends every pending item as not sent.
    package mutating func drop(_ reason: String) {
        for index in items.indices where items[index].end == nil { items[index].end = .notSent(reason) }
    }

    /// Ends one pending item as not sent. A no-op for an item that ended already.
    package mutating func drop(id: Int, _ reason: String) {
        if let index = items.firstIndex(where: { $0.id == id && $0.end == nil }) { items[index].end = .notSent(reason) }
    }
}
