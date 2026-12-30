import Foundation

/// What the desktop app draws for the voice agent: the avatar's look, the card beside it, the marker where the agent acts and the
/// label under the flame. The runner publishes one after each change, numbered by `revision`.
package struct DesktopAgentView: Equatable {
    package enum Mode: String, Equatable { case idle, listening, working, paused, asking, finished, failed }

    package struct Card: Equatable {
        package var kind: String
        package var text: String
        package var buttons: [[String: String]]
        package var hint: String?
    }

    package struct Target: Equatable {
        package var shape: String
        package var frame: DesktopRect?
        package var point: DesktopPoint?
        package var label: String
        package var effect: String
    }

    /// The marks of the `draw` tool and the big message. The desktop app draws them on one window per display.
    package struct Ink: Equatable {
        package var id: Int
        package var shapes: [DesktopDrawShape]
        package var message: String?
        /// The frame of the window the marks are on, in screen points. The message goes to the display that holds its centre.
        package var window: DesktopRect?
    }

    /// The running task, for the chip by the avatar. `title` is cut to one line, as the Swift app's chip cuts it.
    package struct Chip: Equatable {
        package var id: String
        package var title: String
        /// Seconds since 1970 when the task began, so the app counts the running time itself.
        package var startedAt: Double
        /// The end the model stated ("until the game is over"), or nil.
        package var until: String?
        /// Whether `desktopControl.showTaskTime` is on.
        package var showTime: Bool
    }

    /// A line the desktop app reads aloud with the saved voice. `id` grows with every line, also across a restart of the server, so a client
    /// that read a line already knows it by its id. The audio comes from `POST /v1/desktop-agent/speech/:id`.
    package struct Speak: Equatable {
        package var id: Int
        package var text: String
    }

    package var revision = 0
    package var speak: Speak?
    package var ink: Ink?
    package var chip: Chip?
    package var mode = Mode.idle
    package var look = DesktopAvatarLook.off
    package var title = ""
    package var detail = ""
    package var label: String?
    package var card: Card?
    package var flame: DesktopPoint?
    package var target: Target?
    package var thinking = false
    package var canResume = false
    /// Desktop mode is on: the microphone of the desktop app stays open between requests.
    package var modeOn = false
    package var companion = Config.DesktopCompanion.flame

    package init() {}

    /// The JSON the routes and the desktop app use. Keys are snake case, as the rest of the remote API. `part` is nil for everything,
    /// `state` for all but the ink and the chip, and `ink` or `chip` for that part alone with the revision.
    package func json(part: String? = nil) -> [String: Any] {
        if part == "ink" { return ["revision": revision, "ink": ink.map(Self.wire) ?? NSNull()] }
        if part == "chip" { return ["revision": revision, "chip": chip.map(Self.wire) ?? NSNull()] }
        var object: [String: Any] = ["revision": revision, "mode": mode.rawValue, "look": look.rawValue, "title": title, "detail": detail,
                                     "thinking": thinking, "can_resume": canResume, "mode_on": modeOn, "companion": companion.rawValue]
        if let label { object["label"] = label }
        if let speak { object["speak"] = ["id": speak.id, "text": speak.text] }
        if let card {
            var wire: [String: Any] = ["kind": card.kind, "text": card.text, "buttons": card.buttons]
            if let hint = card.hint { wire["hint"] = hint }
            object["card"] = wire
        }
        if let flame { object["flame"] = ["x": flame.x, "y": flame.y] }
        if let target {
            var wire: [String: Any] = ["shape": target.shape, "label": target.label, "effect": target.effect]
            if let frame = target.frame { wire["frame"] = Self.wire(frame) }
            if let point = target.point { wire["point"] = ["x": point.x, "y": point.y] }
            object["target"] = wire
        }
        if part == nil {
            if let ink { object["ink"] = Self.wire(ink) }
            if let chip { object["chip"] = Self.wire(chip) }
        }
        return object
    }

    package var json: [String: Any] { json(part: nil) }

    private static func wire(_ rect: DesktopRect) -> [String: Any] { ["x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height] }

    private static func wire(_ ink: Ink) -> [String: Any] {
        let shapes: [[String: Any]] = ink.shapes.map { shape in
            var item: [String: Any] = ["kind": shape.kind.rawValue, "points": shape.points.map { ["x": $0.x, "y": $0.y] }, "label": shape.label, "number": shape.number]
            if let rect = shape.rect { item["rect"] = wire(rect) }
            return item
        }
        var object: [String: Any] = ["id": ink.id, "shapes": shapes]
        if let message = ink.message { object["message"] = message }
        if let window = ink.window { object["window"] = wire(window) }
        return object
    }

    private static func wire(_ chip: Chip) -> [String: Any] {
        var object: [String: Any] = ["id": chip.id, "title": chip.title, "started_at": chip.startedAt, "show_time": chip.showTime]
        if let until = chip.until { object["until"] = until }
        return object
    }
}

/// Runs the voice agent without a window. The desktop app records a request and posts it, the runner transcribes it, hands the words to
/// `DesktopAgent` and publishes what the avatar, the card and the marker should show. A question the agent asks waits for `approve` or
/// `deny`. The Swift app's `DesktopAgentController` does the same work and draws the views itself.
@MainActor
package final class DesktopAgentRunner {
    package static let answerTimeout: TimeInterval = 30
    /// How many published views the runner keeps for a client that reads late and for tests.
    package static let historyLimit = 200

    package let agent: DesktopAgent
    package private(set) var view = DesktopAgentView()
    package private(set) var history: [DesktopAgentView] = []
    /// Called after each change, with the new view.
    package var onChange: (DesktopAgentView) -> Void = { _ in }
    /// Called when marks start or stop showing. The Mac server watches the user's input while they show, so a scroll clears them.
    package var onInkShown: (Bool) -> Void = { _ in }
    private var inkWasShown = false
    /// The part the last published change was about: `state`, `ink` or `chip`. It is set before `onChange` runs.
    package private(set) var lastPart = "state"
    /// Turns a recording into words. Throws a sentence for the card.
    package var transcribe: (Data, String) async throws -> String = { _, _ in throw DesktopAgentRunnerError.noSpeech }
    package var config: () -> Config
    /// Sleeps for a number of seconds. A test replaces it.
    package var sleeper: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    package var now: () -> Date = { Date() }
    /// Where a line for the Helper log goes.
    package var writeLog: (String) -> Void = { _ in }

    private var stepPresence: DesktopPresence?
    private var pending: CheckedContinuation<Bool, Never>?
    private var pendingTimeout: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var requestText = ""
    private var busy = false
    private var statusStep: DesktopStatusState?
    private(set) var mode = DesktopMode()
    /// The mode went off while a recorded request waited for its words, so the request does not start.
    private var offWhileTranscribing = false

    /// How a sentence heard while a task runs ended. The wire value is `outcome` of `POST /v1/desktop-agent/heard`.
    package enum Heard: String, Equatable {
        case stopped, paused, ignored
        case ownVoice = "own_voice"
    }

    /// How long a line may play before the server marks it as ended without the client's word, so a client that never says so cannot
    /// leave the echo guard open for good.
    package static let speechLimit: TimeInterval = 90
    /// The lines the client may still ask the audio of, by id.
    private var lines: [Int: (text: String, echo: UUID)] = [:]
    private var lastLine = Int(Date().timeIntervalSince1970 * 1000)

    package init(agent: DesktopAgent, config: @escaping () -> Config) {
        self.agent = agent
        self.config = config
        wire()
    }

    package var isActive: Bool { busy || agent.isRunning }

    /// Desktop mode is on.
    package var modeOn: Bool { mode.isOn }

    // MARK: Desktop mode

    /// The shortcut turned desktop mode on. The helper listens until the mode is turned off. A request that runs keeps running.
    package func turnModeOn() {
        guard !mode.isOn else { return }
        mode.turnOn()
        offWhileTranscribing = false
        settleTask?.cancel()
        if !isActive, pending == nil {
            statusStep = nil
            view = DesktopAgentView.listening(after: view)
        }
        publish()
    }

    /// Turns the mode off for `reason`. A running task stops, a waiting question is answered no, and a reason with a notice shows its
    /// text on the card. The helper goes back into the pet.
    package func turnModeOff(_ reason: DesktopModeOffReason) {
        guard mode.isOn, DesktopModeOffPolicy.allows(reason) else { return }
        mode.turnOff()
        endSpeech()
        writeLog(reason.logLine())
        settleTask?.cancel()
        let running = agent.isRunning || pending != nil
        if busy, !agent.isRunning { offWhileTranscribing = true }
        if running { agent.stop(reason: reason.tag, by: .modeOff(reason)) }
        resolve(false, ended: true)
        if !agent.isRunning { presentModeOff(reason, taskRunning: running) }
    }

    /// The end of the mode: the avatar is off with no flame, and the card of a reason that notifies stays for its hold.
    private func presentModeOff(_ reason: DesktopModeOffReason, taskRunning: Bool) {
        stepPresence = nil
        endResult = nil
        statusStep = nil
        flameSide = nil
        view = DesktopAgentView.idle(after: view)
        var hold: TimeInterval = 0
        if let notice = DesktopEndNotice.notice(for: .modeOff(reason, taskRunning: taskRunning)) {
            view.card = Self.card(.notice(notice.text))
            hold = notice.hold(spokenSeconds: 0)
        }
        publish()
        settle(after: 0, cardHold: hold)
    }

    // MARK: Entry points

    /// The recording started in the desktop app: the avatar listens until the clip arrives.
    package func listening() {
        guard !isActive else { return }
        settleTask?.cancel()
        statusStep = nil
        view.mode = .listening
        view.title = "Listening…"
        view.detail = ""
        view.card = nil
        view.target = nil
        publish()
    }

    /// A recorded request. Nil when the agent is busy with another one. The task ends when the request ends.
    @discardableResult
    package func start(clip: Data, mime: String) -> Task<Void, Never>? {
        guard !isActive else { return nil }
        busy = true
        settleTask?.cancel()
        begin(title: "Got it…", detail: "")
        return Task { [weak self] in
            guard let self else { return }
            defer { busy = false }
            let words: String
            do {
                words = try await transcribe(clip, mime)
            } catch {
                fail((error as? DesktopAgentRunnerError)?.message ?? error.localizedDescription)
                return
            }
            if offWhileTranscribing {
                offWhileTranscribing = false
                return
            }
            await run(transcript: words)
        }
    }

    /// Words that were already transcribed. Nil when the agent is busy.
    @discardableResult
    package func start(transcript: String) -> Task<Void, Never>? {
        guard !isActive else { return nil }
        busy = true
        settleTask?.cancel()
        begin(title: "Got it…", detail: "")
        return Task { [weak self] in
            guard let self else { return }
            defer { busy = false }
            await run(transcript: transcript)
        }
    }

    private func run(transcript: String) async {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            // Nothing was heard: nothing came of it, and the avatar goes.
            settle(after: 0)
            return
        }
        guard let task = agent.start(transcript: words, timing: DesktopTiming()) else {
            fail("The desktop agent is busy.")
            return
        }
        agent.requestFromUser = true
        stepPresence = nil
        requestText = words
        view.mode = .working
        view.title = "Working…"
        view.detail = words
        view.card = nil
        publish()
        let generation = agent.generation
        let result = await task.value
        if !agent.wasReplaced(generation: generation) { finished(result) }
    }

    /// The chat's `desktop_do`: runs a task like a spoken one and returns how it ended, or nil while another request is running.
    package func runForChat(_ task: String) async -> DesktopAgentResult? {
        guard !isActive else { return nil }
        busy = true
        defer { busy = false }
        settleTask?.cancel()
        begin(title: "Working…", detail: task)
        guard let running = agent.start(transcript: task, timing: DesktopTiming()) else {
            // begin() already showed the request, so the avatar goes.
            settle(after: 0)
            return nil
        }
        agent.startedByChat = true
        agent.requestFromUser = false
        defer { agent.startedByChat = false }
        requestText = task
        let generation = agent.generation
        let result = await withTaskCancellationHandler { await running.value } onCancel: { Task { @MainActor [weak self] in self?.agent.stop(reason: "the chat request ended") } }
        if !agent.wasReplaced(generation: generation) { finished(result) }
        return result
    }

    /// Asks the user about an action another agent wants to take (a `desktop_*` tool call). It shares the card with the voice agent's questions,
    /// so a question that already waits makes this one answer no.
    package func askApproval(_ question: String) async -> Bool {
        guard pending == nil, !agent.isRunning else { return false }
        settleTask?.cancel()
        let answer = await ask(question)
        if !isActive { settle(after: 0) }
        return answer
    }

    /// The x on the avatar and `desktop_helper_stop`: stops what runs, answers a waiting question no and hides the helper. True when anything was running or showing.
    @discardableResult
    package func closeHelper() -> Bool {
        let was = isActive || pending != nil || view.mode != .idle || mode.isOn
        clearInk(reason: "the helper was closed")
        if mode.isOn {
            turnModeOff(.mainAgent)
            return was
        }
        if agent.isRunning || pending != nil { agent.stop(reason: "the helper was closed", by: .helperX) }
        resolve(false, ended: true)
        if !agent.isRunning { settle(after: 0) }
        return was
    }

    /// The displays' frames in global top-left points, set by the Mac server. They place the flame beside the pointer.
    package var displays: () -> [DesktopRect] = { [] }
    /// The side of the pointer the flame is on, kept while the pointer stays near the middle of its display.
    private var flameSide: DesktopHelperSide?

    /// The flame follows the pointer the agent moves, beside it and not on it (`DesktopPointerCompanion`). Called from the Mac's
    /// pointer driver.
    package func pointerMoved(_ point: DesktopPoint) {
        guard view.mode == .working else { return }
        let anchor = DesktopPointerCompanion.anchor(pointer: point, displays: displays(), current: flameSide)
        flameSide = anchor.side
        view.flame = anchor.point
        publish()
    }

    /// The screen areas of the desktop app's own card and avatar, so a click never lands on them. The app reports them when they change.
    package var areas: [DesktopRect] = []

    /// The Yes on the card, or a spoken yes.
    package func approve() { resolve(true) }
    /// The No on the card.
    package func deny() { resolve(false) }

    /// The shortcut or the x: stops what runs and answers a waiting question no.
    package func stop(reason: String = "stop", by: DesktopTask.Stopper = .shortcut) {
        guard agent.isRunning || pending != nil else {
            // Nothing runs: the helper just hides.
            settle(after: 0)
            return
        }
        agent.stop(reason: reason, by: by)
        resolve(false, ended: true)
    }

    /// The words of the card for a request that ended because the connection to the computer it acts on dropped. Set by `connectionLost`.
    private var lostText: String?

    /// The connection to the computer the request acts on dropped. The request stops, the card says so, and nothing is sent again.
    package func connectionLost(_ text: String) {
        guard agent.isRunning || pending != nil else { return }
        lostText = text
        agent.stop(reason: "connection lost", by: .shortcut)
        resolve(false, ended: true)
    }

    /// The user's own key or mouse, from the Mac's event monitor. Two Esc presses stop the task, other input pauses it.
    package func receive(_ event: DesktopInputGuard.Event, userData: Int64 = 0) {
        // Marks sit on a picture that moves when the user scrolls, so a scroll of his own clears them.
        if case .scroll = event, userData != DesktopInputGuard.ownEventMarker, var life = inkLife {
            life.scrolled()
            inkLife = life
            clearInk(reason: DesktopDrawLife.Reason.scrolled.rawValue)
        }
        agent.receive(event, userData: userData)
    }

    /// The shortcut while a request is paused continues it.
    package func resume() { agent.resume() }

    // MARK: The agent's callbacks

    private func wire() {
        agent.confirm = { [weak self] question in await self?.ask(question) ?? false }
        agent.dismissConfirmation = { [weak self] in self?.resolve(false, ended: true) }
        agent.showMarker = { [weak self] point in
            guard let self else { return }
            view.flame = point
            publish()
        }
        agent.showTarget = { [weak self] highlight in
            guard let self else { return }
            view.target = highlight.map(Self.target)
            publish()
        }
        agent.onTask = { [weak self] task in self?.taskChanged(task) }
        agent.onStatus = { [weak self] status in
            guard let self, view.mode == .working || view.mode == .paused else { return }
            view.title = status
            publish()
        }
        agent.onStatusState = { [weak self] state in self?.statusStep = state }
        agent.onPresence = { [weak self] presence in
            self?.stepPresence = presence
            self?.publish()
        }
        agent.onState = { [weak self] state in self?.stateChanged(state) }
        agent.onRequesting = { [weak self] _ in
            guard let self else { return }
            view.thinking = agent.showsThinking
            publish()
        }
        agent.onCostNotice = { [weak self] text in
            guard let self, view.card?.kind != "approval" else { return }
            view.card = Self.card(.notice(text))
            if DesktopEndNotice.speaks(DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true), context: speakContext(startedByChat: false)) { speak(text) }
            publish()
        }
        agent.taskLimit = { [weak self] in self?.config().desktopControl.taskLimit ?? DesktopTaskLimit() }
        agent.effortSettings = { [weak self] in
            let control = self?.config().desktopControl ?? Config.DesktopControl()
            return (min(control.agentEffort, control.agentEffortMax), control.agentEffortMax)
        }
        agent.writeLog = { [weak self] line in self?.writeLog(line) }
    }

    /// The agent's state changed. The Mac wiring calls this after it hooks the same callback for the input monitor.
    package func stateChanged(_ state: DesktopAgent.State) {
        view.thinking = agent.showsThinking
        switch state {
        case .paused: view.mode = .paused
        case .confirming: view.mode = .asking
        case .thinking, .acting: if view.mode == .paused || view.mode == .asking { view.mode = .working }
        case .idle: break
        }
        publish()
    }

    private static func target(_ highlight: DesktopHighlight) -> DesktopAgentView.Target {
        let effect: String
        switch highlight.effect {
        case .none: effect = "none"
        case .click: effect = "click"
        case .typing: effect = "typing"
        case .drag: effect = "drag"
        }
        switch highlight.shape {
        case .outline(let rect): return .init(shape: "outline", frame: rect, point: nil, label: highlight.label, effect: effect)
        case .ring(let point): return .init(shape: "ring", frame: nil, point: point, label: highlight.label, effect: effect)
        }
    }

    private static func card(_ card: DesktopCard) -> DesktopAgentView.Card {
        let kind: String
        switch card.kind {
        case .approval: kind = "approval"
        case .question: kind = "question"
        case .failure: kind = "failure"
        case .notice: kind = "notice"
        case .task: kind = "task"
        }
        // The Swift app also listens for a spoken yes or no, so its card says "Or say yes or no." The server hears nothing, so the hint goes.
        return .init(kind: kind, text: card.text, buttons: card.buttons.map { ["title": $0.title, "role": $0.role.rawValue] }, hint: nil)
    }

    // MARK: Questions

    /// Asks on the card and waits. A click on Yes continues. Anything else, or the timeout, cancels.
    private func ask(_ question: String) async -> Bool {
        resolve(false)
        return await withCheckedContinuation { continuation in
            pending = continuation
            view.mode = .asking
            view.title = question
            view.detail = "Click Yes."
            view.card = Self.card(.approval(question))
            // The question is said aloud too, under the rules of every helper line.
            if DesktopEndNotice.speaks(DesktopEndNotice(text: question, spoken: question, kind: .approval, closable: true), context: speakContext(startedByChat: false)) {
                speak(question)
            }
            publish()
            pendingTimeout = Task { [weak self] in
                guard let self else { return }
                await sleeper(Self.answerTimeout)
                if !Task.isCancelled { resolve(false) }
            }
        }
    }

    private func resolve(_ yes: Bool, ended: Bool = false) {
        guard let continuation = pending else { return }
        pending = nil
        pendingTimeout?.cancel()
        pendingTimeout = nil
        view.mode = .working
        if view.card?.kind == "approval" { view.card = nil }
        publish()
        continuation.resume(returning: yes)
    }

    // MARK: Talking while a task runs

    /// The sentence the desktop app heard while a task runs, asks or waits paused. It is read like the Mac reads it: the app's own
    /// voice is dropped, a stop word stops the task, a wait word pauses it, and any other sentence is dropped and logged. The mode must
    /// be on, because the microphone is open during a task only then.
    package func heard(clip: Data, mime: String) async -> Heard {
        guard mode.isOn, agent.isRunning else { return .ignored }
        let received = now()
        let words: String
        do {
            words = try await transcribe(clip, mime)
        } catch {
            writeLog("A sentence heard while the task ran could not be read.")
            return .ignored
        }
        // The task may have ended while the clip was read.
        guard mode.isOn, agent.isRunning else { return .ignored }
        let arrived = now()
        let said = received.addingTimeInterval(-Self.clipSeconds(clip))
        switch agent.speechScreen.screen(words, from: said.addingTimeInterval(-DesktopEchoGuard.lag), to: arrived, path: "heard") {
        case .keep: break
        case .drop(.echo): return .ownVoice
        case .drop(let reason):
            agent.dropped(words, reason: reason.rawValue)
            return .ignored
        }
        switch DesktopInterrupt.classify(words) {
        case .stop:
            stop(reason: "you said stop", by: .voice)
            return .stopped
        case .wait:
            guard agent.state != .confirming else { break }
            agent.pause()
            if agent.state == .paused { return .paused }
        case .none, .retry:
            break
        }
        agent.dropped(words, reason: "not a stop or wait word")
        return .ignored
    }

    /// Seconds of a 16 kHz mono 16-bit WAV with a 44 byte header. Zero for anything shorter.
    private static func clipSeconds(_ clip: Data) -> TimeInterval {
        clip.count > 44 ? TimeInterval(clip.count - 44) / 32_000 : 0
    }

    private func speakContext(startedByChat: Bool) -> DesktopEndNotice.SpeakContext {
        let config = config()
        return DesktopEndNotice.SpeakContext(speechOn: config.speech.canSpeak, quiet: false, voiceModeActive: false, chatReading: false,
                                             startedByChat: startedByChat, speakReplies: config.desktopControl.speakReplies)
    }

    /// Puts a line in the view for the desktop app to read aloud, and marks it as playing in the echo guard so the microphone does not
    /// take it for a command. The line ends when the app says so, or after `speechLimit`.
    private func speak(_ text: String) {
        lastLine += 1
        let id = lastLine
        lines[id] = (text, agent.echo.began(text, at: now()))
        for old in lines.keys.sorted().dropLast(4) { speechEnded(id: old); lines[old] = nil }
        view.speak = DesktopAgentView.Speak(id: id, text: text)
        Task { [weak self] in
            guard let self else { return }
            await sleeper(Self.speechLimit)
            speechEnded(id: id)
        }
    }

    /// The text of a line the client may still play, or nil for a line it never had.
    package func speechText(id: Int) -> String? { lines[id]?.text }

    /// The desktop app finished playing the line, or could not.
    package func speechEnded(id: Int) {
        guard let line = lines[id] else { return }
        agent.echo.ended([line.echo], at: now())
    }

    private func endSpeech() {
        for id in lines.keys { speechEnded(id: id) }
    }

    // MARK: The end

    private func begin(title: String, detail: String) {
        // A drawing clears when the next request starts.
        clearInk(reason: "a new request")
        stepPresence = nil
        endResult = nil
        statusStep = nil
        view.mode = .working
        view.title = title
        view.detail = detail
        view.card = nil
        view.target = nil
        view.flame = nil
        flameSide = nil
        view.canResume = false
        view.speak = nil
        publish()
    }

    private func fail(_ message: String) {
        view.mode = .failed
        view.title = message
        view.detail = ""
        view.card = Self.card(.failure(message, offersSettings: DesktopCard.needsSettings(message, missingKey: agent.missingKey)))
        publish()
        settle(after: DesktopCard.failureSeconds)
    }

    private func finished(_ result: DesktopAgentResult) {
        stepPresence = nil
        if let text = lostText {
            lostText = nil
            fail(text)
            return
        }
        if case .modeOff(let reason)? = result.stopper {
            presentModeOff(reason, taskRunning: true)
            return
        }
        let ended: DesktopAvatarLook.Result
        switch result.kind {
        case .done:
            view.mode = .finished
            ended = result.handedOver ? .handedOver : .done
        case .ignored:
            settle(after: 0)
            return
        case .failed:
            view.mode = .failed
            ended = .failed
        case .stopped, .declined:
            view.mode = .finished
            ended = .stopped
        }
        view.title = result.headline ?? result.summary
        view.detail = result.headline == nil ? "" : result.summary
        view.canResume = result.resumable && result.kind == .failed
        let outcome = DesktopRequestOutcome(result: result, targetName: (agent.handoverAgentName ?? agent.mainAgentName)())
        var silent = false
        if case .modeOff? = result.stopper {} else if let outcome { silent = DesktopEndPresentation.decide(outcome).isNone }
        endResult = silent ? nil : ended
        var hold: TimeInterval = 0
        if let outcome, !silent, let notice = DesktopEndNotice.notice(for: outcome) {
            let speaks = DesktopEndNotice.speaks(notice, context: speakContext(startedByChat: result.startedByChat))
            hold = notice.hold(spokenSeconds: speaks ? DesktopEndNotice.estimatedSeconds(of: notice.spoken) : 0)
            if speaks, let line = notice.spoken { speak(line) }
            if view.card?.kind != "approval" {
                switch notice.kind {
                case .failure: view.card = Self.card(.failure(notice.text, offersSettings: DesktopCard.needsSettings(notice.text, missingKey: agent.missingKey)))
                case .question: view.card = Self.card(.question(notice.text)); hold = 0
                case .notice, .approval, .task: view.card = Self.card(.notice(notice.text))
                }
            }
        } else {
            view.card = nil
        }
        view.target = nil
        view.flame = nil
        flameSide = nil
        publish()
        if inkLife != nil { inkFinishedAt = now() }
        settle(after: silent ? 0 : DesktopAvatarHold.seconds(ended), cardHold: hold)
    }

    /// How the last request ended, while its look shows.
    private var endResult: DesktopAvatarLook.Result?

    /// The look returns to idle after the hold. The card stays for its own hold when that is longer.
    private func settle(after seconds: TimeInterval, cardHold: TimeInterval = 0) {
        settleTask?.cancel()
        let quiet = { [weak self] in
            guard let self, !agent.isRunning, pending == nil else { return }
            endResult = nil
            view = mode.isOn ? DesktopAgentView.listening(after: view) : DesktopAgentView.idle(after: view)
            publish()
        }
        guard seconds > 0 || cardHold > 0 else { return quiet() }
        settleTask = Task { [weak self] in
            guard let self else { return }
            await sleeper(max(seconds, cardHold))
            if !Task.isCancelled { quiet() }
        }
    }

    // MARK: The draw tool's ink

    private var inkLife: DesktopDrawLife?
    /// Marks show now, with or without a request running.
    package var inkShowing: Bool { view.ink != nil }
    private var inkWatch: Task<Void, Never>?
    private var inkFinishedAt: Date?
    private var inkCount = 0

    /// The `draw` tool ran: show the shapes and the message, or clear them when `shapes` is nil, and watch the window they are on. A new
    /// call replaces the marks. Drawing never touches the request.
    package func drawing(_ shapes: [DesktopDrawShape]?, message: String?, window: DesktopRect?, app: String) {
        guard let shapes else { return clearInk(reason: "draw clear") }
        inkCount += 1
        view.ink = DesktopAgentView.Ink(id: inkCount, shapes: shapes, message: message, window: window)
        inkLife = DesktopDrawLife(window: window, app: app)
        inkFinishedAt = isActive ? nil : now()
        writeLog("drawing shown: \(shapes.count) shapes\(message == nil ? "" : " and a message")")
        publish(part: "ink")
        inkWatch?.cancel()
        inkWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.checkInk()
            }
        }
    }

    /// The marks end when the window they are on moves, closes or leaves the front, and a few seconds after the answer.
    package func checkInk(at date: Date? = nil) async {
        guard var life = inkLife else { return }
        let date = date ?? now()
        // The hold starts 1.5 s after the request ended.
        if let ended = inkFinishedAt, !isActive, date.timeIntervalSince(ended) > 1.5 {
            life.answerEnded(at: date)
            inkLife = life
            inkFinishedAt = nil
        }
        let probe = await agent.screen.frontWindowProbe()
        guard inkLife != nil, let reason = life.check(window: probe?.frame, frontApp: probe?.app, at: date) else { return }
        clearInk(reason: reason.rawValue)
    }

    /// The x on the big message, or the app's clear. With `messageOnly` and marks left, only the message goes and the marks keep their
    /// life rules. Otherwise all the ink goes.
    package func clearInk(reason: String = "cleared", messageOnly: Bool = false) {
        guard var ink = view.ink else {
            inkLife = nil
            inkWatch?.cancel()
            inkWatch = nil
            return
        }
        if messageOnly, !ink.shapes.isEmpty {
            ink.message = nil
            view.ink = ink
        } else {
            view.ink = nil
            inkLife = nil
            inkWatch?.cancel()
            inkWatch = nil
            inkFinishedAt = nil
        }
        writeLog("drawing cleared: \(reason)")
        publish(part: "ink")
    }

    // MARK: The task chip

    /// The running task changed or ended. The chip shows while a task runs and goes with it.
    private func taskChanged(_ task: DesktopTask?) {
        var next: DesktopAgentView.Chip?
        if let task, task.isRunning {
            let chip = DesktopTaskChip.make(task: task, now: now(), showTime: false)
            next = DesktopAgentView.Chip(id: String(Int(task.startedAt.timeIntervalSince1970 * 1000)), title: chip.task,
                                         startedAt: task.startedAt.timeIntervalSince1970, until: task.activeEnd.map(DesktopTaskChip.clipEnd),
                                         showTime: config().desktopControl.showTaskTime)
        }
        guard next != view.chip else { return }
        view.chip = next
        publish(part: "chip")
    }

    // MARK: Publishing

    private func publish(part: String = "state") {
        lastPart = part
        let presenceMode: DesktopPresence.Mode
        switch view.mode {
        case .idle, .listening: presenceMode = .listening
        case .working: presenceMode = .working
        case .paused: presenceMode = .paused
        case .asking: presenceMode = .asking
        case .finished: presenceMode = .finished
        case .failed: presenceMode = .failed
        }
        let presence = DesktopPresence.derive(mode: presenceMode, starting: false, gotIt: view.title == "Got it…", step: stepPresence, micOpen: false)
        view.modeOn = mode.isOn
        view.look = view.mode == .idle ? .off : DesktopAvatarLook.look(presence: presence, agentThinking: view.thinking, result: endResult, modeOn: mode.isOn, micOpen: false)
        view.companion = config().desktopControl.companion
        let setting = config().desktopControl.showStatusLabel
        view.label = DesktopStatusModel.make(look: view.look, step: statusStep, modeOn: mode.isOn || view.mode != .idle, setting: setting)
        view.revision += 1
        if (view.ink != nil) != inkWasShown {
            inkWasShown = view.ink != nil
            onInkShown(inkWasShown)
        }
        history.append(view)
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        onChange(view)
    }
}

extension DesktopAgentView {
    /// The view of a helper that is hidden: nothing shows, and the revision keeps counting.
    fileprivate static func idle(after previous: DesktopAgentView) -> DesktopAgentView {
        var view = DesktopAgentView()
        view.revision = previous.revision
        view.companion = previous.companion
        // The marks and the chip have their own life. Settling the avatar does not end them.
        view.ink = previous.ink
        view.chip = previous.chip
        return view
    }

    /// The view of a helper in desktop mode with nothing to do: it listens, and shows the listening look.
    fileprivate static func listening(after previous: DesktopAgentView) -> DesktopAgentView {
        var view = idle(after: previous)
        view.mode = .listening
        view.title = "Listening…"
        return view
    }
}

package enum DesktopAgentRunnerError: Error, Equatable {
    case noSpeech
    case failed(String)

    package var message: String {
        switch self {
        case .noSpeech: return "There is no speech model to read the request."
        case .failed(let text): return text
        }
    }
}
