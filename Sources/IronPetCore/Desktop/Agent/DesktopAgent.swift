import Foundation
import IronPetKit

/// How a request ended.
package struct DesktopAgentResult: Equatable {
    package enum Kind: String, Equatable { case done, failed, stopped, declined, ignored }

    package var kind: Kind
    /// How it ran: "fast path, no model call", or the model's name.
    package var path: String
    /// What happened, in full: for speech, `desktop_do` and the pill's detail.
    package var summary: String
    /// The actions that ran and succeeded, in order, by tool name. Never the text that was typed.
    package var actions: [String]
    /// A short line for the pill's one-line title when the request ended early, such as "Stopped at 4 of 8: butter". Nil otherwise.
    package var headline: String?
    /// "continue" goes on from here.
    package var resumable: Bool
    /// The request went to the main agent with `hand_over`. Its answer comes in the chat, so the main agent's answer is what is said aloud.
    package var handedOver: Bool
    /// The chat's `desktop_do` started this request. The main agent reports its end, so the main agent's report is the only one.
    package var startedByChat: Bool
    /// How `done` said it fell short: partly, a wrong result or nothing found. Such a result is `.failed` and can be continued.
    package var shortfall: Shortfall?
    /// The money limit that stopped the task, in dollars. Nil for every other end.
    package var moneyLimit: Double?
    /// Whether the result was seen on screen before the task ended. A request that never checked says so in its card.
    package var check: DesktopEndCheck.Result = .notRun
    /// Why a task that did not finish ended early, for the written reason.
    package var early: Early?
    /// Who ended a stopped task.
    package var stopper: DesktopTask.Stopper?
    /// The information the user asked for, from `done`'s `answer` (part BB). Nil when the model only did something.
    package var answer: String?
    /// The blocker the model gave with `done` that the end guard accepted (part AY). A needs_user blocker ends as a question.
    package var blocker: DesktopEndGuard.Blocker?

    package enum Early: Equatable {
        case noProgress(why: String)
        case error(message: String)
        case modelStalled
    }

    package enum Shortfall: String, Equatable { case partial, wrongResult, notFound }

    package init(kind: Kind, path: String, summary: String, actions: [String] = [], headline: String? = nil, resumable: Bool = false, handedOver: Bool = false, startedByChat: Bool = false, shortfall: Shortfall? = nil) {
        self.kind = kind
        self.path = path
        self.summary = summary
        self.actions = actions
        self.headline = headline
        self.resumable = resumable
        self.handedOver = handedOver
        self.startedByChat = startedByChat
        self.shortfall = shortfall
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
    /// The model loop of a request starts (not for a fast-path command) and the request ends, whichever way it ends. The app starts and
    /// stops the screen stream with them.
    package var taskStarted: () -> Void = {}
    package var taskEnded: () -> Void = {}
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
    /// The words of this request came from the user's own voice (the shortcut, desktop mode). Set by the controller for each request,
    /// and false for the chat's `desktop_do`. A voice rule is made only from such a request.
    package var requestFromUser = false
    /// The rules made by voice, or nil when there are none to keep. See `DesktopAgent+Triggers.swift`.
    package var triggers: DesktopTriggerRules?
    /// Whether desktop mode is on. Rules run only then.
    package var modeOn: () -> Bool = { false }
    /// How far the 2 s wait before a sending rule has run, 0 to 1, or nil when none runs.
    package var onCountdown: (Double?) -> Void = { _ in }
    /// What the agent's voice is saying, so it does not hear itself.
    package var echo = DesktopEchoGuard()
    /// The user spoke over the agent's voice, so the voice stops.
    package var onBargeIn: () -> Void = {}
    /// The question the main agent asked in a reply that was read aloud, while a short spoken answer still goes to it. The app sets it
    /// and clears it when the user writes to the chat. In memory only.
    package var mainQuestion: DesktopMainQuestion?
    /// What the main agent's chat waits for now: an approval, a form, or nothing. Read when a sentence arrives.
    package var mainWaiting: () -> DesktopMainWaiting = { .nothing }
    /// The helper's own question card is open. The app sets it when the card shows and clears it when the card is answered, closed or
    /// gone. A sentence that arrives meanwhile is the reply, so it skips the voice gate.
    package var questionOpen = false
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
    /// The one voice gate of the app, shared with voice mode, and the log of its decisions.
    package var voiceGate = VoiceGate()
    package var gateLog: VoiceGateLog?
    package var onState: (State) -> Void = { _ in }
    /// Where the timing table goes. The app writes it to ironpet's log.
    package var writeLog: (String) -> Void {
        get { { [weak self] line in self?.logSink(self?.pageSafe(line) ?? line) } }
        set { logSink = newValue }
    }
    private var logSink: (String) -> Void = { _ in }
    /// A page the capture rule would refuse was in front during this request: from then on every stored line says "a browser page"
    /// where it names an address or a local path (`DesktopPageRedaction`).
    private var sawNotStorablePage = false
    private func pageSafe(_ line: String) -> String { sawNotStorablePage ? DesktopPageRedaction.redact(line) : line }
    /// How long the summary call may take before the loop folds the step list instead.
    package var compactionTimeout: TimeInterval = DesktopCompaction.timeout
    package var now: () -> Date = { Date() }
    /// Sleeps for a number of seconds. A test replaces it to move `now` instead of waiting.
    package var sleeper: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    /// Called with the notice text each time the running task passes another dollar (or 1.5 million tokens). It informs, never asks.
    package var onCostNotice: (String) -> Void = { _ in }
    /// Called when the standing task starts, changes or ends (nil once the request is over), for the chip.
    package var onTask: (DesktopTask?) -> Void = { _ in }
    /// The standing task of the request that runs, or the one that ran last.
    package private(set) var currentTask: DesktopTask?
    /// Who stopped the request, set by `stop(reason:by:)`. The task's ending names it.
    private var stoppedBy: DesktopTask.Stopper = .voice
    /// The Helper log said once that this task's model has no price, so the money limit does not apply.
    private var noPriceNoted = false
    /// The money limit of one task, read at every step.
    package var taskLimit: () -> DesktopTaskLimit = { DesktopTaskLimit() }
    /// The level a request starts at and the highest level the model may set for itself (part BA), read when a request starts.
    package var effortSettings: () -> (start: DesktopEffortLevel, max: DesktopEffortLevel) = { (.low, .high) }
    /// The effort of the request that runs: the level in force, what was sent and why it is what it is.
    private var effort = DesktopEffort(start: .low, max: .high, support: .none)
    /// The level in force now, for the bench's state route.
    package var currentEffort: DesktopEffortLevel { effort.current }
    /// Called when the steps change, with the line for the pill's title ("3 of 8: butter"), or nil when there is none.
    package var onSteps: (String?) -> Void = { _ in }
    /// Called with what a `capture` took (a small picture and a line), with a "Not captured: <reason>" line when a privacy rule refused it,
    /// and with nil when the next request starts.
    package var onCapture: (DesktopCapturePreview?) -> Void = { _ in }
    /// Deletes the temporary files of captures. Called when the conversation is cleared or has expired.
    package var clearCaptures: () -> Void = {}

    package private(set) var state: State = .idle {
        didSet { if state != oldValue { onState(state) } }
    }
    package var isRunning: Bool { state != .idle }

    private var input = DesktopInputGuard()
    private var task: Task<DesktopAgentResult, Never>?
    /// The run that is current. A run that a replace left behind has an older number, and for it `stopped` stays true, so nothing it
    /// still awaits changes shared state or runs a tool call. The number travels with the run's tasks as a task local.
    @TaskLocal private static var runID = 0
    package private(set) var generation = 0
    private var replacedRuns: Set<Int> = []
    /// True for a run that a replace ended. Its late result is not shown.
    package func wasReplaced(generation run: Int) -> Bool { replacedRuns.contains(run) }
    private var stoppedFlag = false
    var stopped: Bool {
        get { stoppedFlag || (Self.runID != 0 && Self.runID != generation) }
        set { stoppedFlag = newValue }
    }
    /// False for a run that a replace has left behind.
    private var isCurrentRun: Bool { Self.runID == 0 || Self.runID == generation }
    private var declined = false
    private var stateBeforePause: State = .acting
    private var lastCalls: [DesktopToolCall] = []
    /// The last fast-path scroll that worked, which "a bit more" repeats for 15 seconds. Every other action, every model turn, a stop
    /// and Esc clear it.
    private(set) var fastMemory: DesktopFastPathMemory?
    private var lastRequest = ""
    private var replayable: [DesktopToolCall] = []
    /// Edits of this request that were read back. The tree does not show an edit past the first 80 characters of a field, so the count
    /// goes into what the stuck check compares, and a run of good edits is not taken for a loop. A failed edit and a select do not count.
    private var verifiedEdits = 0
    private var screenshots = 0
    /// How the request that ran last ended, for the log, and what a "continue" picks up after the turn limit.
    private var endReason = ""
    private var stopReason = ""
    private var turnsUsed = 0
    private var progress = DesktopProgress()
    /// Part AM: the caps on every wait on the world, the watchdog behind them, the toggle guard and the number of model requests in flight.
    package var deadlines = DesktopStepDeadline()
    package var stepSilence = DesktopStepWatchdog.stepSilence
    private var watchdog = DesktopStepWatchdog()
    private var toggleGuard = DesktopToggleGuard()
    private var repeatGuard = DesktopRepeatGuard()
    /// Part AY: a `done` with partial or failed is refused while the task has a stated end that the screen does not show.
    private var endGuard = DesktopEndGuard()
    /// The last acting call typed into a field: its id, or nil for text typed into the focused field. Nil outside an edit (`hasEdit`).
    private var lastEditID: Int?
    private var hasEdit = false
    /// The last two acting calls were an edit and then the Escape key (CHANGE60).
    private var escapedEdit = false
    private var endNoteGiven = false
    private var finishedBlocker: DesktopEndGuard.Blocker?
    /// The `answer` of the `done` that just came: the information the user asked for (part BB).
    private var finishedAnswer: String?
    private let toolPause = DesktopPauseFlag()
    /// How many model requests are in flight now. The label and the avatar say Thinking only while it is above zero: a command that is
    /// waiting for its go-ahead, or work after a turn, is not thinking.
    package private(set) var requestsInFlight = 0 {
        didSet { if (oldValue > 0) != (requestsInFlight > 0) { onRequesting(requestsInFlight > 0) } }
    }
    package var onRequesting: (Bool) -> Void = { _ in }
    /// The thinking look: the state is thinking and a model request is in flight. `start` and `run` set the state at once, before any
    /// request exists, so the state alone says nothing.
    package var showsThinking: Bool { state == .thinking && requestsInFlight > 0 }
    /// The parts of the request that ran last, kept for "continue".
    package private(set) var steps = DesktopSteps()
    private var stepReminderGiven = false
    /// Whether this request already held one done for the model to check its work.
    /// The turn of the newest action that ran in this request, nil when none did. The check of a done looks at it.
    private var lastActionTurn: Int?
    /// What the model said it saw with `done`.
    private var finishedCheck = ""
    /// The request that produced the turn carried a screen taken after the last action.
    private var screenSeen = true
    /// What a request that ended early leaves for "continue".
    private var resumeRecord: DesktopResume?
    private var currentRequest = ""
    /// The request as it is remembered for the next ones. A "continue" is remembered as the request it goes on with.
    private var rememberAs: String?
    /// Every action that ran, as `DesktopConversation.describe` writes it, and the titles of the last ones for the ending.
    private var runLines: [String] = []
    private var recentTitles: [String] = []
    private var costTotal = 0.0
    private var costSeen = false
    private var tokensTotal = 0
    private var tokensSeen = false
    private var inputTokens = 0
    private var outputTokens = 0
    private var largestRequest = 0
    /// The tree and the picture the model saw last, to tell it when an action changed neither.
    private var lastTreeShown: String?
    /// The front app, window and tree lines of the last screen the model got, for the line that says what a step changed.
    private var lastState = DesktopStepChange.State(app: "", window: "", lines: [])
    /// When the task last woke the model: its start, or the end of its latest wait. `min_interval_seconds` counts from it.
    private var lastWake = Date()
    /// The time zone of the clock line at the top of each screen.
    package var timeZone = TimeZone.current
    private var timing = DesktopTiming()
    private var turnResults: [DesktopMessage.Result] = []
    private var finished: String?
    /// The outcome the model gave with `done`: nil or "done" is a success.
    private var finishedOutcome: String?
    var actionLog: [String] = []
    /// What the voice rules keep between their files: the gate that spaces them, the countdown, the sentence the code wrote, the sound
    /// event that started the request, and the words the user said in this request.
    var triggerGate = DesktopTriggerGate()
    var countingDown = false
    var triggerSentence: String?
    var pendingEvent: DesktopTriggerEvent?
    var heardWords: [String] = []
    var userTranscript = ""
    /// What ran since the last request was kept, as short lines for the conversation. Early actions of a live request are in it too.
    private var memoryActions: [String] = []
    private var conversation = DesktopConversation()
    /// What the main agent reads with `desktop_activity`. `newConversation` leaves it alone.
    package let activity = DesktopActivity()
    /// Holds the model's actions of a request the live session started before the user was sure to be done.
    private var gate: DesktopActionGate?
    /// A wait ran this turn. The model wrote the rest of the turn without knowing what woke it, so the rest does not run.
    private var replyUnread = false
    /// The agent watches for a reply. Nothing is pressed, so the user's input does not pause it.
    var waiting = false
    /// A `wait` tool is running. The avatar shows the listening look, not the thinking or acting one, while it does.
    package private(set) var waitRunning = false {
        didSet { if waitRunning != oldValue { onWaiting(waitRunning) } }
    }
    package var onWaiting: (Bool) -> Void = { _ in }
    /// What the label under the flame says now. Called at each change: before a model request, before each call and when a wait starts.
    package var onStatusState: (DesktopStatusState) -> Void = { _ in }
    /// Sentences the user said while the request ran, until the model has read them.
    private var spoken = DesktopHeardQueue()
    /// The user's own words of this request, without the note about early actions.
    private var userWords = ""
    /// Every sentence the model has read, in order, and how many of them a hand over already carried.
    private var saidSoFar: [String] = []
    private var sentSaid = 0
    /// The request's own words already went to the main agent.
    private var wordsSent = false
    /// The request is handed over: every later call returns "skipped" until a new sentence ends it.
    private var handedOver = false
    /// What the helper looked at in this task, and whether it was already refused a hand-over for not looking (`DesktopHandoverPolicy`).
    private var handoverTried = DesktopHandoverPolicy.Tried()
    private var handoverRefused = false
    /// The last screen had no picture, and the last tree read failed.
    private var lastScreenHadNoPicture = false
    /// What was measured about the latest picture of the screen (part AP).
    private var lastFrameFacts: DesktopFrameFacts?
    /// Saves each picture the model gets, when frame saving is on (a setting or `IRONPET_SAVE_FRAMES`). Nil otherwise.
    package var frameSaver: DesktopFrameSaver?
    /// Asked for each picture, so the setting can change while the helper runs. It wins over `frameSaver` when it gives one.
    package var frameSaverProvider: (() -> DesktopFrameSaver?)?
    private var frameStep = 0
    /// The task stamp the frame names carry. The step count restarts only under a new stamp, or a second request of the same task would write over the first one's frames.
    private var frameStamp = ""
    private var lastTreeFailure: String?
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

    /// Forgets the earlier requests, and a stopped request that "continue" would go on with: the next one starts with no history.
    package func newConversation() {
        conversation.clear()
        resumeRecord = nil
        clearCaptures()
    }

    /// Whether "continue" would go on with a request that ended early.
    package var canContinue: Bool { resumeRecord?.isFresh(at: now()) == true }

    /// Drops the actions of a live request that ended before it became one, when nothing is running.
    package func discardUnrecordedActions() { if state == .idle { memoryActions = [] } }

    /// Whisper writes these for silence and noise. They are never requests.
    package static let phantoms: Set<String> = ["", "thank you", "thanks for watching", "thank you for watching", "you", "bye", "okay"]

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
        generation += 1
        let id = generation
        let task = Task { await self.run(transcript: transcript, timing: timing, gate: gate, generation: id) }
        self.task = task
        return task
    }

    /// Ends the running task with the reason "Replaced by your new request" and starts the new one at once, without waiting for the old
    /// request to unwind: the old run's number is no longer current, so its late answers change nothing and no tool call of it runs.
    /// With nothing running this is `start`.
    @discardableResult
    package func replace(with transcript: String, timing: DesktopTiming = DesktopTiming(), gate: DesktopActionGate? = nil) -> Task<DesktopAgentResult, Never>? {
        guard state != .idle else { return start(transcript: transcript, timing: timing, gate: gate) }
        let shown = String(transcript.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        stoppedBy = .replaced(shown)
        stopReason = "replaced"
        fastMemory = nil
        spoken.drop("replaced by your new request")
        task?.cancel()
        screen.cancelRecording()
        dismissConfirmation()
        showMarker(nil)
        showTarget(nil)
        var ended = DesktopAgentResult(kind: .stopped, path: "replaced", summary: "Replaced by your new request: \(shown).")
        ended.stopper = stoppedBy
        endTask(with: ended)
        writeLog("Replaced the running task with a new request")
        replacedRuns.insert(generation)
        generation += 1
        requestsInFlight = 0
        waitRunning = false
        task = nil
        stoppedFlag = false
        state = .idle
        return start(transcript: transcript, timing: timing, gate: gate)
    }

    /// Runs a request to its end and returns how it went. The timing table is written to the log first.
    package func run(transcript: String, timing: DesktopTiming, gate: DesktopActionGate? = nil, generation id: Int? = nil) async -> DesktopAgentResult {
        var identity = id ?? 0
        if id == nil {
            generation += 1
            identity = generation
        }
        return await Self.$runID.withValue(identity) {
            await self.runBody(transcript: transcript, timing: timing, gate: gate)
        }
    }

    private func runBody(transcript: String, timing: DesktopTiming, gate: DesktopActionGate?) async -> DesktopAgentResult {
        state = .thinking
        self.gate = gate
        declined = false
        input.reset()
        screenshots = 0
        endReason = ""
        stopReason = ""
        turnsUsed = 0
        stepReminderGiven = false
        lastActionTurn = nil
        screenSeen = true
        finishedCheck = ""
        finishedOutcome = nil
        finishedAnswer = nil
        progress = DesktopProgress()
        rememberAs = nil
        runLines = []
        recentTitles = []
        costTotal = 0; costSeen = false; tokensTotal = 0; tokensSeen = false; inputTokens = 0; outputTokens = 0; largestRequest = 0
        lastTreeShown = nil
        replayable = []
        verifiedEdits = 0
        finished = nil
        actionLog = []
        spoken = DesktopHeardQueue()
        midTask = []
        userWords = (transcript.components(separatedBy: DesktopLiveSession.alreadyDoneMarker).first ?? transcript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        activity.start(request: userWords, source: startedByChat ? .chat : .voice, at: now())
        // A live request may have run commands early, before this call.
        memoryActions.forEach(activity.action)
        saidSoFar = []
        sentSaid = 0
        wordsSent = false
        handedOver = false
        handoverTried = DesktopHandoverPolicy.Tried()
        handoverRefused = false
        lastScreenHadNoPicture = false
        lastFrameFacts = nil
        sawNotStorablePage = false
        activity.redact = { $0 }
        lastTreeFailure = nil
        heardWords = []
        triggerSentence = nil
        userTranscript = transcript.components(separatedBy: DesktopLiveSession.alreadyDoneMarker).first ?? transcript
        self.timing = timing
        screen.reset()
        onCapture(nil)
        // An expired conversation is gone too, and so are the files its requests captured.
        if conversation.count(at: now()) == 0 { clearCaptures() }
        currentTask = DesktopTask(text: userWords, startedAt: now())
        lastWake = now()
        stoppedBy = .voice
        noPriceNoted = false
        onTask(currentTask)
        toggleGuard = DesktopToggleGuard()
        repeatGuard = DesktopRepeatGuard()
        endGuard = DesktopEndGuard()
        hasEdit = false
        escapedEdit = false
        lastEditID = nil
        endNoteGiven = false
        finishedBlocker = nil
        let dog = DesktopStepWatchdog(silence: stepSilence)
        watchdog = dog
        dog.pulse("starting")
        var result: DesktopAgentResult
        switch await dog.guarding({ await self.execute(transcript) }) {
        case .value(let ended): result = ended
        case .hung(let step):
            // The call that hung may still hold the service queue, so the task is not retried.
            let line = "Step hung: \(step) for \(Int(stepSilence)) s"
            activity.action(line)
            writeLog(line)
            if isCurrentRun { requestsInFlight = 0 }
            result = ending(.stepHung(step), path: "step hung", lastText: "")
        }
        // A run that a replace left behind ends here: the new run owns every shared value, and the task ended when it was replaced.
        guard isCurrentRun else {
            result.stopper = stoppedBy
            return result
        }
        if result.kind == .stopped, result.stopper == nil { result.stopper = stoppedBy }
        if result.kind == .stopped, case .moneyLimit(let limit) = stoppedBy {
            result.moneyLimit = limit
            result.summary = DesktopTaskBudget.stopText(limit: limit)
        }
        await screen.finish()
        endTask(with: result)
        taskEnded()
        result.actions = actionLog
        result.handedOver = handedOver && finished != nil && result.kind == .done
        // A rule made or removed by voice is told in the sentence the code wrote, never in the model's own words.
        if let sentence = triggerSentence, result.kind == .done { result.summary = sentence }
        countingDown = false
        pendingEvent = nil
        onCountdown(nil)
        // A request the live session started early ends only once the user is done. One whose user talked on is dropped, whatever it did.
        if let gate {
            if await gate.wait() == false { result = DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.") }
            self.gate = nil
        }
        remember(rememberAs ?? transcript, result: result)
        logMidTask(result: result)
        onSteps(nil)
        writeTiming(timing, result: result)
        showMarker(nil)
        showTarget(nil)
        stopped = false
        state = .idle
        task = nil
        return result
    }

    // MARK: The standing task

    /// The model's `update_task`. It changes the task and the chip, never decides by words which mode applies.
    private func updateTask(_ call: DesktopToolCall) -> DesktopToolResult {
        guard let mode = call.args["mode"] as? String, mode == "add" || mode == "replace" || mode == "end" else {
            return DesktopToolResult(text: "update_task needs mode add, replace or end.", isError: true, how: "task")
        }
        if mode == "end" {
            let end = ((call.args["ends_when"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !end.isEmpty else { return DesktopToolResult(text: "update_task with mode end needs ends_when: what ends the task, or none.", isError: true, how: "task") }
            guard currentTask?.isRunning == true else { return DesktopToolResult(text: "No task is running.", isError: true, how: "task") }
            currentTask?.setEnd(end)
            endGuard.reset()
            activity.action("Task ends when: \(currentTask?.endsWhen ?? end)")
            writeLog("Task ends when: \(currentTask?.endsWhen ?? end)")
            onTask(currentTask)
            return DesktopToolResult(text: currentTask?.activeEnd.map { "Task ends when: \($0)" } ?? "Task has no stated end.", how: "task")
        }
        let words = ((call.args["task"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return DesktopToolResult(text: "update_task needs the task as one sentence.", isError: true, how: "task") }
        guard currentTask?.isRunning == true else { return DesktopToolResult(text: "No task is running.", isError: true, how: "task") }
        let kept = String(words.prefix(DesktopTask.maxTaskCharacters))
        if mode == "add" {
            currentTask?.apply(.add(kept), at: now())
            effort.reset()
            activity.action("Task changed: added \(kept)")
        } else {
            currentTask?.apply(.replace(kept), at: now())
            effort.reset()
            endGuard.reset()
            clearWorkingRegion()
            steps = DesktopSteps()
            onSteps(nil)
            activity.action("Task replaced: \(kept)")
        }
        onTask(currentTask)
        return DesktopToolResult(text: "Task now: \(currentTask?.text ?? kept)", how: "task")
    }

    /// Part AY: the refusal text for the `done` that just came, or nil when it goes through. Logs the refusal and a blocker that passed.
    private func endGuardRefusal(summary: String, areas: [DesktopEndGuard.ScrollArea], editOpen: Bool, cause: String = "", note: String = "") -> String? {
        switch endGuard.checkOpenEdit(outcome: finishedOutcome, editStillOpen: editOpen, cause: cause, note: note) {
        case .refuse(let text, let line):
            logCapped(line)
            return text
        case .allow: break
        }
        switch endGuard.checkNotFound(outcome: finishedOutcome, areas: areas, searched: screen.typedIntoSearch) {
        case .refuse(let text, let line):
            logCapped(line)
            return text
        case .allow(let line):
            if let line { logCapped(line) }
        }
        var facts = DesktopEndGuard.Facts.read(treeText: lastTreeShown ?? "", app: lastState.app)
        facts.approvalWaiting = state == .confirming
        facts.modelAsksQuestion = summary.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
        switch endGuard.check(outcome: finishedOutcome, end: currentTask?.activeEnd, blocker: finishedBlocker, facts: facts) {
        case .allow(let line):
            if let line { logCapped(line) }
            return nil
        case .refuse(let text, let line):
            logCapped(line)
            return text
        }
    }

    /// The working region goes with the task it was set for (part AY).
    private func clearWorkingRegion() { screen.clearWorkingRegion() }

    /// The one place the task ends: every result of a request, whichever way it ended, passes here once.
    private func endTask(with result: DesktopAgentResult) {
        guard var task = currentTask, task.isRunning else { return }
        switch result.kind {
        case .done: task.end(.done(result.summary))
        case .stopped: task.end(.stopped(by: stoppedBy))
        case .failed: task.end(.failed(result.summary))
        case .declined: task.end(.failed("Cancelled: you said no."))
        case .ignored: task.end(.stopped(by: stoppedBy))
        }
        currentTask = task
        onTask(nil)
    }

    /// Folds the older steps of a long task into one summary when the history passed `DesktopCompaction.threshold`. It runs between two
    /// steps, so it adds its own time once. When the summary cannot be written, the older steps become the shortened lines of the
    /// progress note and the task goes on. A provider with no writer (Codex keeps its own thread) never compacts.
    @discardableResult
    private func compactIfNeeded(_ history: inout DesktopHistory, provider: DesktopModelProvider, reportedPrompt: Int?, screenEstimate: Int, turn: Int) async -> Bool {
        guard let writer = provider.summaryWriter,
              let plan = DesktopCompaction.plan(history: history, reportedPrompt: reportedPrompt, screenEstimate: screenEstimate) else { return false }
        let started = now()
        let text = history.foldedText(oldest: plan.fold)
        do {
            let summary = try await DesktopCompaction.write(text, with: writer, timeout: compactionTimeout)
            history.compact(summary: summary.text, oldest: plan.fold)
            if let cost = summary.cost { costSeen = true; costTotal += cost }
            if let usage = summary.usage { tokensSeen = true; tokensTotal += usage.prompt; inputTokens += usage.prompt; outputTokens += usage.output ?? 0 }
            noteTaskCost(cost: summary.cost, tokens: summary.usage?.prompt)
        } catch {
            if stopped || error is CancellationError { return false }
            writeLog("compaction fell back to the step list")
            history.foldToProgress(oldest: plan.fold, steps: steps.isEmpty ? nil : steps.listing)
        }
        let after = DesktopHistory.estimate(history.messages, system: "", tools: [])
        timing.add("compaction", since: started, note: "turn \(turn)")
        activity.action(DesktopCompaction.line(from: plan.size, to: after))
        return true
    }

    /// Adds a step's cost to the task. With a price, one decision gives the $1.00 notice or the stop at the money limit, never both; the
    /// limit is read now, so a change in Settings applies at the next step. The step that reaches it has finished, and nothing runs after it.
    /// With no price only the token notice applies, and the money limit does not.
    private func noteTaskCost(cost: Double?, tokens: Int?) {
        let before = currentTask?.cost ?? 0
        currentTask?.add(cost: cost, tokens: tokens)
        activity.addCost(cost: cost, tokens: tokens)
        guard let task = currentTask else { return }
        let limit = taskLimit()
        guard task.costSeen else {
            if limit.enabled, tokens != nil, !noPriceNoted {
                noPriceNoted = true
                activity.action("No price for this model, so the money limit does not apply")
            }
            if let text = currentTask?.nextCostNotice() {
                timing.add("cost notice", ms: 0, note: text)
                onCostNotice(text)
            }
            return
        }
        switch DesktopTaskBudget.check(cost: task.cost, previous: before, limit: limit.amount) {
        case .none:
            break
        case .notice(let dollars):
            let text = DesktopTaskBudget.noticeText(dollars: dollars)
            timing.add("cost notice", ms: 0, note: text)
            onCostNotice(text)
        case .stop(let amount):
            guard !stopped else { return }
            activity.action("Stopped at the \(DesktopTaskLimit.format(amount)) money limit")
            timing.add("money limit", ms: 0, note: DesktopTaskLimit.format(amount))
            stop(reason: "the money limit", by: .moneyLimit(amount))
        }
    }

    // MARK: Speech while the request runs

    /// A sentence the user said. While a request runs, "stop" and "wait" act at once and anything else waits for the model's next step.
    /// While a question waits, only a clear yes or no answers it. With nothing running, the sentence is a new request.
    /// `heardAt` is when its words were first heard, so a sentence that was decoded late is still judged by when it was said.
    package func hear(_ text: String, heardAt: Date? = nil, path: String = "hear") -> DesktopHeard {
        guard let screened = screenSentence(text, heardAt: heardAt, path: path) else { return .ignored }
        return act(on: text, arrived: screened.arrived, main: screened.main)
    }

    /// The checks before a sentence counts: the app's own voice, a phantom transcript, the filter and a sentence with no word. Nil when
    /// the sentence is ignored.
    private func screenSentence(_ text: String, heardAt: Date?, path: String) -> (arrived: Date, main: DesktopMainAnswer?)? {
        speechInProgress = false
        let arrived = now()
        // The app's own voice through the speakers is never a request, an interruption or an answer.
        if echo.isEcho(text, from: (heardAt ?? arrived).addingTimeInterval(-DesktopEchoGuard.lag), to: arrived, path: path) { return nil }
        // An answer to the main agent's question is the one thing "okay" may be. "thank you" and "you" stay blocked: Whisper writes them for silence.
        let main = state == .confirming ? nil : mainAnswer(for: text, running: state != .idle)
        guard !Self.phantoms.contains(DesktopFastPath.normalize(text)) || main != nil, acceptsSentence(text) else { return nil }
        // A filler or a sound with no word is not talking over the voice.
        guard TranscriptCleanup.hasWords(text) else { return nil }
        return (arrived, main)
    }

    /// Adds words to the running task's queue, which holds five. A sixth is not sent, and the card and the Helper log say so.
    private func queueHeard(_ text: String, arrived: Date) -> DesktopHeard {
        if case .tooMany = spoken.add(text, arrived: arrived) {
            writeLog("Heard words not sent: \(DesktopHeardQueue.tooManyText)")
            return .notSent(DesktopHeardQueue.tooManyText)
        }
        heardWords.append(text)
        midTask.append(MidTask(arrived: arrived))
        return .queued
    }

    /// What a sentence that passed the checks does: stops, pauses, answers, queues or starts a request.
    private func act(on text: String, arrived: Date, main: DesktopMainAnswer?) -> DesktopHeard {
        // The user talks over the agent's voice: it stops at once.
        if echo.isSpeaking { onBargeIn() }
        let kind = DesktopInterrupt.classify(text, retryActive: retryActive)
        // A rule's 2 s wait: "no", or the words of any rule, cancel it. "stop" and "cancel" already do.
        if countingDown, cancelsCountdown(text) {
            noteMidTask(arrived, "cancelled the rule")
            stop(reason: "you cancelled the rule")
            return .stopped(rest: "")
        }
        if let main {
            noteMidTask(arrived, "went to the main agent")
            // A notice sends nothing, so the question stays open.
            if case .tell = main {} else { mainQuestion = nil }
            return .toMain(main)
        }
        switch state {
        case .idle:
            if kind == .retry { return .retry }
            // Nothing runs, so a stop or wait word is not an interrupt: "pause it" and "stop the music" are requests with every word.
            // Only a lone hold-on word has nothing to act on.
            if DesktopInterrupt.isInterruptWord(text) {
                let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if DesktopInterrupt.isLoneHoldOn(text) {
                    writeLog("Heard \"\(heard)\" with nothing running; nothing to wait for.")
                    return .ignored
                }
                writeLog("Heard \"\(heard)\" with nothing running; started a request.")
            }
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
                return queueHeard(rest, arrived: arrived)
            case .none, .retry:
                return queueHeard(text, arrived: arrived)
            }
        }
    }

    // MARK: The voice gate on the helper's microphone

    /// Why a sentence skips the voice gate, or nil when it goes through it. The words that run or stop the helper must never wait for the
    /// model: it labels a bare "wait" as noise.
    func gateBypass(_ text: String, main: DesktopMainAnswer?) -> String? {
        if DesktopInterrupt.classify(text, retryActive: retryActive) != .none { return "stop or wait word" }
        if state == .confirming { return "approval waiting" }
        if main != nil { return "answer to the main agent" }
        if questionOpen { return "answer to the helper's question" }
        if countingDown { return "rule countdown" }
        if hasPhraseRule(text) { return "voice rule phrase" }
        // Typed text is dictation: a noise the gate drops must type nothing, so the sentence goes through the gate.
        if DesktopFastPath.isTypeCommand(text) { return nil }
        if parseFast(text) != nil { return "known command" }
        return nil
    }

    private func recordGate(_ text: String, verdict: VoiceGateVerdict?, outcome: VoiceGateDecision.Outcome) {
        gateLog?.record(VoiceGateDecision(at: now(), source: .helper, text: text, verdict: verdict, outcome: outcome))
    }

    /// `hear` behind the voice gate: a sentence the model is sure is noise ("Yeah.", a food label read aloud) is dropped before the
    /// helper sees it. A bypass goes straight to the helper with no `await` first, so a "stop" is never late.
    package func hearGated(_ text: String, heardAt: Date? = nil, path: String = "hear") async -> DesktopHeard {
        guard let screened = screenSentence(text, heardAt: heardAt, path: path) else { return .ignored }
        if let reason = gateBypass(text, main: screened.main) {
            recordGate(text, verdict: nil, outcome: .bypassed(reason))
            return act(on: text, arrived: screened.arrived, main: screened.main)
        }
        let verdict = await voiceGate.verdict(text)
        // The helper was closed while the model ran: the sentence no longer starts or answers anything.
        guard !Task.isCancelled else { return .ignored }
        guard verdict.sends else {
            recordGate(text, verdict: verdict, outcome: .dropped)
            return .ignored
        }
        recordGate(text, verdict: verdict, outcome: .sent)
        if screened.main == nil, state != .idle { onHeard(text) }
        if screened.main == nil, let redirect = await redirectDecision(text) { return redirect }
        return act(on: text, arrived: screened.arrived, main: screened.main)
    }

    /// Called as soon as words that passed the gate are heard while a task runs, so the label can say "Heard" within a frame. A stop or
    /// wait word is not announced: it acts at once.
    package var onHeard: (String) -> Void = { _ in }

    /// Words heard while a task runs go to one small model call that decides add or replace, in parallel with the request in flight. Nil
    /// when the words add (or nothing decides), so they take the usual path. A stop or wait word never comes here.
    private func redirectDecision(_ text: String) async -> DesktopHeard? {
        switch state {
        case .thinking, .acting, .paused: break
        case .confirming: guard DesktopAnswer.verdict(text) == .unclear else { return nil }
        case .idle: return nil
        }
        guard DesktopInterrupt.classify(text) == .none, let writer = makeProvider()?.summaryWriter else { return nil }
        let before = generation
        let result = await DesktopRedirectDecider(writer: writer).decide(task: currentTask?.text ?? userWords, steps: runLines, words: text)
        writeLog(result.line)
        // The cost counts in the task's cost and the money limit like any request.
        if let cost = result.cost { costSeen = true; costTotal += cost; noteTaskCost(cost: cost, tokens: result.usage?.input) }
        guard generation == before, state != .idle else { return nil }
        if case .replace(let task) = result.decision { return .replace(task: task) }
        return nil
    }

    /// The gate for the first sentence of a live session, which starts a request. True when it may start.
    package func gateRequest(_ text: String) async -> Bool {
        if let reason = gateBypass(text, main: nil) {
            recordGate(text, verdict: nil, outcome: .bypassed(reason))
            return true
        }
        let verdict = await voiceGate.verdict(text)
        recordGate(text, verdict: verdict, outcome: verdict.sends ? .sent : .dropped)
        return verdict.sends
    }

    /// What a spoken sentence does in the main agent's chat, or nil when it is not an answer. A short sentence that is no screen command
    /// answers the open question, an approval, or a form with one choice field. While a request runs only a clear yes or no does.
    package func mainAnswer(for text: String, running: Bool = false) -> DesktopMainAnswer? {
        guard DesktopInterrupt.classify(text) == .none else { return nil }
        let normal = DesktopFastPath.normalize(text)
        if Self.phantoms.contains(normal), normal != "okay" { return nil }
        let waiting = mainWaiting()
        let verdict = DesktopAnswer.verdict(text)
        if running, verdict == .unclear { return nil }
        guard let question = openMainQuestion() else {
            // No question was read aloud, but the chat waits for an approval or a form: only a clear reply to it counts.
            switch waiting {
            case .nothing: return nil
            case .approval, .form: return verdict == .unclear ? nil : waiting.answer(text)
            case .choice:
                let answer = waiting.answer(text)
                if case .choice = answer { return answer }
                return nil
            }
        }
        if running { return waiting.answer(text) }
        let route = question.route(text, isCommand: parseFast(text) != nil)
        return route == .answer ? waiting.answer(text) : nil
    }

    /// The open question, or nil. A question ends 2 minutes after the reading did.
    private func openMainQuestion() -> DesktopMainQuestion? {
        guard let question = mainQuestion else { return nil }
        if question.isOpen(at: now(), speaking: echo.isSpeaking, readEnded: echo.lastEnded) { return question }
        mainQuestion = nil
        return nil
    }

    /// The sentences nobody read before the request ended, as one new request, or nil.
    package func takeLeftover() -> String? {
        guard let text = spoken.startNext() else { return nil }
        for index in midTask.indices where midTask[index].outcome == nil { midTask[index].outcome = "the request ended first, so it became a new request" }
        return text
    }

    private func noteMidTask(_ arrived: Date, _ outcome: String) {
        timing.add("mid-task message", ms: 0, note: DesktopMidTaskLog.note(seenAfter: nil, outcome: outcome))
    }

    /// The sentences the model has not read yet. Reading them is what lets the next action run.
    private func takeSpoken() -> [DesktopSpoken] {
        let taken = spoken.deliver()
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
    package func parseFast(_ text: String) -> [DesktopToolCall]? {
        fastPath.parse(text, last: lastCalls, memory: fastMemory, now: now())
    }

    /// Forgets the scroll that "more" would repeat: Esc, a stop or any other action.
    package func clearFastMemory() { fastMemory = nil }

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
            if result.isError { return Self.userFacing(result, call) }
        }
        lastCalls = calls
        rememberScroll(calls)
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
        var footer = "turns \(turnsUsed), screenshots \(screenshots), ended: \(endReason.isEmpty ? result.kind.rawValue : endReason)"
        if tokensSeen { footer += ", tokens in \(inputTokens) out \(outputTokens), largest request about \(largestRequest)" }
        if costSeen { footer += String(format: ", cost about $%.3f", costTotal) }
        for part in timing.tableParts(path: result.path, result: result.kind.rawValue, footer: footer) { writeLog(part) }
    }

    /// Keeps a finished request for the next ones. A request nobody made (noise, a dropped guess) is not kept.
    private func remember(_ transcript: String, result: DesktopAgentResult) {
        defer { memoryActions = [] }
        // A missing key or an unavailable screen (path "error") is not a request the model saw.
        guard result.kind != .ignored, result.path != "error" else {
            activity.finish(kind: .ignored, summary: "", at: now())
            return
        }
        // A live request carries a note of the actions it already ran. Those are in `memoryActions`, so the words are what comes before.
        let words = transcript.components(separatedBy: DesktopLiveSession.alreadyDoneMarker).first ?? transcript
        conversation.add(request: words, actions: memoryActions, answer: result.summary, at: now())
        // A live fast-path request never went through `run`, so its entry starts here with the actions it ran.
        if !activity.isRunning {
            activity.start(request: words, source: startedByChat ? .chat : .voice, at: now())
            memoryActions.forEach(activity.action)
        }
        // The Helper log row shows the text of the card, so the log and the card say the same thing.
        let outcome = DesktopRequestOutcome(result: result, targetName: (handoverAgentName ?? mainAgentName)())
        var written = outcome.map { DesktopEndNotice.make(for: $0).text } ?? result.summary
        // Part BB: the log keeps the model's summary for every end. A task that touched a page the capture rule would refuse keeps only
        // the fact that there was a summary (part AX, S645).
        if sawNotStorablePage, !result.summary.isEmpty { written = "summary not stored (page not storable)" }
        var checked: DesktopEndCheck.Result?
        switch outcome?.reason {
        case .done?, .fastCommand?: checked = result.check
        default: checked = nil
        }
        activity.finish(kind: result.kind, summary: written, shortfall: result.shortfall, check: checked, at: now())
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
    package func stop(reason: String, by: DesktopTask.Stopper = .voice) {
        fastMemory = nil
        guard state != .idle else { return }
        stopped = true
        stoppedBy = by
        stopReason = reason
        // A sentence the model never read is dropped with the request, so it does not come back as a new request after the stop.
        for index in midTask.indices where midTask[index].outcome == nil && midTask[index].seen == nil { midTask[index].outcome = "dropped by the stop" }
        spoken.drop("dropped by the stop")
        task?.cancel()
        screen.cancelRecording()
        dismissConfirmation()
        showMarker(nil)
        showTarget(nil)
    }

    /// Sets the running state without undoing a pause that landed meanwhile. A paused request keeps the new state for its resume.
    func setRunning(_ new: State) {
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
        if locked() { return Self.errorResult(path: "locked", Self.lockedMessage) }
        if let problem = screen.unavailable { return Self.errorResult(path: "error", problem) }
        // A phrase of a rule runs the rule with no model call. Without a matching rule it goes on as any request.
        if let (event, forced) = triggerEvent(for: transcript) {
            if let result = await runTriggerEvent(event, forced: forced) { return result }
            if forced { return DesktopAgentResult(kind: .ignored, path: "trigger", summary: "No rule matched.") }
        }
        let again = DesktopFastPath.isAgain(transcript)
        if let calls = parseFast(transcript) {
            setRunning(.acting)
            onStatus("Running")
            var summary = "Done."
            var kind = DesktopAgentResult.Kind.done
            // The Helper log row starts with this line, so a request that never reached the model reads as one.
            activity.action("Fast path, no model call")
            // What the screen looked like before, so the check after the settle can say whether the command did anything.
            let checkKind = calls.last.map(DesktopFastCheck.kind(for:)) ?? .notVisible
            var seen = DesktopFastCheck.Observation()
            let looksAtScreen: Bool = { switch checkKind { case .screenChanged, .front, .focusedValue: return true; default: return false } }()
            var beforeLines: [String] = []
            if looksAtScreen {
                let before = await readTree(label: "tree read")
                let state = await frontStateCapped(tree: before, print: nil)
                seen.beforeApp = state.app
                seen.beforeWindow = state.window
                beforeLines = state.lines
            }
            for call in calls {
                let result = await runCall(call)
                if result.isError { summary = Self.fastFailure(result, call); kind = result.declined ? .declined : (stopped ? .stopped : .failed); break }
                summary = Self.fastSuccess(result, call, fallback: DesktopFastCheck.shortLine(for: call))
            }
            var check = DesktopEndCheck.Result.notRun
            if kind == .done, let last = calls.last {
                if looksAtScreen {
                    // One settle, then the screen is read once more. The check costs no model call.
                    let waited = now()
                    let settled = await settleCapped()
                    timing.add("settle", since: waited, note: Self.settleNote(settled.outcome))
                    let after = await readTree(label: "tree read")
                    let state = await frontStateCapped(tree: after, print: settled.last)
                    seen.afterApp = state.app
                    seen.afterWindow = state.window
                    seen.pictureChanged = settled.outcome == .noSource ? nil : settled.changed
                    seen.treeChanged = state.lines != beforeLines
                    seen.tree = after.failure == nil ? after.shown : nil
                }
                let folder = last.name == "open_folder" ? Self.openedFolder(from: summary) : nil
                let verdict = DesktopFastCheck.evaluate(checkKind, call: last, folder: folder, seen)
                check = verdict.result
                if verdict.result == .failed { kind = .failed; summary = verdict.problem ?? DesktopFastCheck.failedText(last) }
            } else if kind != .done {
                check = .failed
            }
            if kind == .done { lastCalls = calls; rememberScroll(calls) }
            var ended = DesktopAgentResult(kind: kind, path: again ? "fast path (again)" : "fast path, no model call", summary: summary)
            ended.check = check
            return ended
        }
        var request = again && !lastRequest.isEmpty ? lastRequest : transcript
        // "continue" goes on with the request that ended early, from the screen as it is now and with its steps.
        var resumeNote = ""
        if let record = resumeRecord, record.isFresh(at: now()), DesktopResume.isContinue(transcript) {
            request = record.request
            resumeNote = "\n\n" + record.note
            steps = record.steps
            runLines = record.actions
            rememberAs = record.request
            // The stopped request is in the conversation as "already handled". It is not handled, so it is left out.
            conversation.removeLast(matching: record.request)
        } else {
            steps = DesktopSteps()
        }
        resumeRecord = nil
        currentRequest = request
        onSteps(steps.title)
        guard let provider = makeProvider() else { return Self.errorResult(path: "error", missingKey) }
        imageLimit = provider.imageLimit
        tilesAllowed = true
        let levels = effortSettings()
        effort = DesktopEffort(start: levels.start, max: levels.max, support: provider.effortSupport)
        fastMemory = nil
        taskStarted()
        let path = provider.name
        var sent = request + resumeNote
        // A question the main agent asked a moment ago may be what this sentence answers, so the model knows it.
        if !startedByChat, let question = openMainQuestion() {
            sent += question.modelNote
            timing.add("main question", ms: 0, note: "the open question went along")
        }
        if let earlier = conversation.earlier(at: now()) {
            sent += "\n\n" + earlier
            timing.add("conversation", ms: 0, note: "\(conversation.count(at: now())) earlier request(s) sent along")
        }
        setRunning(.acting)
        onStatus("Reading the window")
        let tree = await readTree(label: "tree read")
        if let failure = tree.failure, !tree.noApp { return Self.errorResult(path: path, failure) }
        lastTreeShown = tree.shown
        lastTreeFailure = tree.failure
        var history = DesktopHistory(head: DesktopAgentPrompt.head(request: sent, now: now()))
        let firstScreen = now()
        var block = withClock(await screenBlockCapped(after: nil, tree: tree))
        timing.add("screen", since: firstScreen, note: block.picture.map { "\($0.data.count / 1024) KB" } ?? "no picture")
        lastState = await frontStateCapped(tree: tree, print: nil)
        progress = DesktopProgress(tree: tree.shown)
        var lastText = ""
        var turn = 0
        // What the provider counted for the last request, and what its screen block was estimated at: the history is the difference.
        var lastPrompt: Int?
        var lastScreenEstimate = 0
        while true {
            turn += 1
            turnsUsed = turn
            await waitIfPaused()
            if stopped { return ending(.stopped, path: path, lastText: lastText) }
            turnResults = []
            actionSeconds = 0
            replyUnread = false
            setRunning(.thinking)
            // The count of the request before is of a history that no longer exists once it is folded: the estimate governs until the next report.
            if await compactIfNeeded(&history, provider: provider, reportedPrompt: lastPrompt, screenEstimate: lastScreenEstimate, turn: turn) {
                lastPrompt = nil
                // The folded turns carried the level; if none that stays does, the next result sends it again.
                effort.forgetSent()
            }
            if stopped { return ending(.stopped, path: path, lastText: lastText) }
            let messages = history.messages
            largestRequest = max(largestRequest, DesktopHistory.estimate(messages, system: DesktopAgentPrompt.system(effort: effort.offered), tools: DesktopAgentTools.tools(effort: effort.offered)))
            if effort.offered { writeLog(effort.stepLine(turn)) }
            lastScreenEstimate = DesktopCompaction.screenEstimate(block, limit: imageLimit)
            let started = now()
            let outcome: DesktopTurn
            // Thinking shows from here to the answer, and only then: it is computed from the requests in flight, never set by `start` or `run`.
            requestsInFlight += 1
            watchdog.requestStarted()
            onStatus("Thinking")
            onStatusState(lastActionTurn == turn - 1 && turn > 1 ? .checking : .thinking)
            func requestEnded() {
                // A run a replace left behind owns nothing any more: the new run counts its own requests.
                guard isCurrentRun else { return }
                requestsInFlight = max(0, requestsInFlight - 1)
                watchdog.requestEnded()
            }
            do {
                outcome = try await requestWithEffortRetry(provider: provider, history: &history, block: &block)
                requestEnded()
                // The answer of a run a replace left behind changes nothing: no cost, no record, no history, no check turn.
                guard isCurrentRun else { return DesktopAgentResult(kind: .stopped, path: path, summary: "Replaced.") }
            } catch is CancellationError {
                requestEnded()
                return ending(.stopped, path: path, lastText: lastText)
            } catch {
                requestEnded()
                if stopped { return ending(.stopped, path: path, lastText: lastText) }
                if let failure = error as? DesktopProviderError, failure.isStall {
                    // Both tries stalled. The step still gets its record, so the Helper log shows what waited and for how long.
                    let paid = failure.attempts.compactMap(\.cost).reduce(0, +)
                    if paid > 0 { costSeen = true; costTotal += paid; noteTaskCost(cost: paid, tokens: nil) }
                    var record = DesktopStepRecord(step: turn, firstToken: nil, model: failure.attempts.reduce(0) { $0 + $1.waited }, actions: 0, settle: 0,
                                                   picture: 0, usage: nil, attempts: failure.attempts)
                    record.actions = actionSeconds
                    for line in record.stallLines(provider: provider.name) { activity.action(line); writeLog(line) }
                    activity.step(record)
                    writeLog(record.line)
                    return ending(.stalled, path: path, lastText: lastText)
                }
                return ending(.failure(error.localizedDescription), path: path, lastText: lastText)
            }
            lastPrompt = outcome.usage?.prompt
            if let usage = outcome.usage {
                tokensSeen = true
                tokensTotal += usage.prompt
                inputTokens += usage.prompt
                outputTokens += usage.output ?? 0
            }
            if let cost = outcome.cost { costSeen = true; costTotal += cost }
            noteTaskCost(cost: outcome.cost, tokens: outcome.usage?.prompt)
            // One record per model step, written when the step ends however it ends. Settle and picture are filled in as they are known.
            var record = DesktopStepRecord(step: turn, firstToken: outcome.firstToken, model: outcome.total, actions: 0, settle: 0, picture: 0,
                                           usage: outcome.usage, firstByte: outcome.firstByte, streamTime: outcome.streamTime, attempts: outcome.attempts)
            for line in record.stallLines(provider: provider.name) { activity.action(line); writeLog(line) }
            defer {
                record.actions = actionSeconds
                activity.step(record)
                writeLog(record.line)
            }
            timing.add("model turn \(turn) headers", ms: outcome.headers * 1000)
            if let first = outcome.firstCall { timing.add("model → 1st action (turn \(turn))", ms: first * 1000, note: outcome.calls.first?.name ?? "") }
            timing.add("model turn \(turn) stream end", since: started, note: outcome.stopReason)
            lastText = outcome.text
            if stopped { return ending(.stopped, path: path, lastText: lastText) }
            if declined { return DesktopAgentResult(kind: .declined, path: path, summary: "Cancelled. You said no.") }
            // A sentence that arrived during this turn is read before the request can end.
            let said = takeSpoken()
            var note = ""
            if said.isEmpty {
                if let done = finished {
                    let verdict = DesktopEndCheck.evaluate(
                        done: DesktopEndCheck.Done(outcome: finishedOutcome, check: finishedCheck), lastActionTurn: lastActionTurn, doneTurn: turn,
                        actedBeforeInMessage: Self.actedBeforeDone(results: turnResults), screenSeen: screenSeen)
                    if !handedOver, verdict == .refuse {
                        // A done in the same message as an action is the one refused case: the screen after that action does not exist
                        // yet. The model gets one short error, and the next request carries the screen it should check.
                        finished = nil
                        finishedOutcome = nil
                        finishedCheck = ""
                        if let index = turnResults.firstIndex(where: { $0.call.name == "done" }) {
                            turnResults[index].outcome.text = DesktopEndCheck.refusalText
                            turnResults[index].outcome.isError = true
                        }
                        timing.add("done refused", ms: 0, note: "done came in the same message as an action")
                    } else if !handedOver, let refusal = await { () async -> String? in
                        var editOpen = false
                        if finishedOutcome == "done", hasEdit, !endGuard.openEditRefused {
                            editOpen = await screen.openEditStillOpen(id: lastEditID)
                            writeLog("Open edit check: \(editOpen ? "still open" : "not found open"); \(screen.openEditTrace)")
                        }
                        if finishedOutcome == "done", escapedEdit, !endGuard.openEditRefused {
                            let note = await screen.frontAppNote()
                            if case .refuse(let text, let line) = endGuard.checkEscapedEdit(outcome: finishedOutcome, escapedEdit: true, note: note) {
                                logCapped(line)
                                return text
                            }
                        }
                        return endGuardRefusal(summary: done, areas: finishedOutcome == "not_found" ? await screen.scrollAreaStates() : [], editOpen: editOpen,
                                               cause: screen.openEditCause, note: screen.openEditNote)
                    }() {
                        // A stated end the screen does not show: partial and failed are refused, and the model goes on.
                        finished = nil
                        finishedOutcome = nil
                        finishedCheck = ""
                        finishedBlocker = nil
                        if let index = turnResults.firstIndex(where: { $0.call.name == "done" }) {
                            turnResults[index].outcome.text = refusal
                            turnResults[index].outcome.isError = true
                            // The model goes on one level higher, within the maximum. At the maximum nothing changes and the log says so.
                            // The open-edit refusal says nothing about effort: the model has the same screen and the same task.
                            if refusal != DesktopEndGuard.openEditRefusal, case .raised(let level) = effort.raiseAfterRefusedDone() {
                                turnResults[index].outcome.text += " Effort is now \(level.rawValue)."
                            }
                        }
                        timing.add("done refused", ms: 0, note: "the stated end is not shown")
                    } else if !handedOver, !steps.openItems.isEmpty, !stepReminderGiven {
                        // A handed-over request is over for the desktop agent, whatever steps it listed.
                        // done with parts left gets one reminder. A second done ends the request, and the code names what is left.
                        stepReminderGiven = true
                        finished = nil
                        note = "\n(You called done, but these steps are still open:\n" + steps.openItems.map(\.text).joined(separator: "\n")
                            + "\nDo them, or mark them done or not_found with steps. If you cannot go on, call done again and say why.)"
                        timing.add("steps reminder", ms: 0, note: "\(steps.openItems.count) open")
                    } else {
                        endReason = "done"
                        lastRequest = request; lastCalls = replayable
                        let summary = handedOver ? done : Self.withMissing(done, steps: steps)
                        var checked: DesktopEndCheck.Result = .notRun
                        if case .end(let found) = verdict { checked = found }
                        var ended: DesktopAgentResult
                        if !handedOver, let shortfall = Self.shortfall(of: finishedOutcome) {
                            ended = DesktopAgentResult(kind: .failed, path: path, summary: summary, resumable: true, shortfall: shortfall)
                        } else if !handedOver, finishedOutcome == "failed" {
                            ended = DesktopAgentResult(kind: .failed, path: path, summary: summary, resumable: true)
                        } else {
                            ended = DesktopAgentResult(kind: .done, path: path, summary: summary)
                        }
                        ended.check = checked
                        if !handedOver {
                            ended.answer = ended.kind == .done ? finishedAnswer : nil
                            ended.blocker = finishedBlocker
                        }
                        return ended
                    }
                }
                if outcome.stopReason == "refusal" { return Self.errorResult(path: path, "The model declined this request.") }
                if outcome.stopReason == "max_tokens", turnResults.isEmpty { return Self.errorResult(path: path, "The model's answer was cut off before it finished.") }
                if turnResults.isEmpty {
                    // A turn with text and no calls ends the task at once. After actions nobody checked the screen, so the text is
                    // the summary and the check did not run. With no actions it is an answer.
                    var ended = DesktopAgentResult(kind: .done, path: path, summary: Self.withMissing(lastText.isEmpty ? "Done." : lastText, steps: steps))
                    ended.check = lastActionTurn == nil && !lastText.isEmpty ? .passed : .notRun
                    return ended
                }
            } else {
                finished = nil
                timing.add("mid-task message read", ms: 0, note: "\(said.count) sentence(s) went to the model")
                endGuard.userSpoke()
            }
            // One settle per turn, after all its calls ran, then the fresh tree and the change line. A turn of only reads changes nothing.
            var settled: DesktopSettle.Result?
            if turnResults.contains(where: { !Self.readOnly.contains($0.call.name) }) {
                setRunning(.acting)
                let waited = now()
                let result = await settleCapped()
                timing.add("settle", since: waited, note: Self.settleNote(result.outcome))
                record.settle = now().timeIntervalSince(waited)
                settled = result
            }
            let next = await readTree(label: "tree read")
            if turnResults.contains(where: Self.isActing) { lastActionTurn = turn }
            let pictureChanged: Bool? = settled.flatMap { $0.outcome == .noSource ? nil : $0.changed }
            noteUnchanged(tree: next.shown, pictureChanged: pictureChanged)
            let actingCalls = turnResults.filter(Self.isActing).map(\.call)
            // A scroll that came back "the page did not scroll" is an error, so it is not an acting call, yet it is the clearest miss there is.
            let missedScrolls = turnResults.filter { $0.call.name == "scroll" && $0.outcome.isError && $0.outcome.text.hasPrefix("error: the page did not scroll") }.map(\.call)
            // A list of this length that reads the same after only keys and scrolls did not move, whatever the whole-display picture says
            // (a clock, the pointer the scroll moved). The no-progress stop reads it so, as the repeat guard does.
            // Every call of the turn that is not a read was a key or a scroll, run, failed or refused alike.
            let movers = turnResults.filter { !Self.readOnly.contains($0.call.name) }
            let keysOnly = !movers.isEmpty && movers.allSatisfy { ["key", "scroll"].contains($0.call.name) }
            // A game moves inside its window while its tree stays the same, and the whole-display picture cannot tell that from a list that
            // did not scroll. Such a turn is judged by the front window's own difference (the working region when one is set). Without one
            // the tree alone decides, as before (CHANGE57).
            var windowChange: Bool?
            if keysOnly, let settled { windowChange = await screen.windowChanged(first: settled.first, last: settled.last) }
            if keysOnly { writeLog("Window picture: \(windowChange.map { $0 ? "changed" : "same" } ?? "not compared"); \(screen.windowTrace)") }
            let listStill = keysOnly && next.shown == lastTreeShown && next.shown.split(separator: "\n").count >= Self.longTreeLines && windowChange != true
            noteRepeats(actingCalls, missedScrolls: missedScrolls, pictureChanged: keysOnly ? (windowChange ?? pictureChanged) : pictureChanged, tree: next.shown,
                        windowJudged: keysOnly && windowChange != nil)
            var before = lastState
            before.print = settled?.first
            lastState = await frontStateCapped(tree: next, print: settled?.last)
            // The line goes on the last result that touches the screen: `set_effort` changes nothing there, and its text is exact.
            if let index = turnResults.lastIndex(where: { $0.call.name != "set_effort" }), turnResults[index].call.name != "wait" {
                turnResults[index].outcome.text += "\n" + DesktopStepChange.line(before: before, after: lastState)
            }
            lastTreeShown = next.shown
            lastTreeFailure = next.failure
            // Nothing changing on screen is a loop, not progress. A sentence from the user is new information and starts the counts again.
            if said.isEmpty {
                let held = turnResults.contains { $0.outcome.how == "held" }
                // A turn whose acting calls all said "already in front, nothing changed" changed nothing, whatever the tree shows now.
                let acting = turnResults.filter(Self.isActing)
                let noChange = !acting.isEmpty && acting.allSatisfy { $0.outcome.how == "already in front" }
                switch progress.record(calls: outcome.calls, tree: next.shown + (verifiedEdits > 0 ? "\n(\(verifiedEdits) verified edits)" : ""), pictureChanged: windowChange ?? ((pictureChanged ?? false) && !listStill), held: held,
                                       noChangeByResult: noChange) {
                case .fine: break
                case .warn:
                    note += "\n(" + DesktopProgress.warning + ")"
                    timing.add("no change", ms: 0, note: "\(progress.unchanged) turns without a new screen")
                case .stop(let why):
                    return ending(.stuck(why: why), path: path, lastText: lastText)
                }
            } else {
                progress.reset(tree: next.shown)
                toggleGuard.userSpoke()
                repeatGuard.userSpoke()
            }
            // A task the model has stated no end for gets one question, in the next request.
            if !endNoteGiven, currentTask?.endStated == false {
                endNoteGiven = true
                note += "\n(" + DesktopEndGuard.askNote + ")"
            }
            // The screen goes to the next request and is never stored. A picture the model asked for is sent once, as an extra of it.
            let taking = now()
            block = withClock(await screenBlockCapped(after: settled?.outcome, tree: next))
            block.extras = turnResults.compactMap { result in
                result.outcome.image.map { DesktopPicture.sniffed($0, caption: result.outcome.text) }
            }
            screenSeen = next.failure == nil || block.picture != nil
            timing.add("screen", since: taking, note: block.picture.map { "\($0.data.count / 1024) KB" } ?? "no picture")
            record.picture = now().timeIntervalSince(taking)
            var stored = turnResults.map { result -> DesktopMessage.Result in
                var kept = result
                kept.outcome.image = nil
                return kept
            }
            // Words heard while the step ran are a redirect: the level goes back to the start. A change of level goes out with the last
            // result of the step, and only once.
            if !said.isEmpty { effort.reset() }
            if let level = effort.unsent, !stored.isEmpty {
                stored[stored.count - 1].effort = level.rawValue
                effort.markSent()
            }
            history.add(text: outcome.text, calls: outcome.calls, results: stored, note: (said.isEmpty ? "" : spokenNote(said)) + note,
                        opaque: outcome.opaque)
        }
    }

    /// Runs one request. When the server answers 400 to an effort change, `set_effort` is off for the rest of the task, the change is taken
    /// out of the history, and the request goes again once without it.
    private func requestWithEffortRetry(provider: DesktopModelProvider, history: inout DesktopHistory, block: inout DesktopScreenBlock) async throws -> DesktopTurn {
        var messages = history.messages
        while true {
            do {
                return try await requestWithFallback(provider: provider, messages: messages, block: &block)
            } catch let failure as DesktopProviderError where failure.rejectedEffortUpdate && effort.offered && !stopped {
                effort.disable()
                history.clearEffort()
                messages = history.messages
                writeLog("The model did not accept an effort change, so set_effort is off for this task.")
            }
        }
    }

    /// The image limit of the model of this task, and whether a very large display may be cut in tiles. A refusal of a picture's size
    /// steps them down for the rest of the task.
    private var imageLimit = DesktopImageLimits.claudeStandard
    private var tilesAllowed = true
    private var lastScreenTree: DesktopTree?

    /// Runs one request. When the server refuses a picture for its size, the request goes again one step smaller: the standard Claude
    /// size, then the tiles merged into one picture, then without the working region. The main picture is never dropped.
    private func requestWithFallback(provider: DesktopModelProvider, messages: [DesktopMessage], block: inout DesktopScreenBlock) async throws -> DesktopTurn {
        var tries = 0
        while true {
            do {
                return try await requestTurn(provider: provider, messages: messages, block: &block)
            } catch {
                guard !stopped, tries < 3, let refusal = DesktopPictureFallback.refusal(error),
                      let step = DesktopPictureFallback.step(after: refusal, limit: imageLimit, tiled: block.tiles.count > 1, hasRegion: block.region != nil) else { throw error }
                tries += 1
                writeLog(step.logLine)
                activity.action(step.logLine)
                switch step {
                case .standardTier:
                    imageLimit = DesktopImageLimits.steppedDown(from: imageLimit) ?? imageLimit
                case .mergeTiles:
                    tilesAllowed = false
                case .dropRegion:
                    block.region = nil
                    block.regionFacts = nil
                    continue
                }
                if let tree = lastScreenTree {
                    let extras = block.extras
                    block = withClock(await screenBlockCapped(after: nil, tree: tree))
                    block.extras = extras
                }
            }
        }
    }

    /// How long a request may run with no tool call before words heard meanwhile are sent with it (part AO).
    package var resendAfter: TimeInterval = 4
    /// A tool call came in the request that is in flight.
    private var callThisRequest = false
    private var resendRequested = false

    /// Runs one model request. When words were heard and the request has made no tool call for `resendAfter` seconds, it is cancelled and
    /// sent again with the words on the screen block, so a long model turn does not delay an addition. The history prefix is unchanged.
    private func requestTurn(provider: DesktopModelProvider, messages: [DesktopMessage], block: inout DesktopScreenBlock) async throws -> DesktopTurn {
        while true {
            callThisRequest = false
            let sent = block
            let offered = effort.offered
            let request = Task { () throws -> DesktopTurn in
                try await provider.turn(history: messages, screen: sent, system: DesktopAgentPrompt.system(effort: offered),
                                        tools: DesktopAgentTools.tools(effort: offered)) { [weak self] call in
                    guard let self else { return DesktopToolResult(text: "stopped", isError: true) }
                    await self.noteCall()
                    return await self.handle(call)
                }
            }
            resendRequested = false
            let began = now()
            let watcher = Task { [weak self] in
                while !Task.isCancelled {
                    // The real clock, not the injected sleeper: a sleeper that returns at once would spin this loop on the main actor.
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard let self, !Task.isCancelled else { return }
                    if self.shouldResend(began: began) {
                        self.resendRequested = true
                        request.cancel()
                        return
                    }
                }
            }
            // A stop cancels this task, not the request: the request runs in a task of its own, so cancel it here and the run ends at once
            // instead of after the model response in flight.
            let result = await withTaskCancellationHandler { await request.result } onCancel: { request.cancel(); watcher.cancel() }
            watcher.cancel()
            if resendRequested, !stopped {
                resendRequested = false
                let said = takeSpoken()
                if !said.isEmpty {
                    block.text += spokenNote(said)
                    writeLog("Request sent again with the words heard meanwhile")
                    continue
                }
            }
            return try result.get()
        }
    }

    private func noteCall() { callThisRequest = true }

    private func shouldResend(began: Date) -> Bool {
        guard !callThisRequest, !stopped, let oldest = spoken.pending.first else { return false }
        return now().timeIntervalSince(max(began, oldest.arrived)) >= resendAfter
    }

    /// The clock line opens every screen the model gets. The screen is never stored in the history, so the line is never stored either.
    private func withClock(_ block: DesktopScreenBlock) -> DesktopScreenBlock {
        handoverTried.noteScreen()
        lastScreenHadNoPicture = block.picture == nil
        lastFrameFacts = block.frame
        var block = block
        if block.frame?.pageNotStorable == true, !sawNotStorablePage {
            sawNotStorablePage = true
            activity.redact = DesktopPageRedaction.redact
        }
        if block.frame?.pageNotStorable == true {
            block.log = block.log.map(DesktopPageRedaction.redact)
            if (frameSaverProvider?() ?? frameSaver) != nil, block.picture != nil { block.log.append(DesktopPageRedaction.frameNotSaved) }
        } else if let saver = frameSaverProvider?() ?? frameSaver, let picture = block.picture {
            let stamp = DesktopTaskClock.fileStamp(currentTask?.startedAt ?? now(), timeZone: timeZone)
            if stamp != frameStamp { frameStamp = stamp; frameStep = 0 }
            frameStep += 1
            if let name = saver.save(picture: picture, facts: block.frame, screenBlock: block.text, task: stamp, step: frameStep,
                                     regionPicture: block.region, regionFacts: block.regionFacts, tiles: block.tiles,
                                     effort: effort.current.rawValue, effortSource: effort.source.rawValue),
               let index = block.log.firstIndex(where: { $0.hasPrefix("Frame:") }) {
                block.log[index] += " [file \(name)]"
            }
        }
        for line in block.log {
            activity.action(line)
            writeLog(line)
        }
        guard let started = currentTask?.startedAt else { return block }
        var out = block
        out.text = DesktopTaskClock.line(now: now(), started: started, timeZone: timeZone) + "\n" + block.text
        return out
    }

    /// The model's summary with the parts it left out named by the code: those it did not find, and those still open.
    static func withMissing(_ summary: String, steps: DesktopSteps) -> String {
        guard let missing = steps.missing(from: summary) else { return summary }
        return summary + " " + missing
    }

    // MARK: Ending early, and spending

    /// Builds the end of a request that did not finish, in one place, and keeps what "continue" needs. Nothing here calls the model.
    /// An end the code wrote for a request that could not run: the card says why, in writing.
    static func errorResult(path: String, _ message: String) -> DesktopAgentResult {
        var result = DesktopAgentResult(kind: .failed, path: path, summary: message)
        result.early = .error(message: message)
        return result
    }

    private func ending(_ reason: DesktopEnding.Reason, path: String, lastText: String) -> DesktopAgentResult {
        let made = !runLines.isEmpty || !steps.isEmpty
        let text = DesktopEnding.make(reason, steps: steps, recent: recentTitles, lastText: lastText, resumable: made)
        let kind: DesktopAgentResult.Kind, why: String
        switch reason {
        case .stopped: kind = .stopped; why = "you stopped it"
        case .stuck(let because): kind = .failed; why = because
        case .failure(let message): kind = .failed; why = message
        case .stalled: kind = .failed; why = "the model stopped answering"
        case .stepHung(let step): kind = .failed; why = "the helper stopped responding at \(step)"
        }
        endReason = {
            switch reason {
            case .stopped: return stopReason.isEmpty ? "stopped" : stopReason
            case .stuck(let because): return because
            case .failure: return "provider error"
            case .stalled: return "model stalled"
            case .stepHung: return "step hung"
            }
        }()
        if made {
            lastRequest = currentRequest
            resumeRecord = DesktopResume(request: currentRequest, steps: steps, actions: runLines, reason: why, at: now())
        }
        var result = DesktopAgentResult(kind: kind, path: path, summary: text.summary, headline: text.headline, resumable: made)
        switch reason {
        case .stopped: result.stopper = stoppedBy
        case .stuck(let because): result.early = .noProgress(why: because)
        case .failure(let message): result.early = .error(message: message)
        case .stalled: result.early = .modelStalled
        case .stepHung(let step): result.early = .error(message: "The helper stopped responding at \(step).")
        }
        return result
    }

    /// Calls that only read or answer, so a done next to them needs no check.
    private static let nonActing: Set<String> = ["done", "wait", "screenshot", "capture", "list_windows", "read_window", "read_text",
                                                 "steps", "update_task", "draw", "element_at", "ask_main_agent", "hand_over", "trigger_rule"]

    /// Whether a call changed something. Reads, steps and drawings are not actions, and neither is a call that failed.
    static func isActing(_ result: DesktopMessage.Result) -> Bool {
        guard !result.outcome.isError, !nonActing.contains(result.call.name) else { return false }
        if result.call.name == "menu_bar" { return (result.call.args["name"] as? String)?.isEmpty == false }
        return true
    }

    /// An action that ran before the done in the same assistant message. Its result did not exist when the request was sent, so the
    /// screen the model looked at is from before it. Calls after a done are skipped and do not count.
    static func actedBeforeDone(results: [DesktopMessage.Result]) -> Bool {
        guard let index = results.firstIndex(where: { $0.call.name == "done" }) else { return false }
        return results[..<index].contains(where: isActing)
    }

    /// A press, click or hover that returned success while the tree and the picture stayed the same did not visibly do anything. The
    /// model is told, so it does not report the action as done. A turn with another action is left alone: that action may be what changed it.
    /// Feeds the repeat guard after a turn. A click_at after which the picture and the tree stayed the same had no effect. A turn with an
    /// acting call other than those that failed to do anything, after which the picture changed, lifts the guard: a repeat may work now.
    /// A tree with this many lines is a list or a page whose text moves when it scrolls.
    private static let longTreeLines = 12

    /// Whether a key call ends with the Escape key, from the key names alone.
    static func endsWithEscape(_ call: DesktopToolCall) -> Bool {
        let last: String?
        if let list = call.args["sequence"] as? [String] { last = list.last } else { last = call.args["combo"] as? String }
        guard let name = last?.lowercased().trimmingCharacters(in: .whitespaces) else { return false }
        return name == "escape" || name == "esc"
    }

    private func noteRepeats(_ calls: [DesktopToolCall], missedScrolls: [DesktopToolCall] = [], pictureChanged: Bool?, tree: String, windowJudged: Bool = false) {
        let acting = calls
        for call in acting {
            if call.name == "set_value" || call.name == "type_text", call.args["submit"] as? Bool != true {
                hasEdit = true
                lastEditID = call.name == "set_value" ? call.elementID : nil
                escapedEdit = false
            } else if call.name == "key" {
                escapedEdit = hasEdit && Self.endsWithEscape(call)
            } else if call.name != "key" {
                escapedEdit = false
                // A key (Return once, Tab) may leave the field open, as Calendar's popover stays open after one Return, so the check
                // still looks at it. A click or another action leaves the edit behind (CHANGE59).
                hasEdit = false
            }
        }
        if !missedScrolls.isEmpty, acting.allSatisfy({ ["key", "scroll"].contains($0.name) }) {
            writeLog(Self.keyTurnLine(pictureChanged: pictureChanged, before: lastTreeShown, after: tree) + ", scroll did not move the view")
            for call in missedScrolls { repeatGuard.noteNoEffect(call) }
            return
        }
        if !acting.isEmpty, acting.allSatisfy({ ["key", "scroll"].contains($0.name) }) {
            writeLog(Self.keyTurnLine(pictureChanged: pictureChanged, before: lastTreeShown, after: tree))
        }
        if !acting.isEmpty, pictureChanged == true || tree != lastTreeShown { endGuard.screenChanged(); endGuard.listScreenChanged() }
        if let pictureChanged, !pictureChanged, tree == lastTreeShown {
            for call in acting where ["click_at", "key", "scroll"].contains(call.name) { repeatGuard.noteNoEffect(call) }
        } else if pictureChanged == true, !windowJudged, tree == lastTreeShown, tree.split(separator: "\n").count >= Self.longTreeLines {
            // The picture is the whole display, so a clock or another window changes it on its own. A list of this length that reads the
            // same after a scroll or a key did not move, whatever the picture says.
            for call in acting where ["key", "scroll"].contains(call.name) { repeatGuard.noteNoEffect(call) }
        } else if pictureChanged == true, !acting.contains(where: { $0.name == "drag" }) {
            repeatGuard.screenChanged()
        }
    }

    /// One Helper log line for a turn of only keys and scrolls: what the repeat guard saw (bench test 4 pressed page down 309 times and
    /// the guard never fired, and the log did not say why).
    static func keyTurnLine(pictureChanged: Bool?, before: String?, after: String) -> String {
        let picture = pictureChanged.map { $0 ? "picture changed" : "picture same" } ?? "no picture compared"
        let lines = after.split(separator: "\n", omittingEmptySubsequences: false)
        guard let before else { return "Keys and scrolls: \(picture), no tree before" }
        if before == after { return "Keys and scrolls: \(picture), tree same (\(lines.count) lines)" }
        let old = before.split(separator: "\n", omittingEmptySubsequences: false)
        let at = zip(old, lines).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(old.count, lines.count)
        let was = at < old.count ? String(old[at].prefix(60)) : "(end)"
        let now = at < lines.count ? String(lines[at].prefix(60)) : "(end)"
        return "Keys and scrolls: \(picture), tree differs at line \(at + 1) of \(lines.count): \"\(was)\" became \"\(now)\""
    }

    private func noteUnchanged(tree: String, pictureChanged: Bool?) {
        let watched: Set<String> = ["press", "click", "click_at", "hover", "show_menu"]
        let quiet: Set<String> = ["done", "wait", "screenshot", "capture", "list_windows", "read_window", "element_at"]
        let ran = turnResults.filter { !$0.outcome.isError }
        let actions = ran.filter { watched.contains($0.call.name) }
        guard !actions.isEmpty, ran.allSatisfy({ watched.contains($0.call.name) || quiet.contains($0.call.name) }) else { return }
        guard tree == lastTreeShown else { return }
        // The picture is compared when there is one. A pixel click cannot be judged from the tree alone.
        if pictureChanged == true { return }
        let treeOnly = pictureChanged == nil
        if actions.contains(where: { DesktopAgentTools.blind.contains($0.call.name) }), treeOnly { return }
        for index in turnResults.indices where watched.contains(turnResults[index].call.name) && !turnResults[index].outcome.isError {
            let name = turnResults[index].call.name
            let same = treeOnly ? "the tree is the same, and no picture was compared" : "the tree and the picture are the same"
            turnResults[index].outcome.text += DesktopAgentTools.showsOnly.contains(name)
                ? (treeOnly ? " Nothing new appeared in the tree after this (no picture was compared; take a screenshot if the page draws it itself)."
                            : " Nothing new appeared on screen after this: \(same).")
                : " Nothing on the screen changed after this: \(same). The \(name == "press" ? "press" : "click") may not have done anything. Try another way or tell the user it did not work; do not report it as done."
        }
    }

    /// Calls that only read, answer or write the plan. A turn of them changes nothing on screen, so it is not waited for.
    private static let readOnly: Set<String> = ["wait", "update_task", "list_windows", "read_window", "menu_bar", "element_at", "screenshot", "capture", "steps", "ask_main_agent", "done", "read_text"]

    private static func settleNote(_ outcome: DesktopSettle.Outcome) -> String {
        switch outcome {
        case .settled(let after): return String(format: "settled after %.2f s", after)
        case .stillChanging: return "still changing at the cap"
        case .stopped: return "stopped"
        case .noSource: return "no picture source"
        }
    }

    private func readTree(label: String) async -> DesktopTree {
        let started = now()
        watchdog.pulse(DesktopStepWatchdog.readingTheWindow)
        onStatusState(.reading)
        let cap = deadlines.tree
        let read = await DesktopStepDeadline.race(cap: cap) { await self.screen.readTree() }
        watchdog.pulse()
        guard let tree = read else {
            logCapped("Window read took over \(Self.seconds(cap)) s, sent without it")
            timing.add(label, since: started, note: "took over \(Self.seconds(cap)) s")
            return DesktopTree(text: "", count: 0, failure: "The window could not be read in time (it took over \(Self.seconds(cap)) s), so there is no tree this step. Work from the picture.")
        }
        timing.add(label, since: started, note: tree.failure == nil ? "\(tree.count) elements" : "failed")
        return tree
    }

    // MARK: Capped waits (part AM)

    /// A line for the Helper log and the request's activity: a wait that passed its cap names itself, so the next hang does too.
    private func logCapped(_ line: String) {
        activity.action(line)
        writeLog(line)
    }

    private static func seconds(_ value: TimeInterval) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// The settle, with a cap over the whole of it, its samples included. A settle that passes the cap ends as `.stillChanging`, and the
    /// step goes on with the last picture or none.
    private func settleCapped() async -> DesktopSettle.Result {
        watchdog.pulse(DesktopStepWatchdog.takingTheScreen)
        onStatusState(.looking)
        let cap = deadlines.settle
        let stop: () -> Bool = { [unowned self] in self.stopped }
        let result = await DesktopStepDeadline.race(cap: cap + DesktopStepDeadline.settleGrace) { await self.screen.settle(stopped: stop) }
        watchdog.pulse()
        guard let result else {
            logCapped("Screen still changing after \(Self.seconds(cap)) s")
            return DesktopSettle.Result(outcome: .stillChanging, first: nil, last: nil, elapsed: cap)
        }
        return result
    }

    private func frontStateCapped(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State {
        watchdog.pulse(DesktopStepWatchdog.takingTheScreen)
        let cap = deadlines.frontState
        let state = await DesktopStepDeadline.race(cap: cap) { await self.screen.frontState(tree: tree, print: print) }
        watchdog.pulse()
        guard let state else {
            logCapped("Front window state took over \(Self.seconds(cap)) s, sent without it")
            return DesktopStepChange.State(app: "", window: "", lines: tree.shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), print: print)
        }
        return state
    }

    private func screenBlockCapped(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock {
        watchdog.pulse(DesktopStepWatchdog.takingTheScreen)
        onStatusState(.looking)
        lastScreenTree = tree
        screen.setPictureLimit(imageLimit, tiles: tilesAllowed)
        let cap = deadlines.picture
        let block = await DesktopStepDeadline.race(cap: cap) { await self.screen.screenBlock(after: after, tree: tree) }
        watchdog.pulse()
        guard let block else {
            logCapped("Screen picture took over \(Self.seconds(cap)) s, sent without it")
            return DesktopScreenBlock(text: (after == nil ? "Screen:\n" : "New screen:\n") + tree.shown
                + "\n(No picture this step: taking it took over \(Self.seconds(cap)) s. Work from the elements, read_window and element_at.)")
        }
        return block
    }

    /// The shortfall a `done` outcome names, nil for done, failed or no outcome.
    package static func shortfall(of outcome: String?) -> DesktopAgentResult.Shortfall? {
        switch outcome {
        case "partial": return .partial
        case "wrong_result": return .wrongResult
        case "not_found": return .notFound
        default: return nil
        }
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
    /// An error of a text tool may quote the document, so what the user and the summary see leaves it out.
    /// A fast-path request that is one scroll that worked: "more" repeats it, and a "more" that worked refreshes the time.
    private func rememberScroll(_ calls: [DesktopToolCall]) {
        guard calls.count == 1, let call = calls.first, call.name == "scroll" else { return }
        fastMemory = DesktopFastPathMemory(direction: (call.args["direction"] as? String ?? "down").lowercased(), at: now())
    }

    /// The short line a fast-path request ends with: what it did, in a few words.
    private static func fastSuccess(_ result: DesktopToolResult, _ call: DesktopToolCall, fallback: String) -> String {
        switch call.name {
        case "scroll": return "Scrolled \((call.args["direction"] as? String ?? "down").lowercased())."
        case "open_folder": return result.text
        case "type_text": return "Typed it."
        default: return fallback
        }
    }

    /// The folder name of "Opened Downloads in Finder.", for the check of the Finder window's title.
    static func openedFolder(from text: String) -> String? {
        guard text.hasPrefix("Opened "), text.hasSuffix(" in Finder.") else { return nil }
        return String(text.dropFirst("Opened ".count).dropLast(" in Finder.".count))
    }

    /// The failure line of a fast-path request. Typing into a password field is refused with its own sentence.
    private static func fastFailure(_ result: DesktopToolResult, _ call: DesktopToolCall) -> String {
        if call.name == "type_text", result.text.contains("password field") { return "I don't type into password fields." }
        return userFacing(result, call)
    }

    private static func userFacing(_ result: DesktopToolResult, _ call: DesktopToolCall) -> String {
        if DesktopTextTools.names.contains(call.name), !result.declined { return "The text edit did not work." }
        // A failed scroll says why in its first sentence. The rest is advice for the model.
        // Only the two "view did not move" errors are cut. Any other scroll error keeps its full text.
        let moveErrors = ["error: the page did not scroll.", "error: the view did not move."]
        if call.name == "scroll", !result.declined, moveErrors.contains(where: result.text.hasPrefix) {
            let text = String(result.text.dropFirst(7))
            let first = text.components(separatedBy: ". ").first ?? text
            let sentence = first.hasSuffix(".") ? first : first + "."
            return sentence.prefix(1).uppercased() + sentence.dropFirst()
        }
        return result.text
    }

    /// The time spent inside this step's actions, added up. Calls run while the model still streams, so it overlaps the model's time.
    private var actionSeconds: TimeInterval = 0

    private func runCall(_ call: DesktopToolCall) async -> DesktopToolResult {
        let began = Date()
        let result = await runCallBody(call)
        actionSeconds += Date().timeIntervalSince(began)
        return result
    }

    private func runCallBody(_ call: DesktopToolCall) async -> DesktopToolResult {
        // Any action ends what "more" would repeat. A fast-path scroll that works sets it again when its request ends.
        fastMemory = nil
        if handedOver { return DesktopToolResult(text: "skipped", how: "skipped") }
        await waitIfPaused()
        if stopped { return DesktopToolResult(text: "stopped by the user", isError: true) }
        if let held = await heldForSpeech() { return held }
        if let gate, await gate.wait() == false { return DesktopToolResult(text: "stopped by the user", isError: true) }
        if call.malformed { return DesktopToolResult(text: "error: tool input was not valid JSON", isError: true) }
        if replyUnread { return DesktopToolResult(text: "skipped: read the reply first, then decide", isError: true, how: "skipped") }
        if call.name == "wait" { return await runWait(call) }
        if call.name == "wait_for_reply" || call.name == "wait_for_change" { return DesktopToolResult(text: "Unknown tool. Use wait.", isError: true) }
        if call.name == "ask_main_agent" { return await askMain(call) }
        if call.name == "hand_over" { return await handOverCall(call) }
        if call.name == "trigger_rule" { return await triggerRule(call) }
        if call.name == "update_task" { return updateTask(call) }
        if call.name == "set_effort" {
            let set = effort.set(level: call.args["level"])
            return DesktopToolResult(text: set.text, isError: set.isError, how: "effort")
        }
        if call.name == "steps" {
            let text = steps.apply(call.args)
            onSteps(steps.title)
            return DesktopToolResult(text: text, how: "steps")
        }
        if call.name == "done" {
            let summary = (call.args["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Done."
            finished = summary
            finishedOutcome = call.args["outcome"] as? String
            finishedCheck = (call.args["check"] as? String) ?? ""
            finishedBlocker = DesktopEndGuard.Blocker.parse(call.args["blocker"])
            finishedAnswer = (call.args["answer"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            return DesktopToolResult(text: "ok", finished: summary)
        }
        handoverTried.note(tool: call.name)
        watchdog.pulse(DesktopStepWatchdog.running(call.name))
        let target = await screen.target(of: call)
        if let refusal = toggleGuard.check(call, label: target.label, at: now()) {
            logCapped("Refused \(call.name) \(target.label): it toggles again")
            return DesktopToolResult(text: "error: " + refusal, isError: true, how: "refused")
        }
        if let refusal = repeatGuard.check(call, label: target.label) {
            logCapped(refusal == DesktopRepeatGuard.menuRefusal ? "Refused a repeat of a menu command that already went through" : DesktopRepeatGuard.logLine(for: call))
            return DesktopToolResult(text: "error: " + refusal, isError: true, how: "refused")
        }
        onStatusState(.acting(call, label: target.label, secure: target.secure))
        if let point = target.point, !DesktopPointerCompanion.movesPointer(call.name) { showMarker(point) }
        showTarget(DesktopHighlightPlan.plan(call: call, target: target, frame: target.frame, dropFrame: target.dropFrame, dropPoint: target.dropPoint))
        onPresence(DesktopPresence.acting(call))
        var approved = false
        if DesktopConfirmation.reason(for: call, label: target.label, secure: target.secure) != nil,
           !(target.asksAboutSending && DesktopConfirmation.onlySendsMessage(call, label: target.label, secure: target.secure)),
           !target.asksAboutPaying {
            guard await ask(DesktopConfirmation.question(for: call, label: target.label, secure: target.secure, payment: target.payment)) else {
                return DesktopToolResult(text: "the user declined", isError: true, how: "declined", declined: true)
            }
            approved = true
        }
        if !approved, ["type_text", "set_value", "edit_text"].contains(call.name), let text = call.args["text"] as? String,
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

    /// The model's one-line reason for a hand-over, on one line and at most 120 characters.
    static func handOverReason(_ value: Any?) -> String {
        let flat = ((value as? String) ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return flat.isEmpty ? "no reason given" : String(flat.prefix(120))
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
        let conditions = DesktopHandoverPolicy.Conditions(
            nothingToLookAt: lastScreenHadNoPicture && lastTreeFailure != nil,
            protectedApp: lastTreeFailure.map(DesktopLiveWindowCheck.isRefusal) == true,
            refusedBefore: handoverRefused, frame: lastFrameFacts)
        var triedLine: String?
        switch DesktopHandoverPolicy.check(call: call, triedSoFar: handoverTried, conditions: conditions) {
        case .refuse(let text):
            handoverRefused = true
            activity.action("Hand over refused: look first")
            return DesktopToolResult(text: "error: \(text)", isError: true, how: "hand over refused")
        case .allow(let tried):
            if tried { triedLine = handoverTried.line(app: (lastState.app.isEmpty ? "the front app" : lastState.app)) }
        }
        let name = (handoverAgentName ?? mainAgentName)()
        setRunning(.acting)
        onStatus("Passing to \(name)\u{2026}")
        onPresence(.onTheWay)
        showMarker(nil)
        showTarget(nil)
        let started = now()
        let context = await screen.handoverContext(with: DesktopHandoverWith(argument: call.args["with"]))
        if stopped { return DesktopToolResult(text: "stopped by the user", isError: true) }
        let note = (memoryActions + (triedLine.map { [$0] } ?? [])).isEmpty ? nil : (memoryActions + (triedLine.map { [$0] } ?? [])).joined(separator: "; ")
        let reason = Self.handOverReason(call.args["reason"])
        let outcome = await handOver(DesktopHandoverRequest(words: words, context: context, note: note, reason: reason == "no reason given" ? nil : reason))
        timing.add("action hand_over", since: started, note: "\(outcome == .passed ? "passed" : "failed"), \(context == nil ? "no context" : "with context")")
        switch outcome {
        case .failed(let reason):
            return DesktopToolResult(text: "error: the request did not reach \(name): \(reason)", isError: true, how: "hand over failed")
        case .passed:
            wordsSent = true
            sentSaid = carried
            handedOver = true
            let summary = "Passed to \(name)"
            finished = summary
            let line = "passed the request to \(name): \(reason)" + (triedLine.map { ". \($0)" } ?? "")
            memoryActions.append(line)
            activity.action(line)
            activity.handedOver(to: name)
            return DesktopToolResult(text: "ok. The request is with \(name). Your part is over.", finished: summary, how: "handed over")
        }
    }

    /// `wait`: watches the whole screen once a second with no model call, until a change holds still, the time is up or the user speaks.
    /// Esc, the helper's x and `desktop_helper_stop` reach `stop`, which ends it within one sample.
    private func runWait(_ call: DesktopToolCall) async -> DesktopToolResult {
        let parsed = DesktopWait.parse(args: call.args, now: now(), timeZone: timeZone)
        guard case .success(let wait) = parsed else {
            if case .failure(let failure) = parsed { return DesktopToolResult(text: "error: \(failure.message)", isError: true) }
            return DesktopToolResult(text: "error: \(DesktopWait.errorArguments)", isError: true)
        }
        guard screen.unavailable == nil else { return DesktopToolResult(text: "error: \(screen.unavailable ?? "")", isError: true) }
        setRunning(.acting)
        onStatus("Waiting…")
        onStatusState(.waiting(until: wait.until))
        waiting = true
        waitRunning = true
        showMarker(nil)
        showTarget(nil)
        let started = now()
        let before = lastState
        let result = await DesktopWaitWatch.run(
            wait: wait,
            lastWake: lastWake,
            sample: { [screen] in await screen.readChange() },
            stopped: { [weak self] in (self?.stopped ?? true) || Task.isCancelled },
            spoke: { [weak self] in !(self?.spoken.isEmpty ?? true) },
            now: { [weak self] in self?.now() ?? Date() },
            sleep: { [sleeper] seconds in await sleeper(seconds) })
        waiting = false
        waitRunning = false
        onStatus("Working")
        lastWake = now()
        replyUnread = true
        memoryActions.append("waited")
        let woke = await readTree(label: "tree read after wait")
        let after = await frontStateCapped(tree: woke, print: nil)
        let text = Self.waitText(result, before: (before.app, before.window), after: (after.app, after.window))
        let length = DesktopWait.durationText(result.elapsed)
        let word: String
        switch result.reason {
        case .change: word = "change"
        case .timeUp: word = "time up"
        case .voice: word = "voice"
        case .stopped: word = "stopped"
        case .noWindow: word = "nothing to watch"
        }
        activity.action("Waited \(length): woke on \(word)")
        timing.add("action wait", since: started, note: word)
        let failed = result.reason == .noWindow || result.reason == .stopped
        return DesktopToolResult(text: text, isError: failed, how: "waited")
    }

    /// What the model reads after a wait: "woke: change after 4 min 12 s.", one line about what changed, and the note.
    static func waitText(_ result: DesktopWaitWatch.Result, before: (app: String, window: String), after: (app: String, window: String)) -> String {
        let length = DesktopWait.durationText(result.elapsed)
        switch result.reason {
        case .noWindow: return "error: nothing to watch: the screen could not be read."
        case .stopped: return "stopped by the user"
        case .voice: return "woke: voice after \(length).\nThe user spoke. Read what they said."
        case .timeUp, .change:
            let head = result.reason == .change ? "woke: change after \(length)." : "woke: time up after \(length)."
            var line: String
            if result.treeOnly {
                line = result.linesChanged > 0 ? "Changed: \(result.linesChanged) lines in the front window." : "Nothing changed."
                line += " Watched the front window's elements only: no picture of the screen could be taken."
            } else {
                line = DesktopWaitChange.describe(before: result.before, after: result.after, mask: result.mask,
                                                  front: (before: before, after: after))
                if result.reason == .timeUp, result.pending {
                    line = (result.heldStill ? "A change was pending, held back by min_interval_seconds. " : "The screen kept changing until the time was up. ") + line
                }
            }
            var text = head + "\n" + line
            if let note = result.note { text += "\n" + note }
            return text
        }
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
        // A recording holds this call for up to 30 s. `waiting` keeps the user's typing from pausing it, and Stop and Esc twice still work.
        let recording = call.name == "capture" ? DesktopCaptureRequest.seconds(from: call.args)?.seconds : nil
        if let recording {
            waiting = true
            onStatus(DesktopCaptureText.recordingStatus(seconds: recording))
        }
        defer { if recording != nil { waiting = false } }
        let work: () async -> DesktopToolResult = { [toolPause] in
            await self.screen.perform(call, approved: approved) { [weak self] question in
                guard let self else { return false }
                toolPause.set(true)
                defer { toolPause.set(false) }
                return await self.ask(question)
            }
        }
        let result: DesktopToolResult
        // `wait` and `ask_main_agent` have their own limits, a recording runs up to 30 s, and a question to the user stops the clock.
        if call.name == "capture" || call.name == "wait" || call.name == "ask_main_agent" {
            result = await work()
        } else {
            let cap = deadlines.tool
            if let raced = await DesktopStepDeadline.race(cap: cap, paused: toolPause, work) {
                result = raced
            } else {
                logCapped("\(call.name) took over \(Self.seconds(cap)) s, the helper stopped waiting for it")
                result = DesktopToolResult(text: "error: \(call.name) did not finish within \(Self.seconds(cap)) s, so the helper stopped waiting for it. Look at the current screen before you try again.",
                                           isError: true, how: "timed out")
            }
        }
        watchdog.pulse()
        if !Self.readOnly.contains(call.name) { screen.actionFinished(at: now()) }
        if !result.isError { toggleGuard.noteRan(call, label: target?.label ?? "", at: now()) }
        if call.name == "drag", result.isError, result.text.contains(DesktopDragCheck.noEffectMarker) { repeatGuard.noteNoEffect(call) }
        if !result.isError, let menuItem = result.menuItem { repeatGuard.noteMenuCommand(call, name: menuItem) }
        // An error of a text tool may quote the document, so its note says only that it failed.
        timing.add(label, since: started, note: result.isError ? (DesktopTextTools.names.contains(call.name) ? "failed" : "failed: " + Self.reason(of: result)) : result.how)
        if !result.isError, call.name == "edit_text", (call.args["action"] as? String) != "select" { verifiedEdits += 1 }
        if result.declined { declined = true }
        if call.name == "capture", let preview = result.captured { onCapture(preview) }
        if call.name == "screenshot" || call.name == "capture" {
            if !result.isError { screenshots += 1 }
        }
        if !["screenshot", "done", "wait", "steps"].contains(call.name) {
            // The last action tried, also when it failed, so the end of a stuck request can name it.
            recentTitles.append(DesktopStepTitle.title(for: call, label: target?.label ?? "", secure: target?.secure ?? false))
            if recentTitles.count > 6 { recentTitles.removeFirst() }
        }
        if !result.isError, !["screenshot", "done", "wait", "steps"].contains(call.name) {
            actionLog.append(call.name)
            let line = DesktopConversation.describe(call, label: target?.label ?? "", secure: target?.secure ?? false)
            memoryActions.append(line)
            activity.action(line)
            runLines.append(line)
        }
        if !result.isError, call.elementID == nil, call.args["from_id"] == nil, !["screenshot", "capture", "done", "wait"].contains(call.name),
           !DesktopTextTools.names.contains(call.name) {
            replayable.append(call)
        }
        return result
    }

    /// Asks the question in the pill and waits. A no, or no answer, cancels the request.
    func ask(_ question: String, marksDeclined: Bool = true) async -> Bool {
        let before = state
        state = .confirming
        confirmingSince = now()
        onPresence(.asking)
        onStatus(question)
        let started = now()
        let yes = stopped ? false : await confirm(question)
        input.confirmed(at: now())
        timing.add("confirm", since: started, note: yes ? "allowed" : "declined")
        if !yes, marksDeclined { declined = !stopped }
        if state == .confirming { state = before }
        confirmingSince = nil
        return yes
    }
}
