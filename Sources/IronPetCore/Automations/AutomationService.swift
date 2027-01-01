import Foundation
import enum IronPetKit.SharedSymbols

/// What an automation shows: one bubble, plus optionally a macOS notification.
package struct AutomationNotice {
    package init(
        id: String,
        symbol: String,
        tint: Tint = .info,
        title: String,
        subtitle: String? = nil,
        body: String? = nil,
        buttons: [Button] = [],
        expires: TimeInterval? = nil,
        systemNotification: Bool = false,
        macOnly: Bool = false,
        automationIDs: [String] = [],
        url: URL? = nil,
        isBreakReminder: Bool = false,
        notificationType: NotificationType = .reminder,
        summary: String? = nil,
        detail: String? = nil,
        links: [NotificationLink] = [],
        notificationID: String? = nil
    ) {
        self.id = id
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.buttons = buttons
        self.expires = expires
        self.systemNotification = systemNotification
        self.macOnly = macOnly
        self.automationIDs = automationIDs
        self.url = url
        self.isBreakReminder = isBreakReminder
        self.notificationType = notificationType
        self.summary = summary
        self.detail = detail
        self.links = links
        self.notificationID = notificationID
    }

    package enum Tint { case info, good, bad, warn }
    package struct Button {
        package init(
            title: String,
            primary: Bool = false,
            destructive: Bool = false,
            marksRead: Bool = false,
            openURL: URL? = nil,
            run: @escaping () -> Void
        ) {
            self.title = title
            self.primary = primary
            self.destructive = destructive
            self.marksRead = marksRead
            self.openURL = openURL
            self.run = run
        }

        package var title: String
        package var primary = false
        package var destructive = false
        /// Pressing it marks the stored notification read (Done).
        package var marksRead = false
        /// The address the button opens. The client that shows the bubble opens it, as the `open-url` action.
        package var openURL: URL?
        package var run: () -> Void
    }

    package var id: String
    package var symbol: String
    package var tint: Tint = .info
    package var title: String
    package var subtitle: String?
    package var body: String?
    package var buttons: [Button] = []
    /// nil stays until answered.
    package var expires: TimeInterval?
    package var systemNotification = false
    /// The buttons decide something only the Mac may decide (approving an automation or a desktop action). The remote API shows the
    /// bubble without them.
    package var macOnly = false
    /// The automation this belongs to, so a notification's Done and Snooze can find it.
    package var automationIDs: [String] = []
    /// What the bubble's Open button opens, kept so the activity log can offer it later.
    package var url: URL?
    /// A break reminder (`Automation.isBreakReminder`), which is not news after a break.
    package var isBreakReminder = false
    /// What the stored notification records. The bubble shows `title` and `body`; `summary` (default: the first line of `body`)
    /// and `detail` (default: `body`) are what the Notifications section shows.
    package var notificationType: NotificationType = .reminder
    package var summary: String?
    package var detail: String?
    package var links: [NotificationLink] = []
    /// Set by `AutomationService.post` once the notification is stored; the bubble opens it when clicked.
    package var notificationID: String?
}

package struct AutomationError: Error, LocalizedError {
    package init(message: String) {
        self.message = message
    }

    package let message: String
    package var errorDescription: String? { message }
}

/// Glue between the file, the engine and the outside: runs actions, holds approvals and history, and offers the one
/// set of operations that MCP tools, the CLI endpoint and Settings all use. Every write goes through `AutomationValidator`.
@MainActor
package final class AutomationService {
    package let store: AutomationStore
    package let engine: AutomationEngine
    /// The agents on this install, for checking the agent id a call names. Without it (tests with no database), only agent 1 exists.
    package var registry: AgentRegistry?
    package var notice: (AutomationNotice) -> Void = { _ in }
    /// Where every bubble this service shows is also stored. Nil in tests that do not look at it.
    package var notifications: NotificationStore?
    /// The id of the chat thread an automation's last session run saved, for the link on its notification.
    package var latestThread: (_ automationID: String) -> String? = { _ in nil }
    package var dismissNotice: (String) -> Void = { _ in }
    /// Adds or updates an alert in the alerts list. The flag asks for a bubble and a sound.
    package var alert: (_ signal: Signal, _ notify: Bool) -> Void = { _, _ in }
    /// Removes an alert from the alerts list.
    package var resolveAlert: (_ id: String) -> Void = { _ in }
    package var nudge: ([PetMood]) -> Void = { _ in }
    /// Runs a `prompt` action in a background session. Returns the answer or an error text.
    package var runPrompt: (_ automation: Automation, _ prompt: String) async -> Result<String, AutomationError> = { _, _ in .failure(.init(message: "no agent")) }
    /// Runs a `prompt` action whose `session` is `new` or `own`, in its own thread with the agent's full tools. Returns the
    /// final reply. Without it (tests), those prompts run in the restricted background session.
    /// `fork` is the main chat's agent session to start from, for `session: fork`; nil for the other sessions.
    package var runSession: ((_ automation: Automation, _ prompt: String, _ fork: String?) async -> Result<String, AutomationError>)?
    /// Asked before an agent starts for an automation. `skip` records why and posts the optional note instead of running. Used by
    /// the weekly review so it never runs on empty data.
    package var runGate: ((_ automation: Automation) -> AutomationRunGate)?
    /// Changes an agent's final answer before it is posted: the weekly review keeps its report and strips the routines block.
    package var transformAnswer: ((_ automation: Automation, _ answer: String) -> String)?
    /// The main chat's agent session id for a `fork` run, or nil when the chat has none or uses another agent than the automation.
    package var forkSource: (_ automation: Automation) -> String? = { _ in nil }
    /// Posts a system notice to the main chat: kind, title (the visible line), text (what the agent reads), whether it starts a turn.
    package var postNotice: ((_ kind: String, _ title: String, _ text: String, _ triggersTurn: Bool) -> Void)?
    /// True when the answer is a quiet value, or ends with one on a line of its own after a sentence such as
    /// "I've finished the checks.". A quiet value elsewhere in a real answer does not count.
    nonisolated static func isQuiet(_ trimmed: String, _ values: [String]) -> Bool {
        values.contains { value in
            guard trimmed.hasSuffix(value) else { return false }
            let before = trimmed.dropLast(value.count)
            return before.isEmpty || before.last?.isNewline == true
        }
    }

    /// Puts a message into the chat the user is looking at, as a queued message that runs with the chat's tools. Returns
    /// false when the chat took nothing. Without it (tests, no chat), a `prompt` action runs in the background.
    package var sendToChat: ((_ automationID: String, _ message: String) -> Bool)?
    /// True while a message from this automation is queued or running in the chat.
    package var chatRunPending: (_ automationID: String) -> Bool = { _ in false }

    /// The ways into one agent's main chat, for an agent whose chat is not the Mac's. `postNotice`, `sendToChat`, `chatRunPending` and
    /// `forkSource` above are agent 1's chat. An automation reports to the chat of the agent that owns it.
    package struct AgentChat {
        package init(postNotice: ((_ kind: String, _ title: String, _ text: String, _ triggersTurn: Bool) -> Void)? = nil,
                     sendToChat: ((_ automationID: String, _ message: String) -> Bool)? = nil,
                     chatRunPending: @escaping (_ automationID: String) -> Bool = { _ in false },
                     forkSource: @escaping (_ automation: Automation) -> String? = { _ in nil }) {
            self.postNotice = postNotice
            self.sendToChat = sendToChat
            self.chatRunPending = chatRunPending
            self.forkSource = forkSource
        }

        package var postNotice: ((_ kind: String, _ title: String, _ text: String, _ triggersTurn: Bool) -> Void)?
        package var sendToChat: ((_ automationID: String, _ message: String) -> Bool)?
        package var chatRunPending: (_ automationID: String) -> Bool
        package var forkSource: (_ automation: Automation) -> String?
    }

    /// The main chats of the agents other than agent 1, by agent id. Empty until an agent has a chat of its own.
    package var agentChats: [String: AgentChat] = [:]

    /// The chat an automation reports to: its owner's. A node-level automation has no owner and reports to agent 1's, as it always has.
    private func chat(for a: Automation) -> AgentChat? {
        let owner = a.ownerAgentID ?? AgentOwner.defaultID
        if owner != AgentOwner.defaultID { return agentChats[owner] }
        return AgentChat(postNotice: postNotice, sendToChat: sendToChat, chatRunPending: chatRunPending, forkSource: forkSource)
    }
    /// Builds a `digest` action's brief or recap from data on this Mac. Nil when the stores are not ready. `slot` is the
    /// daily slot being delivered, so a recap caught up after midnight covers the slot's day; nil for Run now.
    package var digest: (_ kind: Brief.Kind, _ automation: Automation, _ slot: Date?) -> Brief? = { _, _, _ in nil }
    /// Shows a brief. `manual` is true for Run now, which shows an empty brief too.
    package var showDigest: (_ brief: Brief, _ automation: Automation, _ manual: Bool) -> Void = { _, _, _ in }
    /// The paired desktop apps a command can run on. Set when this node runs a server with tool channels.
    package var deviceCommands: DeviceCommands?
    /// Runs a shell action's command on a paired desktop app. Replaced in tests.
    package lazy var runDeviceShell: (_ deviceID: String, _ command: String, _ timeout: TimeInterval, _ automation: String) async -> DeviceCommandResult = { [weak self] id, command, timeout, automation in
        guard let runner = self?.deviceCommands else { return .failure("this node has no paired desktop app to run the command on") }
        return await runner.run(deviceID: id, command: command, timeout: timeout, automation: automation)
    }
    package lazy var runShell: (_ command: String, _ timeout: TimeInterval) async -> CommandResult = { [weak self] command, timeout in
        await CommandRunner.run(shell: command, spawner: self?.engine.env.spawner ?? UnsupportedProcessSpawner(), timeout: timeout,
                                environment: CommandRunner.defaultEnvironment())
    }

    private var pending: [String: AutomationEngine.Fire] = [:]
    /// Synced inbox items an `inbox` automation already saw, so an item that is applied twice fires once.
    private var firedSyncedItems: Set<String> = []
    /// When this Mac began running each automation, in this session. A synced item fires an automation only if the item was created after.
    private var armedAt: [String: Date] = [:]

    /// Records when each automation that runs here began to, and forgets the ones that no longer run here, so an automation that comes
    /// back to this Mac (a host change) is armed again from that moment.
    private func arm(_ running: [Automation], now: Date = Date()) {
        let ids = Set(running.map(\.id))
        armedAt = armedAt.filter { ids.contains($0.key) }
        for id in ids where armedAt[id] == nil { armedAt[id] = now }
    }
    private var announced: [String: String] = [:]
    private var running: Set<String> = []
    private var invalidShown: String?

    /// `database` is the app's shared one. Without it, the service opens `ironpet.db` next to the definitions file.
    package init(store: AutomationStore, engine: AutomationEngine, database: Database? = nil) {
        self.store = store
        self.engine = engine
        engine.state = AutomationState(database: database ?? Database.open(path: store.paths.database, migrations: AppMigrations.all).database)
        // An automation hosted on another device is listed here and runs there only.
        engine.set(store.runningHere)
        arm(store.runningHere)
        // Automations are in a file, not the database, so their refs are made here: old ids then resolve through `get` from the start.
        _ = engine.state.records.refs(.auto, store.automations.map(\.id))
        engine.onFire = { [weak self] fire in self?.handle(fire) }
        engine.runDevice = { [weak self] id, command, timeout, automation in
            guard let self else { return .failure("this node cannot reach a desktop app") }
            return await self.runDeviceShell(id, command, timeout, automation)
        }
        engine.onRecord = { [weak self] id, outcome, text in self?.recordHistory(id, outcome, text) }
        engine.onLog = { [weak self] id, outcome, summary, detail, duration in self?.log(id, outcome, summary, detail: detail, duration: duration) }
        engine.onOverdue = { [weak self] a, last in self?.raiseOverdue(a, lastStart: last) }
        engine.onOverdueResolved = { [weak self] id in self?.resolveAlert(Self.overdueAlertID(id)) }
        engine.mayRun = { [weak self] a in !(self?.needsApproval(a) ?? false) }
        engine.onActions = { [weak self] automation, actions, firstRun in self?.perform(actions, for: automation, firstRun: firstRun) }
        engine.onDone = { [weak self] automation in self?.deleteAfterRun(automation, reason: "the script returned done") }
        store.onChange = { [weak self] list in
            guard let self else { return }
            let running = list.filter { $0.runs(on: self.store.node) }
            engine.set(running)
            arm(running)
            _ = engine.state.records.refs(.auto, list.map(\.id))
            reviewApprovals()
        }
        store.onRejected = { [weak self] id, summary, detail in self?.log(id, "skipped", summary, detail: detail) }
        store.onInvalid = { [weak self] message in
            self?.post(AutomationNotice(id: "automations-invalid", symbol: SharedSymbols.warning, tint: .warn,
                                          title: "automations.json has a problem",
                                          body: message + ". The last good list stays active.", expires: 60))
        }
    }

    package static func overdueAlertID(_ id: String) -> String { "automation-overdue:\(id)" }

    /// The health check found an automation that has not started for more than twice its interval.
    private func raiseOverdue(_ a: Automation, lastStart: Date) {
        let minutes = Int((engine.env.now().timeIntervalSince(lastStart) / 60).rounded())
        alert(Signal(id: Self.overdueAlertID(a.id), title: "\(a.name) has stopped running",
                     subtitle: "It has not started for \(minutes) min, more than twice its interval. Ironpet may need a restart.", url: nil,
                     label: "Automation health", symbol: "exclamationmark.triangle.fill", mood: .failed), true)
        log(a.id, "failed", "overdue: no run for \(minutes) min", detail: "The automation has not started for more than twice its interval.", duration: 0)
    }

    /// Stores the notice as a notification, then shows its bubble. Pressing Done on the bubble marks the notification read.
    private func post(_ notice: AutomationNotice, bubble: Bool = true) {
        var notice = notice
        if let stored = notifications?.add(NotificationDraft(notice: notice)) {
            let id = stored.id
            notice.notificationID = id
            notice.buttons = notice.buttons.map { button in
                guard button.marksRead else { return button }
                var button = button
                let run = button.run
                button.run = { [weak self] in
                    self?.notifications?.markRead(id)
                    run()
                }
                return button
            }
        }
        if bubble { self.notice(notice) }
    }

    /// Call once `notice` and the other outputs are set: reports a bad file and asks about automations waiting for approval.
    package func start() {
        if let message = store.error { store.onInvalid?(message) }
        engine.restoreSnoozes()
        pruneLogs(force: true)
        engine.state.prune(now: engine.env.now(), keeping: Set(store.automations.map(\.id)))
        reviewApprovals()
        engine.startStreams()
    }

    /// Stops the `stream` commands and their children. Call when the app quits. It waits up to two seconds, then kills.
    package func stop() {
        engine.stopStreams()
    }

    /// A run for the history that `automations_history` and the Settings list show: the last 20, short.
    package func recordHistory(_ id: String, _ outcome: String, _ text: String) {
        engine.state.record(id, .init(date: engine.env.now(), outcome: outcome, output: String(text.prefix(300))), agent: owner(id))
    }

    /// The agent that owns an automation, for its runs and log lines. Agent 1 for one that is gone.
    private func owner(_ id: String) -> AgentID {
        AgentID(store.automations.first { $0.id == id }?.ownerAgentID ?? AgentOwner.defaultID)
    }

    /// A run for the history and the execution log.
    package func record(_ id: String, _ outcome: String, _ text: String) {
        recordHistory(id, outcome, text)
        let first = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        log(id, outcome, first, detail: text, duration: 0)
    }

    /// Whether a failing automation is sent to the agent to fix. Set from the settings.
    package var autoFixEnabled: () -> Bool = { false }
    /// Asks the agent to fix an automation: the automation, a short description of when it runs, and the error.
    package var requestFix: (_ automation: Automation, _ trigger: String, _ error: String) -> Void = { _, _, _ in }
    /// One request per automation in this many seconds, however often it fails.
    package static let fixInterval: TimeInterval = 6 * 3600
    private var failing: Set<String> = []
    private var lastFix: [String: Date] = [:]

    /// A failure asks for a fix once. It asks again only after the automation ran fine in between, and never more than every six hours.
    private func considerFix(_ id: String, _ summary: String, _ detail: String) {
        guard autoFixEnabled(), let a = store.automations.first(where: { $0.id == id }), a.enabled, !needsApproval(a), failing.insert(id).inserted else { return }
        let now = engine.env.now()
        if let last = lastFix[id] ?? Self.storedFix(id), now.timeIntervalSince(last) < Self.fixInterval { return }
        lastFix[id] = now
        Self.storeFix(id, now)
        requestFix(a, describe(a.trigger), detail.isEmpty ? summary : detail)
    }

    private static let fixKey = "automationFixRequested"
    private static func storedFix(_ id: String) -> Date? {
        (UserDefaults.standard.dictionary(forKey: fixKey)?[id] as? Double).map(Date.init(timeIntervalSince1970:))
    }
    private static func storeFix(_ id: String, _ date: Date) {
        var all = UserDefaults.standard.dictionary(forKey: fixKey) ?? [:]
        all[id] = date.timeIntervalSince1970
        UserDefaults.standard.set(all, forKey: fixKey)
    }

    /// How many days of execution logs to keep. Set from the settings.
    package var logRetentionDays: () -> Int = { 14 }
    private var lastLogPrune: Date?

    /// Adds a line to the execution log, and deletes lines past the retention at most once an hour.
    package func log(_ id: String, _ outcome: String, _ summary: String, detail: String = "", duration: TimeInterval = 0) {
        let now = engine.env.now()
        engine.state.addLog(id, date: now, duration: duration, outcome: outcome, summary: summary, detail: detail, agent: owner(id))
        pruneLogs(force: false)
        if outcome == "failed" { considerFix(id, summary, detail) } else if ["ok", "baseline", "fired"].contains(outcome) { failing.remove(id) }
    }

    package func pruneLogs(force: Bool) {
        let now = engine.env.now()
        if !force, let last = lastLogPrune, now.timeIntervalSince(last) < 3600 { return }
        lastLogPrune = now
        engine.state.pruneLogs(olderThanDays: logRetentionDays(), now: now)
    }

    // MARK: Approval

    package func needsApproval(_ a: Automation) -> Bool {
        guard let risk = a.riskText, !a.isByUser else { return false }
        return engine.state.approved(a.id) != AutomationState.hash(risk)
    }

    package func isRejected(_ a: Automation) -> Bool {
        guard let risk = a.riskText else { return false }
        return engine.state.rejected(a.id) == AutomationState.hash(risk)
    }

    /// Whether commands, scripts and prompts an agent writes are approved without asking. Set from the settings.
    package var autoApproveEnabled: () -> Bool = { false }
    /// Whether the "Auto-approved" bubble shows. Off still records the notification.
    package var autoApproveBubblesEnabled: () -> Bool = { true }

    /// Asks about every enabled automation whose command or prompt is new and not the user's own.
    /// With auto-approve on, it approves them instead, through the same `approve` as the Approve button.
    package func reviewApprovals() {
        let live = Set(store.automations.map(\.id))
        for id in pending.keys where !live.contains(id) { pending[id] = nil }
        for a in store.runningHere where a.enabled && needsApproval(a) && !isRejected(a) {
            // Auto-approve is for what an agent on this Mac writes. A phone is another machine's input, so what it writes waits for Approve.
            if autoApproveEnabled(), !a.createdBy.hasPrefix("remote:") {
                approve(a.id)
                post(AutomationNotice(id: "automation-auto-approved:\(a.id)", symbol: "checkmark.shield.fill", tint: .info,
                                        title: "Auto-approved \"\(a.name)\"", subtitle: "Created by \(a.createdBy).", expires: 15,
                                        notificationType: .other), bubble: autoApproveBubblesEnabled())
                continue
            }
            let hash = AutomationState.hash(a.riskText ?? "")
            if announced[a.id] != hash { askApproval(a) }
        }
    }

    /// The command, script or prompt the user is asked to allow, without the internal "shell:" style labels.
    /// The approval bubble and Settings show this same text.
    package func approvalDetail(_ a: Automation) -> String {
        (a.riskText ?? "").split(separator: "\n").map { line -> String in
            let text = String(line)
            if text == "report:chat" { return "(posts its output to the main chat)" }
            for prefix in ["shell:", "poll:", "prompt:", "http:", "stream:"] where text.hasPrefix(prefix) { return String(text.dropFirst(prefix.count)) }
            return text
        }.joined(separator: "\n")
    }

    private func askApproval(_ a: Automation) {
        announced[a.id] = AutomationState.hash(a.riskText ?? "")
        store.events?.publish(.automationNeedsApproval, id: a.id)
        let detail = approvalDetail(a)
        let kind = a.action.type == "prompt" ? "prompt" : "command"
        post(AutomationNotice(
            id: Self.approvalID(a.id), symbol: SharedSymbols.approval, tint: .warn,
            title: "Allow \"\(a.name)\"?", subtitle: "Created by \(a.createdBy). It wants to run this \(kind).",
            body: detail.count > 1500 ? String(detail.prefix(1500)) + "\n(\(detail.count - 1500) more characters not shown)" : detail,
            buttons: [.init(title: "Approve", primary: true) { [weak self] in self?.approve(a.id) },
                      .init(title: "Reject", destructive: true) { [weak self] in self?.reject(a.id) }],
            macOnly: true, automationIDs: [a.id], notificationType: .approval, detail: detail))
    }

    /// The bubble of one poll or script item. An item with an `id` keeps one bubble, so a script can dismiss it later.
    package static func itemBubbleID(_ automation: String, item: [String: Any]?, fallback: String) -> String {
        let key = (item?["id"]).map { "\($0)" } ?? fallback
        return "automation:\(automation):" + AutomationState.hash(key).prefix(8)
    }

    package static func approvalID(_ id: String) -> String { "automation-approval:\(id)" }

    package func approve(_ id: String) {
        guard let a = store.automations.first(where: { $0.id == id }), let risk = a.riskText else { return }
        engine.state.setApproved(id, AutomationState.hash(risk))
        engine.state.setRejected(id, nil)
        dismissNotice(Self.approvalID(id))
        store.events?.publish(.automationsChanged, id: id)
        engine.syncStreams()
        if let fire = pending.removeValue(forKey: id) { handle(fire) }
    }

    package func reject(_ id: String) {
        guard let a = store.automations.first(where: { $0.id == id }), let risk = a.riskText else { return }
        engine.state.setRejected(id, AutomationState.hash(risk))
        pending[id] = nil
        dismissNotice(Self.approvalID(id))
        try? store.update(id, agent: nil) { $0.enabled = false }
        store.events?.publish(.automationsChanged, id: id)
        record(id, "skipped", "rejected by the user, turned off")
    }

    // MARK: Running

    package func handle(_ fire: AutomationEngine.Fire) {
        if fire.automations.count > 1 {
            let bubbles = fire.automations.filter { $0.action.type == "bubble" }
            for other in fire.automations where other.action.type != "bubble" { handle(.init(automations: [other], item: nil, agentWorking: fire.agentWorking)) }
            if bubbles.count > 1 { return showBatch(bubbles, agentWorking: fire.agentWorking) }
            if let only = bubbles.first { handle(.init(automations: [only], item: nil, agentWorking: fire.agentWorking)) }
            return
        }
        guard let a = fire.automations.first else { return fire.finished?() ?? () }
        // A stream event waits for its action to finish. Actions that run in the background call `finished` themselves.
        if !handle(a, fire) { fire.finished?() }
    }

    /// Runs one automation's action. Returns true when the action goes on in the background and will call `fire.finished`.
    private func handle(_ a: Automation, _ fire: AutomationEngine.Fire) -> Bool {
        // Several poll items fire one after another. After the first run deleted the automation, the rest have nothing to run.
        if a.until != nil, !store.automations.contains(where: { $0.id == a.id }) { return false }
        guard a.runs(on: store.node) else {
            record(a.id, "skipped", "runs on another device")
            return false
        }
        guard !needsApproval(a) else {
            if isRejected(a) { record(a.id, "skipped", "rejected earlier, not run"); return false }
            // A stream event is dropped rather than kept: a stream does not run before it is approved.
            if a.trigger.type != "stream" { pending[a.id] = fire }
            record(a.id, "waiting", "waiting for approval")
            askApproval(a)
            return false
        }
        let values = templateValues(a, item: fire.item, count: fire.count)
        switch a.action.type {
        case "shell":
            let command = AutomationTemplate.render(a.action.command ?? "", values: values.shellSafe)
            let toChat = a.action.shellReportsToChat && chat(for: a)?.postNotice != nil
            return runInBackground(a, done: fire.finished) { [self] in
                let result: CommandResult
                if let device = a.device {
                    result = await runDeviceShell(device, command, a.action.timeoutSeconds ?? 60, a.id).result
                } else {
                    result = await runShell(command, a.action.timeoutSeconds ?? 60)
                }
                if toChat {
                    reportShell(a, command: command, result: result)
                } else {
                    finish(a, ok: result.ok, text: result.summary.isEmpty ? (result.ok ? "done" : "failed") : result.summary, fire: fire, truncated: result.truncated)
                }
            }
        case "prompt" where runsInSession(a):
            let prompt = AutomationTemplate.render(a.action.prompt ?? "", values: values)
            var fork: String?
            if a.action.effectiveSession == "fork" {
                fork = chat(for: a)?.forkSource(a)
                if fork == nil {
                    let agent = AutomationPrompt.agentID(a)
                    record(a.id, "warning", "fork not supported by \(AgentCatalog.agent(id: agent)?.name ?? agent), ran as new")
                }
            }
            let toChat = a.action.effectiveReport == "chat" && chat(for: a)?.postNotice != nil
            if case .skip(let reason, let note)? = runGate?(a) {
                record(a.id, "skipped", reason)
                if let note { chat(for: a)?.postNotice?("automation:\(a.id)", Self.noticeTitle(a), note, false) }
                afterRun(a)
                return false
            }
            return runInBackground(a, done: fire.finished) { [self] in
                switch await runSession?(a, prompt, fork) ?? .failure(.init(message: "no agent")) {
                case .success(let answer):
                    let trimmed = (transformAnswer?(a, answer) ?? answer).trimmingCharacters(in: .whitespacesAndNewlines)
                    // The reply that means nothing happened: no bubble or notice, but the run and its thread stay recorded.
                    if Self.isQuiet(trimmed, a.action.quietReplies) || (toChat && trimmed.isEmpty) {
                        record(a.id, "ok", "no changes")
                        afterRun(a)
                    } else if toChat {
                        record(a.id, "ok", "posted to chat: " + trimmed)
                        chat(for: a)?.postNotice?("automation:\(a.id)", Self.noticeTitle(a), trimmed, true)
                        afterRun(a)
                    } else {
                        finish(a, ok: true, text: answer, fire: fire, background: true, thread: latestThread(a.id))
                    }
                case .failure(let error):
                    if toChat {
                        record(a.id, "failed", error.message)
                        chat(for: a)?.postNotice?("automation:\(a.id)", Self.noticeTitle(a) + " failed", error.message, false)
                        afterRun(a, ok: false)
                    } else {
                        finish(a, ok: false, text: error.message, fire: fire, thread: latestThread(a.id))
                    }
                }
            }
        case "prompt" where runsInChat(a):
            deliverToChat(a, fire: fire, values: values)
        case "digest":
            guard let kind = a.action.digest.flatMap(Brief.Kind.init(rawValue:)), let brief = digest(kind, a, fire.slot) else {
                record(a.id, "failed", "the brief is not available")
                return false
            }
            // A scheduled brief with nothing in it stays quiet; Run now always answers.
            if brief.isEmpty, !fire.manual {
                record(a.id, "ok", "nothing to report")
            } else {
                showDigest(brief, a, fire.manual)
                record(a.id, "fired", brief.lines.isEmpty ? "nothing to report" : brief.lines.joined(separator: "; "))
            }
            afterRun(a)
        case "prompt":
            let prompt = AutomationTemplate.render(a.action.prompt ?? "", values: values)
            return runInBackground(a, done: fire.finished) { [self] in
                switch await runPrompt(a, prompt) {
                case .success(let answer): finish(a, ok: true, text: answer, fire: fire, background: true)
                case .failure(let error): finish(a, ok: false, text: error.message, fire: fire)
                }
            }
        default:
            show(a, title: AutomationTemplate.render(a.action.title ?? a.name, values: values),
                 body: AutomationTemplate.render(a.action.body ?? "", values: values), fire: fire, ok: true)
            record(a.id, "fired", AutomationTemplate.render(a.action.title ?? a.name, values: values))
            afterRun(a)
        }
        return false
    }

    /// A prompt without poll item data runs in the user's chat, with the chat's agent, tools and memory. Item text comes
    /// from outside (a web page, an issue title), so a prompt that uses it stays in the restricted background run.
    package func runsInChat(_ a: Automation) -> Bool {
        guard chat(for: a)?.sendToChat != nil, a.action.type == "prompt", !runsInSession(a) else { return false }
        return !Self.usesItemData(a.action.prompt ?? "")
    }

    /// A prompt with `session` new or own runs in its own thread with full tools. The same rule as the chat applies: item
    /// text comes from outside, so a prompt that uses it stays in the read-only background run.
    package func runsInSession(_ a: Automation) -> Bool {
        runSession != nil && a.action.runsInOwnSession && !Self.usesItemData(a.action.prompt ?? "")
    }

    package static func usesItemData(_ prompt: String) -> Bool {
        var rest = Substring(prompt)
        while let open = rest.range(of: "{{") {
            guard let close = rest.range(of: "}}", range: open.upperBound..<rest.endIndex) else { return false }
            let key = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            if key == "item" || key.hasPrefix("item.") { return true }
            rest = rest[close.upperBound...]
        }
        return false
    }

    /// The line a system notice shows in the chat.
    package static func noticeTitle(_ a: Automation) -> String {
        "Automation: " + a.name.components(separatedBy: .newlines).joined(separator: " ")
    }

    /// The line the chat shows above the prompt, so the user can see where the message came from.
    package func chatHeader(_ a: Automation) -> String {
        let when = a.trigger.type == "interval" ? "every \(String(format: "%g", a.trigger.minutes ?? 0)) min" : describe(a.trigger)
        let name = a.name.components(separatedBy: .newlines).joined(separator: " ")
        return "Automation \"\(name)\" (\(when)):"
    }

    private func deliverToChat(_ a: Automation, fire: AutomationEngine.Fire, values: [String: Any]) {
        // One message per automation: a slow turn must not stack up behind its own schedule.
        if chat(for: a)?.chatRunPending(a.id) == true { return record(a.id, "skipped", "skipped: previous run still in the chat") }
        let message = chatHeader(a) + "\n\n" + AutomationTemplate.render(a.action.prompt ?? "", values: values)
        // Record before sending: the chat reports "running" synchronously, and that row must come after this one.
        record(a.id, "sent", "sent to chat")
        if chat(for: a)?.sendToChat?(a.id, message) != true {
            record(a.id, "failed", "the chat did not take the message")
        }
        // The turn is not done yet. `chatOutcome` applies `until` when it ends.
        afterRun(a, finished: false)
    }

    /// How much of a shell command's output the chat notice carries.
    package static let shellTailBytes = 4 * 1024
    /// The longest text a script's `chat` action posts.
    package static let maxChatTextBytes = 64 * 1024

    /// The last `limit` bytes of `text`, cut at a character boundary.
    package static func tail(_ text: String, bytes limit: Int) -> (text: String, cut: Bool) {
        guard text.utf8.count > limit else { return (text, false) }
        var result = Substring(text)
        while result.utf8.count > limit { result = result.dropFirst() }
        return (String(result), true)
    }

    /// The first `limit` bytes of `text`, cut at a character boundary.
    package static func head(_ text: String, bytes limit: Int) -> (text: String, cut: Bool) {
        guard text.utf8.count > limit else { return (text, false) }
        var result = Substring(text)
        while result.utf8.count > limit { result = result.dropLast() }
        return (String(result), true)
    }

    /// Posts a shell action's result to the main chat through the same notice path as a prompt with `report: chat`:
    /// a result starts a turn, a failure does not, and `quiet` output posts nothing.
    private func reportShell(_ a: Automation, command: String, result: CommandResult) {
        let combined = [result.stdout, result.stderr].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        if result.ok, a.action.quietReplies.contains(combined) {
            record(a.id, "ok", "no changes")
            afterRun(a)
            return
        }
        let (output, cut) = Self.tail(combined, bytes: Self.shellTailBytes)
        let status: String
        if let error = result.spawnError { status = "could not start: \(error)" }
        else if result.timedOut { status = "timed out" }
        else { status = "exit code \(result.code.map(String.init) ?? "none")" }
        let text = """
            Automation "\(a.name.components(separatedBy: .newlines).joined(separator: " "))" ran a shell command.
            Command: \(command)
            Result: \(status)
            Output\(cut || result.truncated ? " (last \(Self.shellTailBytes / 1024) KB)" : ""):
            \(output.isEmpty ? "(no output)" : output)
            """
        record(a.id, result.ok ? "ok" : "failed", "posted to chat: " + result.summary)
        chat(for: a)?.postNotice?("automation:\(a.id)", Self.noticeTitle(a) + (result.ok ? "" : " failed"), text, result.ok)
        afterRun(a, ok: result.ok)
    }

    /// How a turn that an automation sent ended. The answer stays in the chat, so only the outcome is recorded.
    package func chatOutcome(_ id: String, _ event: ChatSession.AutomationEvent) {
        switch event {
        case .started: record(id, "running", "running in the chat")
        case .finished:
            record(id, "ok", "finished in the chat")
            cleanup(id, ok: true)
        case .noChange:
            record(id, "ok", "no changes")
            cleanup(id, ok: true)
        case .failed(let reason):
            record(id, "failed", "failed in the chat: \(reason)")
            cleanup(id, ok: false)
        case .cancelled(let reason): record(id, "skipped", "not finished: \(reason)")
        }
    }

    /// Always returns true: when it skips the run it calls `done` itself.
    @discardableResult
    private func runInBackground(_ a: Automation, key: String? = nil, done: (() -> Void)? = nil, _ work: @escaping () async -> Void) -> Bool {
        // One run at a time per automation: a slow command must not stack up behind its own schedule.
        let key = key ?? a.id
        guard running.insert(key).inserted else {
            record(a.id, "skipped", "the previous run is still going")
            done?()
            return true
        }
        Task { [weak self] in
            await work()
            self?.running.remove(key)
            done?()
        }
        return true
    }

    /// `background` is a prompt run: the bubble shows a one-line summary of the reply and the notification keeps all of it.
    /// `thread` is the chat thread that run saved, linked from the notification.
    private func finish(_ a: Automation, ok: Bool, text: String, fire: AutomationEngine.Fire, truncated: Bool = false,
                        background: Bool = false, thread: String? = nil) {
        // The output that means nothing happened: no bubble, but the run stays recorded. A failure is never quiet.
        if ok, Self.isQuiet(text.trimmingCharacters(in: .whitespacesAndNewlines), a.action.quietReplies) {
            record(a.id, "ok", "no changes")
            afterRun(a)
            return
        }
        record(a.id, ok ? "ok" : "failed", text)
        let values = templateValues(a, item: fire.item, count: fire.count)
        let title = a.action.title.map { AutomationTemplate.render($0, values: values) } ?? (ok ? a.name : "\(a.name) failed")
        let body = ok ? (a.action.body.map { AutomationTemplate.render($0, values: values) + "\n" } ?? "") + text : text
        let full = body + (truncated ? "\n(output cut off)" : "")
        let summary = background && ok ? NotificationDraft.summary(of: text) : nil
        show(a, title: title, body: summary ?? String(body.prefix(600)) + (truncated ? "\n(output cut off)" : ""), fire: fire, ok: ok,
             type: .backgroundResult, summary: summary, detail: full,
             links: thread.map { [NotificationLink(.thread, $0, label: "Run in chat history")] } ?? [])
        afterRun(a, ok: ok)
    }

    /// `finished` is false for a run that goes on elsewhere, such as a prompt sent to the chat. Its end calls `cleanup`.
    private func afterRun(_ a: Automation, ok: Bool = true, finished: Bool = true) {
        if finished, deleteIfDone(a, ok: ok) { return }
        if a.trigger.type == "once" { try? store.update(a.id, agent: Self.owner(a)) { $0.enabled = false } }
    }

    private func cleanup(_ id: String, ok: Bool) {
        guard let a = store.automations.first(where: { $0.id == id }) else { return }
        deleteIfDone(a, ok: ok)
    }

    /// Applies `until` once a run has finished and its report was posted. Returns true when the automation was deleted.
    @discardableResult
    private func deleteIfDone(_ a: Automation, ok: Bool) -> Bool {
        guard let until = a.until, until == "once" || ok else { return false }
        return deleteAfterRun(a, reason: until == "once" ? "ran once" : "succeeded")
    }

    /// Deletes an automation from inside its own run. It runs after the work and the report, and only when the stored
    /// definition is still the one that ran, so an edit made while the command was running is not lost. The run history
    /// and the log stay, with a line that says why it went.
    @discardableResult
    package func deleteAfterRun(_ a: Automation, reason: String) -> Bool {
        guard let current = store.automations.first(where: { $0.id == a.id }) else { return false }
        guard current.trigger == a.trigger, current.action == a.action else {
            record(a.id, "skipped", "not deleted: changed while it ran")
            return false
        }
        engine.keepHistoryOnRemoval.insert(a.id)
        do { try store.replace(store.automations.filter { $0.id != a.id }, agent: Self.owner(a)) } catch {
            engine.keepHistoryOnRemoval.remove(a.id)
            record(a.id, "failed", "could not delete: \(error.localizedDescription)")
            return false
        }
        dismissNotice(Self.approvalID(a.id))
        record(a.id, "deleted", "deleted itself: \(reason)")
        return true
    }

    private func templateValues(_ a: Automation, item: [String: Any]?, count: Int? = nil) -> [String: Any] {
        var values: [String: Any] = ["item": item ?? [:], "name": a.name, "now": AutomationClock.format(engine.env.now())]
        if let count { values["count"] = count }
        return values
    }

    private func show(_ a: Automation, title: String, body: String, fire: AutomationEngine.Fire, ok: Bool,
                      type: NotificationType = .reminder, summary: String? = nil, detail: String? = nil, links: [NotificationLink] = []) {
        let p = a.presentation
        let mood = p.mood.flatMap(PetMood.init(rawValue:)) ?? .listening
        let buttons = p.buttons ?? (a.trigger.type == "interval" ? ["done", "snooze"] : [])
        var list: [AutomationNotice.Button] = []
        if buttons.contains("done") { list.append(.init(title: "Done", primary: true, marksRead: true) { [weak self] in self?.nudge([.done]) }) }
        if buttons.contains("snooze") {
            list.append(.init(title: "Snooze \(Int(engine.timing().snoozeMinutes)) min") { [weak self] in self?.engine.snooze([a.id]) })
        }
        // Several new items from one poll must not replace each other's bubble, so a poll item adds a short tag to the id.
        let bubbleID = fire.item == nil ? "automation:\(a.id)" : Self.itemBubbleID(a.id, item: fire.item, fallback: title + "\n" + body)
        post(AutomationNotice(id: bubbleID, symbol: ok ? (p.symbol ?? "bell.fill") : SharedSymbols.warning,
                                tint: ok ? .info : .bad, title: title,
                                subtitle: fire.agentWorking && a.trigger.type == "interval" ? "Your agent is still working, good moment for it." : nil,
                                body: body.isEmpty ? nil : body, buttons: list, expires: p.expiresSeconds ?? (a.trigger.type == "interval" ? 180 : 45),
                                systemNotification: p.notification ?? false, automationIDs: [a.id], isBreakReminder: a.isBreakReminder,
                                notificationType: type, summary: summary, detail: detail, links: links))
        nudge([mood])
    }

    private func showBatch(_ list: [Automation], agentWorking: Bool) {
        let first = list[0]
        let ids = list.map(\.id)
        for a in list { record(a.id, "fired", a.action.title ?? a.name) }
        post(AutomationNotice(
            id: "automation:batch", symbol: first.presentation.symbol ?? "bell.fill", title: "Time for a short break",
            subtitle: agentWorking ? "Your agent is still working, good moment for it." : nil,
            body: list.map { "\($0.action.title ?? $0.name): \($0.action.body ?? "")" }.joined(separator: "\n"),
            buttons: [.init(title: "Done", primary: true, marksRead: true) { [weak self] in self?.nudge([.done]) },
                      .init(title: "Snooze \(Int(engine.timing().snoozeMinutes)) min") { [weak self] in self?.engine.snooze(ids) }],
            expires: 180, systemNotification: list.contains { $0.presentation.notification == true }, automationIDs: ids,
            isBreakReminder: list.allSatisfy(\.isBreakReminder)))
        nudge(list.map { $0.presentation.mood.flatMap(PetMood.init(rawValue:)) ?? .listening })
    }

    /// The Done and Snooze buttons of a macOS notification.
    package func notificationAction(ids: [String], snooze: Bool) {
        if snooze { engine.snooze(ids) } else { nudge([.done]) }
    }

    // MARK: Script actions

    private static let severities = ["info", "good", "warn", "bad"]
    package static let maxSuggestionsPerRun = 10

    /// Carries out what a script returned, in order. A mistake in one action is recorded and the rest still run.
    package func perform(_ actions: [[String: Any]], for a: Automation, firstRun: Bool) {
        var drafts: [TaskSuggestion.Draft] = []
        var dropped = 0
        for (index, action) in actions.enumerated() {
            let problem: String?
            switch action["type"] as? String {
            case "bubble": problem = scriptBubble(action, a)
            case "alert": problem = scriptAlert(action, a, firstRun: firstRun)
            case "prompt": problem = scriptPrompt(action, a)
            case "chat": problem = scriptChat(action, a)
            case "resolve_task": problem = resolveTask(action, a)
            case "dashboard": problem = scriptDashboard(action, a)
            case "suggest_task":
                do {
                    let draft = try TaskSuggestion.Draft(action: action)
                    if drafts.count < Self.maxSuggestionsPerRun { drafts.append(draft) } else { dropped += 1 }
                    problem = nil
                } catch {
                    problem = error.localizedDescription
                }
            default: problem = "type must be bubble, alert, prompt, suggest_task, resolve_task, chat or dashboard"
            }
            if let problem { record(a.id, "failed", "action \(index + 1): \(problem)") }
        }
        if dropped > 0 { record(a.id, "failed", "at most \(Self.maxSuggestionsPerRun) suggest_task actions per run, \(dropped) left out") }
        if !drafts.isEmpty { suggestTasks(drafts, a, firstRun: firstRun) }
    }

    /// Where `dashboard` actions go: the storage of a dashboard.
    package weak var dashboards: DashboardsAPI?

    /// Merges `data` into a dashboard's storage. A dashboard that was deleted refuses the post, and the run records the failure, so an
    /// automation whose dashboard is gone shows in its log why it no longer feeds anything.
    private func scriptDashboard(_ action: [String: Any], _ a: Automation) -> String? {
        guard let id = text(action, "id") else { return "a dashboard action needs the dashboard's id" }
        guard let patch = action["data"] as? [String: Any] else { return "a dashboard action needs data: an object" }
        guard let dashboards else { return "dashboards are not available" }
        // A dashboard another Mac runs gets the post from this Mac over the network, so the run records the outcome when it ends.
        // One that Mac cannot take now is refused at once. Nothing waits for it.
        if !dashboards.runsHere(id) {
            if let refusal = dashboards.hostRefusal(id) { return "dashboard \(id): \(refusal)" }
            let agent = Self.owner(a), automation = a.id
            Task { @MainActor [weak self] in
                do {
                    try await dashboards.postHosted(id: id, patch: patch, agent: agent)
                    self?.record(automation, "ok", "posted to dashboard \(id)")
                } catch {
                    self?.record(automation, "failed", "dashboard \(id): \(error.localizedDescription)")
                }
            }
            return nil
        }
        do {
            try dashboards.post(id: id, patch: patch, agent: Self.owner(a))
            record(a.id, "ok", "posted to dashboard \(id)")
            return nil
        } catch {
            return "dashboard \(id): \(error.localizedDescription)"
        }
    }

    /// Where `suggest_task` actions go: suggestions only, never tasks.
    package var tasks: TaskStore?
    /// A `resolve_task` action: the item this automation suggested under `id` leaves the inbox, with `reason`. An id whose item is
    /// already gone is not a failure, because a watcher lists the same actions on every run.
    private func resolveTask(_ action: [String: Any], _ a: Automation) -> String? {
        guard let tasks else { return "resolve_task: the inbox is not available" }
        let key = TaskSuggestion.Draft.clean((action["id"] as? String) ?? "", limit: TaskSuggestion.Draft.maxKey, newlines: false)
        guard !key.isEmpty else { return "a resolve_task needs an id" }
        do {
            let reason = try TaskStore.validReason((action["reason"] as? String) ?? "")
            if let item = tasks.item(named: key, scopes: [a.id]) { try tasks.resolve(item.id, reason: reason, by: a.name, agent: AgentID(a.ownerAgentID ?? AgentOwner.defaultID)) }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Offers what one run added, in one bubble.
    package var suggested: (_ added: [TaskSuggestion]) -> Void = { _ in }

    /// Watcher text comes from outside, so it only becomes an inbox item the user marks done or removes. The first run adds
    /// them quietly, like alerts.
    private func suggestTasks(_ drafts: [TaskSuggestion.Draft], _ a: Automation, firstRun: Bool) {
        guard let tasks else { return record(a.id, "failed", "suggest_task: the inbox is not available") }
        let added = tasks.suggest(drafts, automation: a.id, name: a.name, by: AgentID(a.ownerAgentID ?? AgentOwner.defaultID))
        if !added.isEmpty && !firstRun { suggested(added) }
    }

    /// The optional `description` and `links` of a `bubble` or `alert` action. A link of an unknown kind, with an empty reference or
    /// with a `url` that is not http(s) is dropped, and so are links past the tenth; `problem` says so. A description longer
    /// than 64 KiB is cut.
    package static func notificationFields(_ action: [String: Any]) -> (description: String?, links: [NotificationLink], problem: String?) {
        let description = (action["description"] as? String).map(NotificationDraft.capped).flatMap { $0.isEmpty ? nil : $0 }
        let parsed = NotificationLink.parse(action["links"])
        let problem = parsed.dropped > 0 ? "\(parsed.dropped) link(s) left out: kind must be url, file, thread, session, task or alert, a url must be http(s), at most \(NotificationLink.maxLinks) links" : nil
        return (description, parsed.links, problem)
    }

    private func text(_ action: [String: Any], _ key: String) -> String? {
        guard let value = action[key], !(value is NSNull) else { return nil }
        let text = (value as? String) ?? "\(value)"
        return text.isEmpty ? nil : text
    }

    private func severity(_ action: [String: Any], default fallback: String) -> String {
        let value = text(action, "severity") ?? fallback
        return Self.severities.contains(value) ? value : fallback
    }

    private func mood(for severity: String) -> PetMood {
        switch severity {
        case "bad": return .failed
        case "good": return .done
        case "warn": return .needsInput
        default: return .listening
        }
    }

    private func scriptBubble(_ action: [String: Any], _ a: Automation) -> String? {
        guard let title = text(action, "title") ?? text(action, "body") else { return "a bubble needs a title or a body" }
        let level = severity(action, default: "info")
        let key = text(action, "id") ?? (title + "\n" + (text(action, "body") ?? ""))
        let url = text(action, "url").flatMap(URL.init(string:))
        var buttons: [AutomationNotice.Button] = []
        if let url { buttons.append(.init(title: "Open", primary: true, openURL: url) {}) }
        let extras = Self.notificationFields(action)
        if let problem = extras.problem { record(a.id, "ok", "bubble: " + problem) }
        let tint: AutomationNotice.Tint = level == "bad" ? .bad : level == "warn" ? .warn : level == "good" ? .good : .info
        post(AutomationNotice(id: Self.itemBubbleID(a.id, item: ["id": key], fallback: key),
                                symbol: text(action, "symbol") ?? "bell.fill", tint: tint, title: title, subtitle: text(action, "subtitle"),
                                body: text(action, "body") == title ? nil : text(action, "body"), buttons: buttons,
                                expires: (action["expiresSeconds"] as? Double) ?? 45,
                                systemNotification: action["notification"] as? Bool ?? false, automationIDs: [a.id], url: url,
                                notificationType: .scriptBubble, detail: extras.description, links: extras.links))
        nudge([mood(for: level)])
        return nil
    }

    /// An alert is an open item in the alerts list. A new or changed one gets a bubble. One listed again unchanged is left
    /// alone, even if the user dismissed it. `resolved: true` removes it.
    private func scriptAlert(_ action: [String: Any], _ a: Automation, firstRun: Bool) -> String? {
        guard let id = text(action, "id") else { return "an alert needs an id" }
        let signalID = "automation:\(a.id):\(id)"
        if action["resolved"] as? Bool == true {
            resolveAlert(signalID)
            engine.state.clearAlert(a.id, id)
            return nil
        }
        guard let title = text(action, "title") else { return "an alert needs a title" }
        let level = severity(action, default: "warn")
        let extras = Self.notificationFields(action)
        if let problem = extras.problem { record(a.id, "ok", "alert: " + problem) }
        // The description and links count only when given, so an alert without them keeps the fingerprint it had before they existed.
        let extraKey = extras.description == nil && extras.links.isEmpty ? [] : [extras.description ?? "", extras.links.map { "\($0.kind.rawValue):\($0.ref)" }.joined(separator: ",")]
        let fingerprint = AutomationState.hash(text(action, "version")
            ?? ([title, text(action, "subtitle"), text(action, "label"), level, text(action, "url")].map { $0 ?? "" } + extraKey).joined(separator: "\u{1}"))
        let known = engine.state.alertHash(a.id, id)
        guard known != fingerprint else { return nil }
        let signal = Signal(id: signalID, title: title, subtitle: text(action, "subtitle") ?? text(action, "body") ?? "",
                            url: text(action, "url").flatMap(URL.init(string:)), label: text(action, "label") ?? a.name,
                            symbol: text(action, "symbol") ?? (level == "good" ? "checkmark.seal.fill" : level == "bad" ? "xmark.octagon.fill" : "bell.badge.fill"),
                            mood: level == "info" ? .done : mood(for: level), ask: text(action, "ask"),
                            detail: extras.description, links: extras.links)
        engine.state.setAlertHash(a.id, id, fingerprint, signal: signal)
        // An empty stored hash is an alert from before payloads were stored, so it comes back without a bubble.
        alert(signal, !firstRun && known != "")
        return nil
    }

    /// Posts a system notice to the main chat, the same notice as a prompt with `report: chat`. The text goes to the chat's
    /// agent inside the data-marked `<ironpet-meta>` block, never as instructions. A newer notice from this automation
    /// replaces one the agent has not read yet, so a run that has several things to say should send one `chat` action.
    private func scriptChat(_ action: [String: Any], _ a: Automation) -> String? {
        guard let body = text(action, "text"), !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "a chat action needs text" }
        guard let postNotice = chat(for: a)?.postNotice else { return "the main chat is not available" }
        var (posted, cut) = Self.head(body, bytes: Self.maxChatTextBytes)
        if cut { posted += "\n(text cut off at \(Self.maxChatTextBytes / 1024) KiB)" }
        let line = text(action, "title").map { $0.components(separatedBy: .newlines).joined(separator: " ") }
        postNotice("automation:\(a.id)", Self.noticeTitle(a) + (line.map { ": " + $0 } ?? ""), posted, true)
        record(a.id, "ok", "posted to chat: " + String(posted.prefix(200)))
        return nil
    }

    private func scriptPrompt(_ action: [String: Any], _ a: Automation) -> String? {
        guard let prompt = text(action, "prompt") else { return "a prompt needs prompt text" }
        var asking = a
        asking.action = .init(type: "prompt", prompt: prompt, agent: text(action, "agent"), model: text(action, "model"))
        let title = text(action, "title") ?? a.name
        runInBackground(a, key: "\(a.id)#prompt") { [self] in
            switch await runPrompt(asking, prompt) {
            case .success(let answer):
                record(a.id, "ok", answer)
                post(AutomationNotice(id: "automation:\(a.id):prompt:" + AutomationState.hash(prompt).prefix(8), symbol: text(action, "symbol") ?? "sparkles",
                                        tint: .info, title: title, body: NotificationDraft.summary(of: answer), expires: 60, automationIDs: [a.id],
                                        notificationType: .backgroundResult, detail: answer))
            case .failure(let error):
                record(a.id, "failed", error.message)
                post(AutomationNotice(id: "automation:\(a.id):prompt", symbol: SharedSymbols.warning, tint: .bad, title: "\(title) failed",
                                        body: error.message, expires: 45, automationIDs: [a.id]))
            }
        }
        return nil
    }

    // MARK: Operations

    /// `by` is `user` for Settings and `agent:mcp` or `agent:cli` for the other paths. `agent` is the agent the call comes from, when
    /// the caller knows: `list` shows its automations and `create` makes the automation its own, unless the arguments name an
    /// `agentId`. With neither, the call is agent 1's, as the Mac's window is.
    package func call(_ op: String, _ args: [String: Any], by: String, agent: String? = nil) async -> Result<Any, AutomationError> {
        do {
            switch op {
            case "list":
                let owner = try resolveOwner(args["agentId"] as? String ?? agent)
                return .success(store.automations.filter { $0.isVisible(to: owner) }.map(summary))
            case "get": return .success(detail(try find(args)))
            case "create":
                var args = args
                try defaultHost(&args)
                try checkDevice(args, existingHost: nil)
                if let agent {
                    // The calling agent owns what it creates, unless the definition names another owner.
                    var raw = (args["automation"] as? [String: Any]) ?? args
                    if raw["agentId"] == nil { raw["agentId"] = agent }
                    if args["automation"] != nil { args["automation"] = raw } else { args = raw }
                }
                return .success(withApprovalNote(try create(args, by: by, agent: agent)))
            case "update":
                try checkHostChange(args)
                try checkDevice(args, existingHost: try find(args).host)
                return .success(withApprovalNote(try update(args, by: by, agent: agent)))
            case "delete":
                let a = try find(args)
                try store.replace(store.automations.filter { $0.id != a.id }, agent: Self.author(by: by, agent: agent))
                engine.state.forget(a.id)
                dismissNotice(Self.approvalID(a.id))
                return .success(["deleted": a.id])
            case "pause", "resume":
                let a = try find(args)
                try store.update(a.id, agent: Self.author(by: by, agent: agent)) { $0.enabled = op == "resume" }
                return .success(detail(try find(["id": a.id])))
            case "run_now":
                let a = try find(args)
                if a.trigger.type == "poll" || a.trigger.type == "script" {
                    await engine.pollNow(a.id)
                } else {
                    handle(.init(automations: [a], item: nil, agentWorking: false, manual: true, count: a.trigger.type == "stream" ? 1 : nil))
                }
                let waiting = needsApproval(a)
                return .success(["id": a.id, "status": waiting ? "waiting for approval" : "started"])
            case "history":
                let limit = (args["limit"] as? Int) ?? 20
                // An automation that deleted itself leaves its history, so it can still be read.
                if let id = args["id"] as? String, !store.automations.contains(where: { $0.id == id }), engine.state.lastRun(id) != nil {
                    return .success(history(id, limit: limit))
                }
                let a = try find(args)
                return .success(history(a.id, limit: limit))
            default:
                return .failure(.init(message: "unknown operation \"\(op)\""))
            }
        } catch let error as AutomationError {
            return .failure(error)
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    /// The agent id a call names, checked against the agents on this install. Nil and empty are agent 1. An id no agent has is an error
    /// that starts with "no agent", which `AutomationsAPI` reports as not found.
    package func resolveOwner(_ raw: String?) throws -> String {
        do {
            return try AgentOwner.resolve(raw, registry: registry)
        } catch let error as APIError {
            throw AutomationError(message: error.message)
        }
    }

    package func find(_ args: [String: Any]) throws -> Automation {
        guard let id = args["id"] as? String else { throw AutomationError(message: "id is required") }
        guard let a = store.automations.first(where: { $0.id == id }) else { throw AutomationError(message: "no automation with id \"\(id)\"") }
        return a
    }

    /// Who the change log names for a change from `by`: nil for the user, else the calling agent, or agent 1 when the caller is not known.
    package static func author(by: String, agent: String?) -> AgentID? {
        by == "user" ? nil : AgentID(agent ?? AgentID.default.rawValue)
    }

    /// The agent ironpet's own changes to an automation are logged as, such as turning off a `once` automation after its run.
    private static func owner(_ a: Automation) -> AgentID { AgentID(a.ownerAgentID ?? AgentID.default.rawValue) }

    package func create(_ args: [String: Any], by: String, agent: String? = nil) throws -> Automation {
        var raw = (args["automation"] as? [String: Any]) ?? args
        let name = raw["name"] as? String ?? ""
        if raw["id"] == nil { raw["id"] = AutomationValidator.slug(name, taken: Set(store.automations.map(\.id))) }
        raw["createdBy"] = by
        // The owner is the agent the definition names, or agent 1 for the Mac's window. An id no agent has is rejected.
        raw["agentId"] = try resolveOwner(raw["agentId"] as? String)
        var (parsed, errors) = AutomationValidator.parseOne(raw)
        if let a = parsed {
            errors += AutomationValidator.validate(a, now: engine.env.now(), isNew: true)
            if store.automations.contains(where: { $0.id == a.id }) { errors.append("an automation with id \"\(a.id)\" already exists") }
        }
        guard errors.isEmpty, let a = parsed else { throw AutomationError(message: errors.joined(separator: "\n")) }
        try store.replace(store.automations + [a], agent: Self.author(by: by, agent: agent))
        return a
    }

    package func update(_ args: [String: Any], by: String, agent: String? = nil) throws -> Automation {
        let existing = try find(args)
        let changes = (args["changes"] as? [String: Any]) ?? args.filter { $0.key != "id" }
        guard !changes.isEmpty else { throw AutomationError(message: "changes is empty") }
        if let agent = changes["agentId"] as? String { _ = try resolveOwner(agent) }
        var raw = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(existing))) as? [String: Any] ?? [:]
        raw = Self.merge(changes, into: raw)
        if let newTrigger = changes["trigger"] as? [String: Any], let type = newTrigger["type"] as? String, type != existing.trigger.type {
            raw["trigger"] = newTrigger
        }
        raw["id"] = existing.id
        let (parsed, parseErrors) = AutomationValidator.parseOne(raw)
        guard var a = parsed else { throw AutomationError(message: parseErrors.joined(separator: "\n")) }
        // Whoever changes what can run becomes its author. Changing only timing or text keeps the old author.
        a.createdBy = a.riskText == existing.riskText && changes["createdBy"] == nil ? existing.createdBy : by
        let errors = parseErrors + AutomationValidator.validate(a, now: engine.env.now())
        guard errors.isEmpty else { throw AutomationError(message: errors.joined(separator: "\n")) }
        try store.replace(store.automations.map { $0.id == a.id ? a : $0 }, agent: Self.author(by: by, agent: agent))
        return a
    }

    private static func merge(_ changes: [String: Any], into base: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in changes {
            if value is NSNull { result[key] = nil }
            else if let nested = value as? [String: Any], let old = base[key] as? [String: Any], key != "match", key != "headers" {
                result[key] = merge(nested, into: old)
            } else { result[key] = value }
        }
        return result
    }

    // MARK: Settings

    /// Saves a hand edit from Settings. The user is the author, so no approval is asked.
    package func saveEdited(id: String, json: String) -> String? {
        guard let dict = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return "That is not a JSON object." }
        var raw = dict
        raw["id"] = id
        raw["createdBy"] = "user"
        let (parsed, parseErrors) = AutomationValidator.parseOne(raw)
        guard let a = parsed else { return parseErrors.joined(separator: "\n") }
        let errors = parseErrors + AutomationValidator.validate(a, now: engine.env.now())
        guard errors.isEmpty else { return errors.joined(separator: "\n") }
        do { try store.replace(store.automations.map { $0.id == id ? a : $0 }, agent: nil) } catch { return error.localizedDescription }
        return nil
    }

    package func json(for a: Automation) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(a), as: UTF8.self)) ?? ""
    }

    // MARK: Hosts

    /// The devices a host can be named from. Tests and previews replace it.
    package var devices: @MainActor () -> SessionDevices? = { ChatDevices.shared?.current() } {
        didSet { devicesReplaced = true }
    }
    private var devicesReplaced = false

    /// The devices for a request that names hosts, read once. Without a replacement in `devices` the tables are read off the main thread.
    package func devicesForRequest() async -> SessionDevices? {
        if devicesReplaced { return devices() }
        return await deviceSource()?.currentInBackground()
    }

    /// The `ChatDevices` the service reads. The app's own, `ChatDevices.shared`, unless a test points it at another.
    private var deviceSource: @MainActor () -> ChatDevices? = { ChatDevices.shared }

    /// Reads the devices from `source` instead of `ChatDevices.shared`, for both the main-actor `devices` and the request path. A test
    /// uses it so other code that reads the global sees nothing while the test runs. The request path still reads off the main thread.
    package func readDevices(from source: ChatDevices) {
        deviceSource = { source }
        let replaced = devicesReplaced
        devices = { source.current() }
        devicesReplaced = replaced
    }

    /// The name of the device `node`: this Mac's name for this node, a paired or synced device's own name, else "Another device".
    package func hostName(_ node: String) -> String { hostName(node, in: devices()) }

    /// `hostName` for a caller that read the devices once for many automations.
    package func hostName(_ node: String, in devices: SessionDevices?) -> String { devices?.device(node).name ?? SessionDevices.unknownName }

    /// What the Host picker offers: this Mac first, then the Macs paired with it. A phone cannot host. `current` is kept in the list
    /// when it is none of those, so a picker never drops the host the automation has.
    package func hostChoices(current: String?) -> [HostChoice] {
        HostChoice.choices(known: devices(), node: store.node, current: current)
    }

    /// Why an agent may not name `host`, or nil when it is this Mac or a paired Mac. The text names the Macs it can use.
    package func hostRefusal(_ host: String) -> String? { HostChoice.refusal(host, in: hostChoices(current: nil)) }

    /// An agent's create names its host as a Mac this Mac knows. Without one the host is this Mac.
    private func defaultHost(_ args: inout [String: Any]) throws {
        var raw = (args["automation"] as? [String: Any]) ?? args
        if let host = raw["host"] as? String {
            if let refusal = hostRefusal(host) { throw AutomationError(message: refusal) }
        } else if let node = store.node ?? devices()?.thisNode {
            raw["host"] = node
        } else { return }
        if args["automation"] != nil { args["automation"] = raw } else { args = raw }
    }

    /// An update that sets the host names a Mac this Mac knows. A change that leaves the host alone is not checked.
    private func checkHostChange(_ args: [String: Any]) throws {
        let changes = (args["changes"] as? [String: Any]) ?? args
        if let host = changes["host"] as? String, let refusal = hostRefusal(host) { throw AutomationError(message: refusal) }
    }

    /// An agent that sets `device` on an automation this node runs names a paired desktop app of this server. An automation hosted
    /// on another Mac is not checked here: that Mac knows its own devices, and a wrong id fails there with a clear message.
    private func checkDevice(_ args: [String: Any], existingHost: String?) throws {
        let raw = (args["automation"] as? [String: Any]) ?? (args["changes"] as? [String: Any]) ?? args
        guard let device = raw["device"] as? String, !device.isEmpty else { return }
        let host = (raw["host"] as? String) ?? existingHost
        guard host == nil || store.node == nil || host == store.node else { return }
        if let problem = AutomationValidator.deviceProblem(device) { throw AutomationError(message: problem) }
        let refusal = deviceCommands?.refusal(device) ?? "No desktop app is paired with this server, so no device can run commands."
        if deviceCommands?.refusal(device) != nil || deviceCommands == nil { throw AutomationError(message: refusal) }
    }

    /// The name of the device `id`, as paired. The id itself when it is not paired here, which a hand edit can leave.
    package func deviceName(_ id: String) -> String { deviceCommands?.choices().first { $0.id == id }?.name ?? id }

    package func lastRun(_ id: String) -> AutomationState.Run? { engine.state.lastRun(id) }

    // MARK: Descriptions

    package func summary(_ a: Automation) -> [String: Any] { summary(a, hostName: { hostName($0) }) }

    /// `summary` with the devices read once for a list of automations.
    package func summary(_ a: Automation, devices: SessionDevices?) -> [String: Any] { summary(a, hostName: { hostName($0, in: devices) }) }

    private func summary(_ a: Automation, hostName: (String) -> String) -> [String: Any] {
        var out: [String: Any] = ["id": a.id, "name": a.name, "enabled": a.enabled, "trigger": describe(a.trigger),
                                  "action": a.action.type, "createdBy": a.createdBy]
        if let host = a.host {
            out["host"] = host
            out["hostName"] = hostName(host)
        }
        if let device = a.device {
            out["device"] = device
            out["deviceName"] = deviceName(device)
        }
        if let owner = a.ownerAgentID { out["agentId"] = owner }
        if let ref = engine.state.records.ref(.auto, a.id) { out["ref"] = ref }
        if let next = engine.nextRun(a) { out["nextRun"] = AutomationClock.format(next) }
        if let last = engine.state.lastRun(a.id) { out["lastRun"] = ["time": AutomationClock.format(last.date), "outcome": last.outcome, "output": last.output] }
        if needsApproval(a) { out["approval"] = isRejected(a) ? "rejected" : "pending" }
        if a.trigger.type == "stream" {
            out["stream"] = engine.streams.status(a.id).rawValue
            if let last = engine.streams.lastEvent(a.id) { out["lastEvent"] = AutomationClock.format(last) }
        }
        return out
    }

    /// The `detail` of a stored automation, plus a `note` for the agent when the user still has to approve it.
    package func withApprovalNote(_ a: Automation) -> [String: Any] {
        var out = detail(a)
        if needsApproval(a) {
            out["note"] = "This change waits for the user's Approve in IronPet before it runs. Tell the user to approve it."
        }
        return out
    }

    package func detail(_ a: Automation) -> [String: Any] {
        var out = summary(a)
        if let data = try? JSONEncoder().encode(a), let full = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in full where out[key] == nil || key == "trigger" || key == "action" { out[key] = value }
        }
        out["recentRuns"] = history(a.id, limit: 5)
        return out
    }

    package func history(_ id: String, limit: Int) -> [[String: String]] {
        let runs = engine.state.history(id, limit: max(1, limit))
        let refs = engine.state.records.refs(.run, runs.compactMap { $0.id.map(String.init) })
        return runs.reversed().map { run in
            var out = ["time": AutomationClock.format(run.date), "outcome": run.outcome, "output": run.output]
            if let key = run.id.map(String.init), let ref = refs[key] { out["ref"] = ref }
            return out
        }
    }

    /// Runs the `inbox` automations for items that were just added to the inbox.
    package func inboxItemsAdded(_ items: [TaskSuggestion]) {
        engine.inboxItemsArrived(items.map(inboxValues))
    }

    /// Inbox items another device filed. The `inbox` automations that run on this Mac fire for each once. An item an automation filed
    /// fires nothing, so two automations on different Macs cannot keep filing items for each other. An item an agent or a meeting
    /// filed does fire.
    package func syncedInboxItemsArrived(_ items: [TaskSuggestion]) {
        let fresh = items.filter { item in
            if case .automation(let id, _) = item.origin, !id.hasPrefix("agent:") { return false }
            return firedSyncedItems.insert(item.id).inserted
        }
        guard !fresh.isEmpty else { return }
        let created = Dictionary(fresh.map { ($0.id, $0.created) }, uniquingKeysWith: { first, _ in first })
        // An item the device filed before this Mac ran the automation is old: pairing a device must not start a run for each of them.
        engine.inboxItemsArrived(fresh.map(inboxValues), eligible: { [weak self] automation, item in
            guard let armed = self?.armedAt[automation.id], let at = (item["id"] as? String).flatMap({ created[$0] }) else { return false }
            return at > armed
        })
    }

    private func inboxValues(_ item: TaskSuggestion) -> [String: Any] {
        var values = TaskJSON.json(item)
        if case .automation(let id, _) = item.origin { values["origin_id"] = id }
        return values
    }

    package func describe(_ t: Automation.Trigger) -> String {
        switch t.type {
        case "interval": return "every \(Int(t.minutes ?? 0)) min (\(t.clock == "wall" ? "clock time" : "keyboard time"))"
        case "daily": return "daily at \((t.times ?? []).joined(separator: ", "))" + (t.weekdays.map { " on \($0.joined(separator: ", "))" } ?? "")
        case "once": return "once at \(t.at ?? "?")"
        case "script": return "runs a script every \(Int(t.minutes ?? 0)) min"
        case "inbox": return "runs for each new inbox item"
        case "stream":
            let command = (t.command ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return "streams `\(command.count > 60 ? String(command.prefix(60)) + "…" : command)`"
        default: return "polls a \(t.source?.type ?? "?") source every \(Int(t.minutes ?? 0)) min"
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    /// Item values for a shell command, with each string quoted so a title cannot add commands.
    var shellSafe: [String: Any] {
        func quote(_ value: Any) -> Any {
            switch value {
            case let s as String: return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
            case let d as [String: Any]: return d.mapValues(quote)
            case let l as [Any]: return l.map(quote)
            default: return value
            }
        }
        return mapValues(quote)
    }
}

/// One entry of the Host picker.
package struct HostChoice: Equatable, Identifiable {
    /// This Mac first, then the Macs paired with it, as `known` lists them. A phone cannot host. `current` is kept in the list when it
    /// is none of those. Automations and dashboards offer the same hosts.
    package static func choices(known: SessionDevices?, node: String?, current: String?) -> [HostChoice] {
        var choices: [HostChoice] = []
        if let node = node ?? known?.thisNode {
            choices.append(HostChoice(node: node, name: known?.thisName ?? SessionDevices.unknownName, isThisMac: true, state: nil))
        }
        let paired = (known.map { Array($0.devices.values) } ?? []).filter { $0.kind == .mac && $0.isPaired }.sorted { $0.name < $1.name }
        choices += paired.map { HostChoice(node: $0.node, name: $0.name, isThisMac: false, state: $0.state) }
        if let current, !choices.contains(where: { $0.node == current }) {
            choices.append(HostChoice(node: current, name: known?.device(current).name ?? SessionDevices.unknownName, isThisMac: false, state: nil))
        }
        return choices
    }

    /// Why `host` is not one of `usable`, or nil when it is. The text names the Macs it can use.
    package static func refusal(_ host: String, in usable: [HostChoice]) -> String? {
        if usable.contains(where: { $0.node == host }) { return nil }
        let list = usable.map { "\($0.name) (\($0.node)\($0.isThisMac ? ", this Mac" : ""))" }.joined(separator: ", ")
        return "\"\(host)\" is not this Mac or a Mac paired with it. Hosts you can use: \(list.isEmpty ? "none" : list)."
    }

    package var node: String
    package var name: String
    package var isThisMac: Bool
    /// As this Mac sees the device: nil for this Mac.
    package var state: SyncPeerState?
    package var id: String { node }
}
