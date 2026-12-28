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

    package var revision = 0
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
    package var companion = Config.DesktopCompanion.flame

    package init() {}

    /// The JSON the routes and the desktop app use. Keys are snake case, as the rest of the remote API.
    package var json: [String: Any] {
        var object: [String: Any] = ["revision": revision, "mode": mode.rawValue, "look": look.rawValue, "title": title, "detail": detail,
                                     "thinking": thinking, "can_resume": canResume, "companion": companion.rawValue]
        if let label { object["label"] = label }
        if let card {
            var wire: [String: Any] = ["kind": card.kind, "text": card.text, "buttons": card.buttons]
            if let hint = card.hint { wire["hint"] = hint }
            object["card"] = wire
        }
        if let flame { object["flame"] = ["x": flame.x, "y": flame.y] }
        if let target {
            var wire: [String: Any] = ["shape": target.shape, "label": target.label, "effect": target.effect]
            if let frame = target.frame { wire["frame"] = ["x": frame.x, "y": frame.y, "width": frame.width, "height": frame.height] }
            if let point = target.point { wire["point"] = ["x": point.x, "y": point.y] }
            object["target"] = wire
        }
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

    package init(agent: DesktopAgent, config: @escaping () -> Config) {
        self.agent = agent
        self.config = config
        wire()
    }

    package var isActive: Bool { busy || agent.isRunning }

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
        let was = isActive || pending != nil || view.mode != .idle
        if agent.isRunning || pending != nil { agent.stop(reason: "the helper was closed", by: .helperX) }
        resolve(false, ended: true)
        if !agent.isRunning { settle(after: 0) }
        return was
    }

    /// The flame follows the pointer the agent moves. Called from the Mac's pointer driver.
    package func pointerMoved(_ point: DesktopPoint) {
        guard view.mode == .working else { return }
        view.flame = point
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

    /// The user's own key or mouse, from the Mac's event monitor. Two Esc presses stop the task, other input pauses it.
    package func receive(_ event: DesktopInputGuard.Event, userData: Int64 = 0) { agent.receive(event, userData: userData) }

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

    // MARK: The end

    private func begin(title: String, detail: String) {
        stepPresence = nil
        endResult = nil
        statusStep = nil
        view.mode = .working
        view.title = title
        view.detail = detail
        view.card = nil
        view.target = nil
        view.flame = nil
        view.canResume = false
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
            hold = notice.hold(spokenSeconds: 0)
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
        publish()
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
            view = DesktopAgentView.idle(after: view)
            publish()
        }
        guard seconds > 0 || cardHold > 0 else { return quiet() }
        settleTask = Task { [weak self] in
            guard let self else { return }
            await sleeper(max(seconds, cardHold))
            if !Task.isCancelled { quiet() }
        }
    }

    // MARK: Publishing

    private func publish() {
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
        view.look = view.mode == .idle ? .off : DesktopAvatarLook.look(presence: presence, agentThinking: view.thinking, result: endResult, modeOn: view.mode == .listening, micOpen: false)
        view.companion = config().desktopControl.companion
        let setting = config().desktopControl.showStatusLabel
        view.label = DesktopStatusModel.make(look: view.look, step: statusStep, modeOn: view.mode != .idle, setting: setting)
        view.revision += 1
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
