import Foundation

/// How a request ended.
package struct DesktopAgentResult: Equatable {
    package enum Kind: String, Equatable { case done, failed, stopped, declined, ignored }

    package var kind: Kind
    /// How it ran: "fast path, no model call", or the model's name.
    package var path: String
    /// One sentence for the pill and the log.
    package var summary: String
    /// The actions that ran and succeeded, in order, by tool name. Never the text that was typed.
    package var actions: [String]
    /// The request went to the main agent with `hand_over`. Its answer comes in the chat, so nothing is said aloud for it.
    package var handedOver: Bool

    package init(kind: Kind, path: String, summary: String, actions: [String] = [], handedOver: Bool = false) {
        self.kind = kind
        self.path = path
        self.summary = summary
        self.actions = actions
        self.handedOver = handedOver
    }
}

/// The desktop agent: carries out one spoken request on screen. It has its own small context and calls the model directly, never
/// through a chat turn. A phrase like "scroll down" runs with no model call. Everything else goes to the model, whose tool calls run
/// the moment they finish streaming. The loop owns confirmation, the marker, pausing and stopping. What the screen is and which model
/// answers are behind `DesktopScreen` and `DesktopModelProvider`.
@MainActor
package final class DesktopAgent {
    package enum State: Equatable { case idle, thinking, acting, paused, confirming }
    /// When the question that waits was asked, so a yes can be checked against the agent's own voice since then.
    private var confirmingSince: Date?

    package var screen: DesktopScreen
    package var fastPath: DesktopFastPath
    /// The model, or nil when its key is missing.
    package var makeProvider: () -> DesktopModelProvider? = { nil }
    /// Said when `makeProvider` has none.
    package var missingKey = "There is no Anthropic key. Add one in Settings, under the built-in agent."
    /// Asks the user a yes or no question and waits. A spoken or clicked yes returns true. Anything else, or `dismissConfirmation`,
    /// returns false.
    package var confirm: (String) async -> Bool = { _ in false }
    /// Ends a question that is waiting, because the request was stopped.
    package var dismissConfirmation: () -> Void = {}
    /// Moves the orange marker to a screen point, or hides it for nil.
    package var showMarker: (DesktopPoint?) -> Void = { _ in }
    /// What to draw for the element the next action touches (outline, label, click or drag effect), or nil to clear it. Drawn while the
    /// action runs: nothing waits for it.
    package var showTarget: (DesktopHighlight?) -> Void = { _ in }
    /// What the agent is doing now, for the pet, the lantern and the capsule.
    package var onPresence: (DesktopPresence) -> Void = { _ in }
    /// Asks the main chat agent. Nil when there is none, and the tool then says so.
    package var mainAsker: DesktopMainAsker?
    /// The main agent's name, for "Asking <name>…".
    package var mainAgentName: () -> String = { "the main agent" }
    /// The name for a hand over, when it is not the one `ask_main_agent` asks: the agent whose chat takes the request. Nil uses `mainAgentName`.
    package var handoverAgentName: (() -> String)?
    /// Passes a request to the main agent's chat and says whether the chat took it. Nil when there is none, and the tool then says so.
    package var handOver: ((DesktopHandoverRequest) async -> DesktopHandoverResult)?
    /// The chat started this request (`desktop_do`) and waits for it, so it must not wait on that chat turn in return.
    package var startedByChat = false
    /// What the agent's voice is saying, so it does not hear itself.
    package var echo = DesktopEchoGuard()
    /// The user spoke over the agent's voice, so the voice stops.
    package var onBargeIn: () -> Void = {}
    /// The Failed capsule shows: "try again" does what its button does.
    package var retryActive = false
    /// Whether the screen is locked. A locked Mac gets a plain answer before anything is read.
    package var locked: () -> Bool = { false }
    package static let lockedMessage = "The Mac is locked, so I cannot see or use the screen."
    /// The latest answers from the main agent, so text taken from them is typed only after a yes. In memory only.
    private var mainAnswers: [String] = []
    /// A question to the main agent is waiting.
    package var askingMain: Bool { mainAsker?.pending == true }
    /// A short line for the pill while the request runs.
    package var onStatus: (String) -> Void = { _ in }
    package var onState: (State) -> Void = { _ in }
    /// Where the timing table goes. The app writes it to ironpet's log.
    package var writeLog: (String) -> Void = { _ in }
    package var now: () -> Date = { Date() }
    /// Sleeps for a number of seconds. A test replaces it to move `now` instead of waiting.
    package var sleeper: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    package var maxTurns = 40
    /// Blind actions (drag and click_at) allowed before a screenshot shows what they did.
    package var blindLimit = 3
    /// Screenshots one request may take, asked for or owed.
    package var screenshotLimit = 30
    /// Pictures kept in the history of one request. Dropping one changes the start of the prompt, so the provider's prompt cache is
    /// rewritten from there. 30 equals `screenshotLimit`, so nothing is dropped within a request (REPORT.md, S155). At about 2,100
    /// tokens a picture, 30 pictures and the text are about 110 k tokens, inside a 200 k context window.
    package var pictureHistoryLimit = 30

    package private(set) var state: State = .idle {
        didSet { if state != oldValue { onState(state) } }
    }
    package var isRunning: Bool { state != .idle }

    private var input = DesktopInputGuard()
    private var task: Task<DesktopAgentResult, Never>?
    private var stopped = false
    private var declined = false
    private var stateBeforePause: State = .acting
    private var lastCalls: [DesktopToolCall] = []
    private var lastRequest = ""
    private var replayable: [DesktopToolCall] = []
    private var blindSinceShot = 0
    private var screenshots = 0
    private var shotOwed = false
    /// How the request that ran last ended, for the log, and what a "continue" picks up after the turn limit.
    private var endReason = ""
    private var turnsUsed = 0
    private var finalLookGiven = false
    private var repeatCount = 0
    private var lastSignature = ""
    private var limitNote: String?
    private var finalLook = false
    /// The tree and the picture the model saw last, to tell it when an action changed neither.
    private var lastTreeShown: String?
    private var lastShot: Data?
    private var timing = DesktopTiming()
    private var turnResults: [DesktopMessage.Result] = []
    private var finished: String?
    private var actionLog: [String] = []
    /// What ran since the last request was kept, as short lines for the conversation. Early actions of a live request are in it too.
    private var memoryActions: [String] = []
    private var conversation = DesktopConversation()
    /// Holds the model's actions of a request the live session started before the user was sure to be done.
    private var gate: DesktopActionGate?
    /// A wait_for_reply ran this turn. The model wrote the rest of the turn without knowing the reply, so the rest does not run.
    private var replyUnread = false
    /// The agent watches for a reply. Nothing is pressed, so the user's input does not pause it.
    private var waiting = false
    /// Sentences the user said while the request ran, until the model has read them.
    private var spoken: [DesktopSpoken] = []
    /// The user's own words of this request, without the note about early actions.
    private var userWords = ""
    /// Every sentence the model has read, in order, and how many of them a hand over already carried.
    private var saidSoFar: [String] = []
    private var sentSaid = 0
    /// The request's own words already went to the main agent.
    private var wordsSent = false
    /// The request is handed over: every later call returns "skipped" until a new sentence ends it.
    private var handedOver = false
    /// What each mid-task sentence led to, written to the log when the request ends.
    private var midTask: [MidTask] = []
    /// New words are being said right now. The next action waits for them (at most `maxHold`), and sound with no words never sets this.
    package var speechInProgress = false
    /// The longest an action waits for words that are still being said.
    package var maxHold: TimeInterval = 5
    /// The optional "Only respond to my voice" check goes here: a sentence it refuses never reaches the model. It accepts everything today.
    package var acceptsSentence: (String) -> Bool = { _ in true }

    private struct MidTask {
        var arrived: Date
        var seen: Date?
        var actionsAtSeen = 0
        var outcome: String?
    }

    /// Earlier requests that the next request would carry along.
    package var earlierRequests: Int { conversation.count(at: now()) }

    /// Forgets the earlier requests: the next one starts with no history.
    package func newConversation() { conversation.clear() }

    /// Drops the actions of a live request that ended before it became one, when nothing is running.
    package func discardUnrecordedActions() { if state == .idle { memoryActions = [] } }

    /// Whisper writes these for silence and noise. They are never requests.
    private static let phantoms: Set<String> = ["", "thank you", "thanks for watching", "thank you for watching", "you", "bye", "okay"]

    package init(screen: DesktopScreen, fastPath: DesktopFastPath = DesktopFastPath()) {
        self.screen = screen
        self.fastPath = fastPath
    }

    // MARK: Entry

    /// Starts a request from a transcript. This is the entry the voice shortcut uses, and the one the voice router and `desktop_do`
    /// call. Returns the task so a caller can wait for the result.
    @discardableResult
    package func start(transcript: String, timing: DesktopTiming = DesktopTiming(), gate: DesktopActionGate? = nil) -> Task<DesktopAgentResult, Never>? {
        guard state == .idle else { return nil }
        // Set before the task runs, so a second call cannot start while this one waits for its first turn.
        state = .thinking
        stopped = false
        let task = Task { await self.run(transcript: transcript, timing: timing, gate: gate) }
        self.task = task
        return task
    }

    /// Runs a request to its end and returns how it went. The timing table is written to the log first.
    package func run(transcript: String, timing: DesktopTiming, gate: DesktopActionGate? = nil) async -> DesktopAgentResult {
        state = .thinking
        self.gate = gate
        declined = false
        input.reset()
        blindSinceShot = 0
        screenshots = 0
        shotOwed = false
        endReason = ""
        turnsUsed = 0
        finalLookGiven = false
        repeatCount = 0
        lastSignature = ""
        lastTreeShown = nil
        lastShot = nil
        replayable = []
        finished = nil
        actionLog = []
        spoken = []
        midTask = []
        userWords = (transcript.components(separatedBy: DesktopLiveSession.alreadyDoneMarker).first ?? transcript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        saidSoFar = []
        sentSaid = 0
        wordsSent = false
        handedOver = false
        self.timing = timing
        screen.reset()
        var result = await execute(transcript)
        await screen.finish()
        result.actions = actionLog
        result.handedOver = handedOver && finished != nil && result.kind == .done
        // A request the live session started early ends only once the user is done. One whose user talked on is dropped, whatever it did.
        if let gate {
            if await gate.wait() == false { result = DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.") }
            self.gate = nil
        }
        remember(transcript, result: result)
        logMidTask(result: result)
        writeTiming(timing, result: result)
        showMarker(nil)
        showTarget(nil)
        stopped = false
        state = .idle
        task = nil
        return result
    }

    // MARK: Speech while the request runs

    /// A sentence the user said. While a request runs, "stop" and "wait" act at once and anything else waits for the model's next step.
    /// While a question waits, only a clear yes or no answers it. With nothing running, the sentence is a new request.
    /// `heardAt` is when its words were first heard, so a sentence that was decoded late is still judged by when it was said.
    package func hear(_ text: String, heardAt: Date? = nil, path: String = "hear") -> DesktopHeard {
        speechInProgress = false
        let arrived = now()
        // The app's own voice through the speakers is never a request, an interruption or an answer.
        if echo.isEcho(text, from: (heardAt ?? arrived).addingTimeInterval(-DesktopEchoGuard.lag), to: arrived, path: path) { return .ignored }
        guard !Self.phantoms.contains(DesktopFastPath.normalize(text)), acceptsSentence(text) else { return .ignored }
        // The user talks over the agent's voice: it stops at once.
        if echo.isSpeaking { onBargeIn() }
        let kind = DesktopInterrupt.classify(text, retryActive: retryActive)
        switch state {
        case .idle:
            if kind == .retry { return .retry }
            if case .stop(let rest) = kind { return rest.isEmpty ? .ignored : .request(rest) }
            if case .wait(let rest) = kind { return rest.isEmpty ? .ignored : .request(rest) }
            return .request(text)
        case .confirming:
            if case .stop(let rest) = kind {
                noteMidTask(arrived, "stopped")
                stop(reason: "you said stop")
                return .stopped(rest: rest)
            }
            switch DesktopAnswer.verdict(text) {
            case .yes:
                // The question may take seconds to read out, so a yes is judged against everything said since it was asked.
                if let since = confirmingSince, echo.isEcho(text, from: since, to: arrived, path: "answer") { return .ignored }
                noteMidTask(arrived, "confirmed"); return .answered(true)
            case .no: noteMidTask(arrived, "declined"); return .answered(false)
            case .unclear: noteMidTask(arrived, "ignored, not a clear yes or no"); return .ignored
            }
        case .thinking, .acting, .paused:
            switch kind {
            case .stop(let rest):
                noteMidTask(arrived, "stopped")
                stop(reason: "you said stop")
                return .stopped(rest: rest)
            case .wait(let rest) where rest.isEmpty:
                noteMidTask(arrived, "paused")
                pause()
                return .paused
            case .wait(let rest):
                // "Wait, open the browser": the rest is for the model, and the pause the first word may have caused ends.
                if state == .paused { resume() }
                spoken.append(DesktopSpoken(text: rest, arrived: arrived))
                midTask.append(MidTask(arrived: arrived))
                return .queued
            case .none, .retry:
                spoken.append(DesktopSpoken(text: text, arrived: arrived))
                midTask.append(MidTask(arrived: arrived))
                return .queued
            }
        }
    }

    /// The sentences nobody read before the request ended, as one new request, or nil.
    package func takeLeftover() -> String? {
        guard !spoken.isEmpty else { return nil }
        let text = spoken.map(\.text).joined(separator: " ")
        spoken = []
        for index in midTask.indices where midTask[index].outcome == nil { midTask[index].outcome = "the request ended first, so it became a new request" }
        return text
    }

    private func noteMidTask(_ arrived: Date, _ outcome: String) {
        timing.add("mid-task message", ms: 0, note: DesktopMidTaskLog.note(seenAfter: nil, outcome: outcome))
    }

    /// The sentences the model has not read yet. Reading them is what lets the next action run.
    private func takeSpoken() -> [DesktopSpoken] {
        let taken = spoken
        spoken = []
        saidSoFar += taken.map(\.text)
        let seen = now()
        for index in midTask.indices where midTask[index].seen == nil && midTask[index].outcome == nil {
            midTask[index].seen = seen
            midTask[index].actionsAtSeen = actionLog.count
        }
        return taken
    }

    private func logMidTask(result: DesktopAgentResult) {
        for entry in midTask {
            let outcome: String
            if let given = entry.outcome {
                outcome = given
            } else if result.kind == .stopped {
                outcome = "then the request was stopped"
            } else {
                let after = actionLog.count - entry.actionsAtSeen
                outcome = after > 0 ? "then \(after) action(s) ran" : "then no action ran, the model answered or ended"
            }
            let ms = entry.seen.map { $0.timeIntervalSince(entry.arrived) * 1000 }
            timing.add("mid-task message", ms: ms ?? 0, note: DesktopMidTaskLog.note(seenAfter: ms, outcome: outcome))
        }
        midTask = []
    }

    /// Holds an action while words are still being said or the model has not read a sentence. Nil when it may run.
    private func heldForSpeech() async -> DesktopToolResult? {
        var waited = 0.0
        while speechInProgress, spoken.isEmpty, waited < maxHold, !stopped {
            await sleeper(0.02)
            waited += 0.02
        }
        guard !spoken.isEmpty, !stopped else { return nil }
        return DesktopToolResult(text: "held: the user said something new, so this action did not run. Read it in the next message, then decide.", isError: true, how: "held")
    }

    /// What the next model message says about the new sentences and what already ran.
    private func spokenNote(_ said: [DesktopSpoken]) -> String {
        var note = "\n\nThe user said while you were working: " + said.map { "\"\($0.text)\"" }.joined(separator: " then ") + "\n"
        if !memoryActions.isEmpty { note += "These actions already ran and stay done: " + memoryActions.joined(separator: "; ") + ".\n" }
        note += "Continue, change course, or call done to stop. If it was not meant for you, carry on."
        return note
    }

    // MARK: Live requests

    /// A live request begins: the next early actions and the model request share `timing`, and the screen forgets the last request.
    package func beginLive(timing: DesktopTiming) {
        self.timing = timing
        memoryActions = []
        screen.reset()
    }

    /// The calls for a spoken clause when it is a fast-path phrase, with "again" repeating the last request.
    package func parseFast(_ text: String) -> [DesktopToolCall]? { fastPath.parse(text, last: lastCalls) }

    /// Whether the calls may run before the user is sure to be done. An open_app whose name another app's name continues waits.
    package func canRunEarly(_ calls: [DesktopToolCall]) -> Bool {
        !calls.contains { $0.name == "open_app" && fastPath.appNameContinues($0.args["name"] as? String ?? "") }
    }

    /// Runs the calls of clauses the user finished while still talking, on the front window. They go through the same checks as any
    /// call (the marker, the question, pausing, stopping). Returns the first failure, or nil. Runs nothing and returns an error while a request runs.
    package func runEarly(_ calls: [DesktopToolCall]) async -> String? {
        // A dropped model request ends a moment after `stop`, so give it up to 2 s before giving up on the early command.
        var waited = 0
        while state != .idle, waited < 200 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        guard state == .idle else { return "Another request is running." }
        setRunning(.acting)
        defer {
            if state != .paused { state = .idle }
            stopped = false
            showMarker(nil)
            showTarget(nil)
        }
        for call in calls {
            let result = await runCall(call)
            if result.isError { return result.text }
        }
        lastCalls = calls
        return nil
    }

    /// Writes the timing table of a live request that ended without a model call.
    package func logLive(_ timing: DesktopTiming, request: String, result: DesktopAgentResult) {
        remember(request, result: result)
        writeTiming(timing, result: result)
    }

    /// The timing table in parts that each fit the system log's entry size (about 1 KB), with the turn count, the screenshots used and
    /// why the request ended in the last one, so a long request keeps its end.
    private func writeTiming(_ timing: DesktopTiming, result: DesktopAgentResult) {
        let footer = "turns \(turnsUsed), screenshots \(screenshots), ended: \(endReason.isEmpty ? result.kind.rawValue : endReason)"
        for part in timing.tableParts(path: result.path, result: result.kind.rawValue, footer: footer) { writeLog(part) }
    }

    /// Keeps a finished request for the next ones. A request nobody made (noise, a dropped guess) is not kept.
    private func remember(_ transcript: String, result: DesktopAgentResult) {
        defer { memoryActions = [] }
        // A missing key or an unavailable screen (path "error") is not a request the model saw.
        guard result.kind != .ignored, result.path != "error" else { return }
        // A live request carries a note of the actions it already ran. Those are in `memoryActions`, so the words are what comes before.
        let words = transcript.components(separatedBy: DesktopLiveSession.alreadyDoneMarker).first ?? transcript
        conversation.add(request: words, actions: memoryActions, answer: result.summary, at: now())
    }

    // MARK: Pause and stop

    /// The user's own keyboard or mouse. Pauses a running request, or stops it on Esc twice.
    /// `userData` is the event's user-data field. An event ironpet posted itself carries `DesktopInputGuard.ownEventMarker` and is ignored.
    package func receive(_ event: DesktopInputGuard.Event, userData: Int64 = 0) {
        if userData == DesktopInputGuard.ownEventMarker { return }
        // A hover holds the pointer until the user takes it. The agent's own pointer events carry the marker and never get here.
        switch event {
        case .mouseMoved(let distance): if distance > Self.userMouseTravel { screen.userTookMouse() }
        case .mouseDown, .scroll: screen.userTookMouse()
        case .key: break
        }
        switch input.handle(event, at: now(), running: state == .thinking || state == .acting || state == .paused, confirming: state == .confirming,
                            waiting: waiting) {
        case .none: break
        case .pause: pause()
        case .stop: stop(reason: "Esc twice")
        }
    }

    /// Smaller moves are a jostled mouse, which the pointer's own rounding can also cause.
    private static let userMouseTravel = 4.0

    package func pause() {
        guard state == .thinking || state == .acting else { return }
        stateBeforePause = state
        state = .paused
        onPresence(.paused)
        onStatus("Paused. Press the shortcut to continue, or Esc twice to stop.")
    }

    package func resume() {
        guard state == .paused else { return }
        state = stateBeforePause
        onPresence(.onTheWay)
        onStatus("Continuing")
    }

    /// Stops the request. The next action does not run, and a question that waits is answered no.
    package func stop(reason: String) {
        guard state != .idle else { return }
        stopped = true
        // A sentence the model never read is dropped with the request, so it does not come back as a new request after the stop.
        for index in midTask.indices where midTask[index].outcome == nil && midTask[index].seen == nil { midTask[index].outcome = "dropped by the stop" }
        spoken = []
        task?.cancel()
        dismissConfirmation()
        showMarker(nil)
        showTarget(nil)
    }

    /// Sets the running state without undoing a pause that landed meanwhile. A paused request keeps the new state for its resume.
    private func setRunning(_ new: State) {
        if state == .paused { stateBeforePause = new } else { state = new }
    }

    private func waitIfPaused() async {
        while state == .paused, !stopped { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    // MARK: The request

    private func execute(_ transcript: String) async -> DesktopAgentResult {
        // A stop that landed between start() and here is not lost.
        if stopped { return DesktopAgentResult(kind: .stopped, path: "stopped", summary: "Stopped.") }
        let normalized = DesktopFastPath.normalize(transcript)
        if Self.phantoms.contains(normalized) { return DesktopAgentResult(kind: .ignored, path: "ignored", summary: "Heard no request.") }
        if locked() { return DesktopAgentResult(kind: .failed, path: "locked", summary: Self.lockedMessage) }
        if let problem = screen.unavailable { return DesktopAgentResult(kind: .failed, path: "error", summary: problem) }
        let again = DesktopFastPath.isAgain(transcript)
        if let calls = fastPath.parse(transcript, last: lastCalls) {
            setRunning(.acting)
            onStatus("Running")
            var summary = "Done."
            var kind = DesktopAgentResult.Kind.done
            for call in calls {
                let result = await runCall(call)
                if result.isError { summary = result.text; kind = result.declined ? .declined : (stopped ? .stopped : .failed); break }
            }
            if kind == .done { lastCalls = calls }
            return DesktopAgentResult(kind: kind, path: again ? "fast path (again)" : "fast path, no model call", summary: summary)
        }
        var request = again && !lastRequest.isEmpty ? lastRequest : transcript
        // "continue" after the turn limit goes on with the request that stopped, from the screen as it is now.
        var resumeNote = ""
        if let note = limitNote, !lastRequest.isEmpty, ["continue", "go on", "keep going", "carry on"].contains(DesktopFastPath.normalize(transcript)) {
            request = lastRequest
            resumeNote = "\n\n" + note
        }
        limitNote = nil
        guard let provider = makeProvider() else { return DesktopAgentResult(kind: .failed, path: "error", summary: missingKey) }
        let path = provider.name
        var sent = request + resumeNote
        if let earlier = conversation.earlier(at: now()) {
            sent += "\n\n" + earlier
            timing.add("conversation", ms: 0, note: "\(conversation.count(at: now())) earlier request(s) sent along")
        }
        setRunning(.acting)
        onStatus("Reading the window")
        var history: [DesktopMessage] = []
        let tree = await readTree(label: "tree read")
        if let failure = tree.failure, !tree.noApp { return DesktopAgentResult(kind: .failed, path: path, summary: failure) }
        lastTreeShown = tree.shown
        history.append(.user(DesktopAgentPrompt.firstMessage(request: sent, screen: tree.text, now: now())))
        var lastText = ""
        let turnLimit = max(maxTurns, provider.turnLimit ?? 0)
        for turn in 1...turnLimit {
            turnsUsed = turn
            await waitIfPaused()
            if stopped { return DesktopAgentResult(kind: .stopped, path: path, summary: "Stopped.") }
            turnResults = []
            replyUnread = false
            setRunning(.thinking)
            onStatus("Thinking")
            let started = now()
            let outcome: DesktopTurn
            do {
                outcome = try await provider.turn(history: history, system: DesktopAgentPrompt.system, tools: DesktopAgentTools.all) { [weak self] call in
                    guard let self else { return DesktopToolResult(text: "stopped", isError: true) }
                    return await self.handle(call)
                }
            } catch is CancellationError {
                return DesktopAgentResult(kind: .stopped, path: path, summary: "Stopped.")
            } catch {
                if stopped { return DesktopAgentResult(kind: .stopped, path: path, summary: "Stopped.") }
                return DesktopAgentResult(kind: .failed, path: path, summary: error.localizedDescription)
            }
            timing.add("model turn \(turn) headers", ms: outcome.headers * 1000)
            if let first = outcome.firstCall { timing.add("model → 1st action (turn \(turn))", ms: first * 1000, note: outcome.calls.first?.name ?? "") }
            timing.add("model turn \(turn) stream end", since: started, note: outcome.stopReason)
            lastText = outcome.text
            if stopped { return DesktopAgentResult(kind: .stopped, path: path, summary: "Stopped.") }
            if declined { return DesktopAgentResult(kind: .declined, path: path, summary: "Cancelled. You said no.") }
            // A sentence that arrived during this turn is read before the request can end.
            let said = takeSpoken()
            if said.isEmpty {
                if let done = finished {
                    // After acting on pixels the model has not seen the result yet. It gets one more turn with the picture before it reports.
                    if shotOwed, !finalLookGiven, screenshots < screenshotLimit {
                        finalLookGiven = true
                        finished = nil
                        finalLook = true
                        timing.add("final look", ms: 0, note: "done was called after acting on pixels, one more turn with a picture")
                    } else {
                        endReason = "done"
                        lastRequest = request; lastCalls = replayable
                        return DesktopAgentResult(kind: .done, path: path, summary: done)
                    }
                }
                if outcome.stopReason == "refusal" { return DesktopAgentResult(kind: .failed, path: path, summary: "The model declined this request.") }
                if turnResults.isEmpty { return DesktopAgentResult(kind: .done, path: path, summary: lastText.isEmpty ? "Done." : lastText) }
            } else {
                finished = nil
                timing.add("mid-task message read", ms: 0, note: "\(said.count) sentence(s) went to the model")
            }
            let next = await readTree(label: "tree read")
            var shot: Data?
            if shotOwed, screenshots < screenshotLimit {
                let result = await perform(DesktopToolCall(name: "screenshot"), label: "auto screenshot")
                shot = result.image
            }
            shotOwed = false
            noteUnchanged(tree: next.shown, shot: shot)
            let treeBefore = lastTreeShown, shotBefore = lastShot
            lastTreeShown = next.shown
            if let shot { lastShot = shot }
            var screenText = next.shown + (said.isEmpty ? "" : spokenNote(said))
            if finalLook {
                finalLook = false
                screenText += "\n(You called done right after acting on the picture. Look at the new screenshot first. If the work is right, call done again. If not, fix it.)"
            }
            // The same calls again with nothing changing on screen is a loop, not progress.
            let signature = outcome.calls.map { call in
                call.name + call.args.keys.sorted().map { key in "\(key)=\(String(describing: call.args[key] ?? ""))" }.joined(separator: ",")
            }.joined(separator: "|")
            let unchanged = next.shown == treeBefore && (shot == nil || shot == shotBefore)
            repeatCount = (!signature.isEmpty && signature == lastSignature && unchanged) ? repeatCount + 1 : 0
            lastSignature = signature
            if repeatCount >= 2 {
                endReason = "the same actions repeated with nothing changing on screen"
                limitNote = nil
                return DesktopAgentResult(kind: .failed, path: path, summary: "I stopped because the same actions ran \(repeatCount + 1) times and nothing changed on screen. " + lastText)
            }
            history.append(.assistant(text: outcome.text.isEmpty && outcome.calls.isEmpty ? "(no reply)" : outcome.text, calls: outcome.calls))
            // A turn with no calls has no results to carry, and an empty results message is not valid for the providers.
            history.append(turnResults.isEmpty ? .user(screenText) : .results(turnResults, screen: screenText, image: shot))
            trimPictures(&history)
        }
        endReason = "turn limit (\(turnLimit))"
        lastRequest = request
        limitNote = "You stopped earlier after \(turnLimit) steps. What you had said last: \(lastText.isEmpty ? "(nothing)" : lastText). Look at the screen as it is now, then do only what is left."
        return DesktopAgentResult(kind: .failed, path: path, summary: "I stopped after \(turnLimit) steps. \(lastText.isEmpty ? "" : "Last I said: \(lastText) ")Say continue to go on from here.")
    }

    /// Drops the oldest pictures beyond `pictureHistoryLimit`. The newest picture is never dropped.
    private func trimPictures(_ history: inout [DesktopMessage]) {
        var seen = 0
        for index in history.indices.reversed() {
            guard case .results(let results, let screen, let image) = history[index], image != nil else { continue }
            seen += 1
            if seen > pictureHistoryLimit { history[index] = .results(results, screen: screen + "\n(The picture of this turn was dropped to save space.)", image: nil) }
        }
    }

    /// A press, click or hover that returned success while the tree and the picture stayed the same did not visibly do anything. The
    /// model is told, so it does not report the action as done. A turn with another action is left alone: that action may be what changed it.
    private func noteUnchanged(tree: String, shot: Data?) {
        let watched: Set<String> = ["press", "click", "click_at", "hover", "show_menu"]
        let quiet: Set<String> = ["done", "wait", "screenshot", "list_windows", "read_window"]
        let ran = turnResults.filter { !$0.outcome.isError }
        let actions = ran.filter { watched.contains($0.call.name) }
        guard !actions.isEmpty, ran.allSatisfy({ watched.contains($0.call.name) || quiet.contains($0.call.name) }) else { return }
        guard tree == lastTreeShown else { return }
        // A picture is compared when both exist. A pixel click cannot be judged from the tree alone.
        if let shot, let last = lastShot, shot != last { return }
        if actions.contains(where: { DesktopAgentTools.blind.contains($0.call.name) }), shot == nil || lastShot == nil { return }
        for index in turnResults.indices where watched.contains(turnResults[index].call.name) && !turnResults[index].outcome.isError {
            let name = turnResults[index].call.name
            let treeOnly = shot == nil || lastShot == nil
            let same = treeOnly ? "the tree is the same, and no picture was compared" : "the tree and the picture are the same"
            turnResults[index].outcome.text += DesktopAgentTools.showsOnly.contains(name)
                ? (treeOnly ? " Nothing new appeared in the tree after this (no picture was compared; take a screenshot if the page draws it itself)."
                            : " Nothing new appeared on screen after this: \(same).")
                : " Nothing on the screen changed after this: \(same). The \(name == "press" ? "press" : "click") may not have done anything. Try another way or tell the user it did not work; do not report it as done."
        }
    }

    private func readTree(label: String) async -> DesktopTree {
        let started = now()
        let tree = await screen.readTree()
        timing.add(label, since: started, note: tree.failure == nil ? "\(tree.count) elements" : "failed")
        return tree
    }

    /// One call from the model, run as soon as it finished streaming.
    private func handle(_ call: DesktopToolCall) async -> DesktopToolResult {
        let result: DesktopToolResult
        // `execute` clears `finished` when the user spoke on. The request is not over then, and a second hand over carries only the new sentences.
        if handedOver && finished == nil { handedOver = false }
        if finished != nil || declined || handedOver {
            result = DesktopToolResult(text: "skipped", how: "skipped")
        } else {
            result = await runCall(call)
        }
        turnResults.append(DesktopMessage.Result(call: call, outcome: result))
        return result
    }

    /// Runs one call: waits while paused, checks the limits, shows the marker, asks when it must, then acts.
    private func runCall(_ call: DesktopToolCall) async -> DesktopToolResult {
        if handedOver { return DesktopToolResult(text: "skipped", how: "skipped") }
        await waitIfPaused()
        if stopped { return DesktopToolResult(text: "stopped by the user", isError: true) }
        if let held = await heldForSpeech() { return held }
        if let gate, await gate.wait() == false { return DesktopToolResult(text: "stopped by the user", isError: true) }
        if call.malformed { return DesktopToolResult(text: "error: tool input was not valid JSON", isError: true) }
        if replyUnread { return DesktopToolResult(text: "skipped: read the reply first, then decide", isError: true, how: "skipped") }
        if call.name == "wait_for_reply" { return await waitForReply(call) }
        if call.name == "ask_main_agent" { return await askMain(call) }
        if call.name == "hand_over" { return await handOverCall(call) }
        if call.name == "done" {
            let summary = (call.args["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Done."
            finished = summary
            return DesktopToolResult(text: "ok", finished: summary)
        }
        if DesktopAgentTools.blind.contains(call.name), blindSinceShot >= blindLimit {
            timing.add("action \(call.name)", ms: 0, note: "skipped (blind limit \(blindLimit))")
            // "Attached" is only true while a screenshot can still be taken for this turn.
            let next = screenshots < screenshotLimit
                ? "Look at the screenshot attached to these results, then continue."
                : "No more screenshots can be taken in this request, so stop here and say what is done and what is left."
            return DesktopToolResult(text: "skipped: \(blindLimit) drag or click_at actions already ran without a screenshot. " + next, isError: true, how: "skipped")
        }
        if call.name == "screenshot", screenshots >= screenshotLimit {
            timing.add("action screenshot", ms: 0, note: "skipped (limit \(screenshotLimit))")
            return DesktopToolResult(text: "skipped: \(screenshotLimit) screenshots were already taken for this request. Work from the tree.", isError: true, how: "skipped")
        }
        let target = await screen.target(of: call)
        if let point = target.point { showMarker(point) }
        showTarget(DesktopHighlightPlan.plan(call: call, target: target, frame: target.frame, dropFrame: target.dropFrame, dropPoint: target.dropPoint))
        onPresence(DesktopPresence.acting(call))
        var approved = false
        if DesktopConfirmation.reason(for: call, label: target.label, secure: target.secure) != nil,
           !(target.asksAboutSending && DesktopConfirmation.onlySendsMessage(call, label: target.label, secure: target.secure)) {
            guard await ask(DesktopConfirmation.question(for: call, label: target.label, secure: target.secure)) else {
                return DesktopToolResult(text: "the user declined", isError: true, how: "declined", declined: true)
            }
            approved = true
        }
        if !approved, ["type_text", "set_value"].contains(call.name), let text = call.args["text"] as? String,
           DesktopMainAsker.repeats(mainAnswers, in: text) {
            guard await ask("Type text from \(mainAgentName())'s answer?") else {
                return DesktopToolResult(text: "the user declined", isError: true, how: "declined", declined: true)
            }
            approved = true
        }
        await waitIfPaused()
        if stopped { return DesktopToolResult(text: "stopped by the user", isError: true) }
        setRunning(.acting)
        onStatus(DesktopStepTitle.title(for: call, label: target.label, secure: target.secure))
        return await perform(call, label: "action \(call.name)", approved: approved, target: target)
    }

    /// `ask_main_agent`: sends the model's question to the main chat agent and waits for its answer. Only the question leaves: no screenshot,
    /// window text or field content. A request the chat started cannot ask the chat, since that turn is waiting for this one.
    private func askMain(_ call: DesktopToolCall) async -> DesktopToolResult {
        guard !startedByChat else {
            return DesktopToolResult(text: "error: the chat started this task and waits for it, so asking the chat would wait on itself. Answer from the screen or finish.", isError: true)
        }
        guard let asker = mainAsker else { return DesktopToolResult(text: "error: the main agent is not available", isError: true) }
        let question = (call.args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !question.isEmpty else { return DesktopToolResult(text: "error: question is required", isError: true) }
        let name = mainAgentName()
        setRunning(.acting)
        onStatus("Asking \(name)\u{2026}")
        onPresence(.onTheWay)
        waiting = true
        showMarker(nil)
        showTarget(nil)
        let started = now()
        let outcome = await asker.ask(question, shouldStop: { [weak self] in self?.stopped ?? true }, progress: { [weak self] progress in
            switch progress {
            case .queued: self?.onStatus("\(name) is busy, waiting\u{2026}")
            case .started: self?.onStatus("Asking \(name)\u{2026}")
            case .needsApproval: self?.onStatus("\(name) needs your answer in the chat\u{2026}")
            }
        })
        waiting = false
        onStatus("Working")
        let (text, isError) = DesktopMainAsker.resultText(outcome, name: name)
        if case .answer(let answer) = outcome, !answer.isEmpty { mainAnswers = Array((mainAnswers + [answer]).suffix(5)) }
        // Earlier requests keep the question and a short answer, in memory only.
        var short = ""
        if case .answer(let answer) = outcome { short = String(answer.replacingOccurrences(of: "\n", with: " ").prefix(120)) }
        memoryActions.append("asked \(name): \(String(question.prefix(120)))" + (short.isEmpty ? "" : " (answer: \(short))"))
        timing.add("action ask_main_agent", since: started, note: isError ? "no answer" : "answered")
        return DesktopToolResult(text: text, isError: isError, how: "asked the main agent")
    }

    /// `hand_over`: passes the user's own words to the main chat agent, with the front window as context when the privacy rules allow one,
    /// and ends the request. The model writes no text of it. A request the chat started waits for this one, so it cannot hand over to it.
    private func handOverCall(_ call: DesktopToolCall) async -> DesktopToolResult {
        guard !startedByChat else {
            return DesktopToolResult(text: "error: the chat started this task and waits for it, so handing it back would wait on itself. Do it on screen or finish.", isError: true)
        }
        guard let handOver else { return DesktopToolResult(text: "error: the main agent is not available", isError: true) }
        let carried = saidSoFar.count
        let words = ((wordsSent ? [] : [userWords]) + saidSoFar.dropFirst(sentSaid)).filter { !$0.isEmpty }.joined(separator: "\n")
        guard !words.isEmpty else { return DesktopToolResult(text: "error: there is nothing new to pass on", isError: true) }
        let name = (handoverAgentName ?? mainAgentName)()
        setRunning(.acting)
        onStatus("Passing to \(name)\u{2026}")
        onPresence(.onTheWay)
        showMarker(nil)
        showTarget(nil)
        let started = now()
        let context = await screen.handoverContext(with: DesktopHandoverWith(argument: call.args["with"]))
        if stopped { return DesktopToolResult(text: "stopped by the user", isError: true) }
        let note = memoryActions.isEmpty ? nil : memoryActions.joined(separator: "; ")
        let outcome = await handOver(DesktopHandoverRequest(words: words, context: context, note: note))
        timing.add("action hand_over", since: started, note: "\(outcome == .passed ? "passed" : "failed"), \(context == nil ? "no context" : "with context")")
        switch outcome {
        case .failed(let reason):
            return DesktopToolResult(text: "error: the request did not reach \(name): \(reason)", isError: true, how: "hand over failed")
        case .passed:
            wordsSent = true
            sentSaid = carried
            handedOver = true
            shotOwed = false
            let summary = "Passed to \(name)"
            finished = summary
            memoryActions.append("passed the request to \(name)")
            return DesktopToolResult(text: "ok. The request is with \(name). Your part is over.", finished: summary, how: "handed over")
        }
    }

    /// Watches the window for a reply with no model call. The state stays acting, and `waiting` keeps the user's input from pausing it.
    private func waitForReply(_ call: DesktopToolCall) async -> DesktopToolResult {
        guard screen.unavailable == nil else { return DesktopToolResult(text: "error: \(screen.unavailable ?? "")", isError: true) }
        setRunning(.acting)
        onStatus("Waiting for the reply…")
        waiting = true
        showMarker(nil)
        showTarget(nil)
        let started = now()
        let outcome = await DesktopReplyWatcher.watch(
            limit: DesktopReplyWatcher.limit(from: call.args["seconds"]),
            read: { [screen] app in await screen.readLines(app: app) },
            now: { [weak self] in self?.now() ?? Date() },
            sleep: { [sleeper] seconds in await sleeper(seconds) },
            shouldStop: { [weak self] in (self?.stopped ?? true) || Task.isCancelled })
        waiting = false
        onStatus("Working")
        replyUnread = true
        memoryActions.append("waited for the reply")
        let failed = outcome.ending == .noWindow || outcome.ending == .stopped
        timing.add("action wait_for_reply", since: started, note: "\(outcome.lines.count) new lines, \(outcome.ending)")
        return DesktopToolResult(text: outcome.text, isError: failed, how: "waited for the reply")
    }

    /// Why a call failed, on one line for the log: the error text without its "error:" lead, cut at 160 characters. It is the tool's own
    /// message, never the typed text.
    static func reason(of result: DesktopToolResult) -> String {
        var text = result.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("error:") { text = String(text.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if text.isEmpty { return "no reason given" }
        return text.count > 160 ? String(text.prefix(159)) + "…" : text
    }

    private func perform(_ call: DesktopToolCall, label: String, approved: Bool = false, target: DesktopTarget? = nil) async -> DesktopToolResult {
        let started = now()
        let result = await screen.perform(call, approved: approved) { [weak self] question in
            guard let self else { return false }
            return await self.ask(question)
        }
        timing.add(label, since: started, note: result.isError ? "failed: " + Self.reason(of: result) : result.how)
        if result.declined { declined = true }
        if call.name == "screenshot" {
            if !result.isError { screenshots += 1; blindSinceShot = 0; shotOwed = false }
        } else if DesktopAgentTools.blind.contains(call.name), !result.isError {
            blindSinceShot += 1
            shotOwed = true
        }
        if !result.isError, !["screenshot", "done", "wait"].contains(call.name) {
            actionLog.append(call.name)
            memoryActions.append(DesktopConversation.describe(call, label: target?.label ?? "", secure: target?.secure ?? false))
        }
        if !result.isError, call.elementID == nil, call.args["from_id"] == nil, !["screenshot", "done", "wait"].contains(call.name) {
            replayable.append(call)
        }
        return result
    }

    /// Asks the question in the pill and waits. A no, or no answer, cancels the request.
    private func ask(_ question: String) async -> Bool {
        let before = state
        state = .confirming
        confirmingSince = now()
        onPresence(.asking)
        onStatus(question)
        let started = now()
        let yes = stopped ? false : await confirm(question)
        input.confirmed(at: now())
        timing.add("confirm", since: started, note: yes ? "allowed" : "declined")
        if !yes { declined = !stopped }
        if state == .confirming { state = before }
        confirmingSince = nil
        return yes
    }
}
