import Foundation
import IronPetCore
import IronPetKit

/// The jobs the Mac app runs on its own schedule, here in the server: learning from chats into memory, the inbox scan, the daily
/// journal, the morning brief and recap bubbles, "welcome back", the today and alert logs, the record links and the word list.
/// `AppDelegate.setUpMemory`, `setUpInboxScan`, `setUpJournal`, `setUpBrief` and `setUpWelcomeBack` are the reference.
///
/// The memory digest, the inbox scan and the journal ask `api.runsJobs` first (the job host, `JobHostAPI`), so a server that is not the
/// job host starts none of them. The brief and welcome back are not gated, as in the Mac app. Screen text is empty until the server can capture the screen.
@MainActor
package final class HostJobs {
    /// What the jobs need from the host that builds them.
    package struct Parts {
        package var api: IronPetAPI
        package var database: Database
        package var spawner: ProcessSpawner
        package var chat: ChatSession
        package var memory: EntityMemoryStore
        package var tasks: TaskStore
        package var signals: SignalStore
        package var sessions: SessionStore
        package var bubbles: BubbleStore
        package var automations: AutomationService
        package var clients: ClientRegistry
        package var meetings: MeetingLibrary
        package var config: ConfigStore
        package var now: () -> Date
    }

    package let reflector: MemoryReflector
    package let scanner: InboxScanner
    package let journal: JournalService
    package let welcomeBack: WelcomeBack
    package let activity: ActivityLog
    package let words: WordListStore

    private let parts: Parts
    private let alertLog: AlertLog
    package let todayLog: TodayLog
    private var polls: [RepeatingJob] = []
    private var firstTicks: [Task<Void, Never>] = []

    /// Wires the jobs. The memory migration, backfill and seeding run here. The timers start with `start()`.
    package init(_ parts: Parts) {
        self.parts = parts
        let api = parts.api, database = parts.database, config = parts.config, now = parts.now
        let spawner = parts.spawner
        let chat = parts.chat

        // The word list is in the database and syncs. The old word-list.json is read into it once.
        let words = WordListStore(database: database, legacyURL: WordListStore.defaultURL)
        VoiceVocabulary.shared = VoiceVocabulary(wordList: words)
        self.words = words

        api.attach(records: RecordRefs(database: database))
        let alertLog = AlertLog(database: database, store: parts.signals)
        api.attach(alertLog: alertLog)
        self.alertLog = alertLog
        let todayLog = TodayLog(database: database, today: api.today)
        api.attach(todayLog: todayLog)
        self.todayLog = todayLog

        let activity = ActivityLog(database: database, now: now)
        self.activity = activity
        parts.tasks.onDone = { [weak activity] item in activity?.record(.taskDone(item)) }
        parts.tasks.onAdded = { [weak automations = parts.automations] items in automations?.inboxItemsAdded(items) }

        let gate: () -> Bool = { [weak api] in api?.runsJobs ?? true }

        // Memory: the old note files move onto pages once, saved chats and meetings are indexed as they change, and the digest learns
        // from them.
        let memory = parts.memory
        MemoryMigration.run(into: memory)
        let index = memory.index
        ThreadStore.didSave = { [index] thread, removed in index.indexThread(thread, removed: removed) }
        index.backfill(threads: { ThreadStore.recent(limit: .max, automationLimit: 0, items: true) }, meetings: Paths.meetings)
        let reflector = MemoryReflector(store: memory, index: index, spawner: spawner)
        reflector.now = now
        reflector.runsJobs = gate
        reflector.remoteCaptures = { ReflectionReading.remoteCaptures(database) }
        reflector.digestAgent = { [weak chat] in chat?.agent.id }
        let signals = parts.signals
        // A name that stays ambiguous is asked once, not again with a notification every digest.
        reflector.post = { [weak signals] signal in
            guard let signals else { return }
            signals.add(signal, notify: !signals.signals.contains { $0.id == signal.id })
        }
        reflector.seedIfNeeded()
        api.memory?.cleanupClassifier = { [weak reflector] in
            guard let reflector, let agent = reflector.digestReaderAgent() else { return nil }
            return reflector.cleanupClassifier(agent: agent)
        }
        api.memory?.lastPassError = { [weak reflector] in reflector?.lastError }
        self.reflector = reflector

        // The inbox scan.
        let scanner = InboxScanner(store: parts.tasks, spawner: spawner)
        scanner.now = now
        scanner.runsJobs = gate
        scanner.remoteCaptures = { ReflectionReading.remoteCaptures(database) }
        scanner.config = { config.config.tasks }
        scanner.digestAgent = { [weak chat] in chat?.agent.id }
        scanner.seedIfNeeded()
        self.scanner = scanner

        // The journal reads what the server already keeps. Without screen capture it has no screen text, and the entry says so.
        var sources = JournalSources()
        let meetings = parts.meetings
        sources.meetings = { range in
            meetings.meetings.filter { range.contains($0.date) }.map { record in
                let text = record.hasSummary ? (try? String(contentsOf: record.summaryURL, encoding: .utf8)) ?? record.preview : record.preview
                return JournalMeeting(id: record.id, start: record.date, title: record.title, summary: text)
            }
        }
        sources.events = { [weak activity] range in
            activity?.events(in: range, kinds: [.sessionDone, .sessionFailed, .automationBubble, .taskSuggested, .taskDone]) ?? []
        }
        let tasks = parts.tasks
        sources.resolvedTasks = { [weak tasks] range in
            (tasks?.resolved(limit: 200) ?? []).filter { range.contains($0.resolved) }
                .map { JournalTaskLine(title: $0.title, at: $0.resolved, detail: $0.reason) }
        }
        sources.chat = { range in
            ThreadStore.recent(limit: 50, automationLimit: 0, localOnly: true, items: true).filter { !$0.isAutomationRun && $0.job == nil }.flatMap { thread in
                thread.items.compactMap { item -> JournalChatLine? in
                    guard case .user(let text) = item.kind, item.origin != ChatSession.automationOrigin, let at = item.date, range.contains(at) else { return nil }
                    return JournalChatLine(at: at, text: text)
                }
            }
        }
        let journal = JournalService(store: JournalStore(database: database), sources: sources) { [weak api, weak chat] prompt, tier in
            guard let api, let chat else { return .failure(ReflectionError("ironpet is closing")) }
            // The active agent writes the entry: a tool-less turn, on its cheap model for the hourly update.
            let agent = api.chats.activeAgentID
            let kind = api.agentRecords?.registry.list().first { $0.id == agent }?.agentCli ?? chat.agent.id
            let reader = ReflectionReader(agent: kind, model: tier == .cheap ? Config.Memory.cheapModels[kind] : nil)
            return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: spawner, scratch: "journal", feature: .journal,
                                             refusal: "\(PetName.current)'s journal only answers", settings: "Agents", timeout: 180)
        }
        journal.now = now
        journal.runsJobs = gate
        self.journal = journal
        api.attach(journal: JournalAPI(store: journal.store, service: journal))

        // The brief and the recap: built from the stores for `digest` automations.
        let today = api.today
        today.activity = activity
        today.now = now
        parts.automations.digest = { kind, automation, slot in
            today.brief(BriefRequest(kind: kind, weekdays: kind == .brief ? automation.trigger.weekdays : nil, day: slot))
        }

        // Welcome back: the desktop clients report their keyboard and mouse input, which says when the user left and returned.
        var env = WelcomeBack.Environment()
        env.now = now
        env.presence = SessionPresence(registry: parts.clients, local: UnsupportedPresenceSource(), now: now)
        env.isEnabled = {
            let current = config.config
            return current.welcomeBack.enabled && current.nudges.allowsAnnouncement(at: now())
        }
        env.threshold = { config.config.reminders.idleResetMinutes * 60 }
        let welcome = WelcomeBack(log: activity, bubbles: parts.bubbles, env: env)
        self.welcomeBack = welcome

        let bubbles = parts.bubbles
        let sessions = parts.sessions
        welcome.live = { [weak sessions, weak signals, weak tasks] in
            guard let sessions, let signals, let tasks else { return .init() }
            return WelcomeBack.liveState(sessions: Array(sessions.sessions.values), signals: signals.signals,
                                         suggestions: tasks.suggestions, now: now())
        }
        welcome.show = { [weak bubbles] digest, away in
            guard let bubbles else { return }
            // Only the desktop client can open a line's target, so a press just closes the bubble.
            let close = { bubbles.dismiss(WelcomeBack.bubbleID) }
            bubbles.show(JobBubbles.digestBubble(digest, id: WelcomeBack.bubbleID, title: "Welcome back", subtitle: JobBubbles.awayText(away),
                                                 petName: config.config.pet.name, open: { _ in close() }, showAll: close, now: now()))
        }
        parts.automations.showDigest = { [weak self] brief, automation, _ in
            self?.showBrief(brief, automation: automation)
        }
        scanner.added = { [weak self] added, job in
            guard let self else { return }
            // A meeting's items follow the meeting's bubble switch, the others the scan's.
            offerSuggestions(added, bubble: job.isMeeting ? config.config.tasks.meetingSuggestionBubbles : config.config.tasks.inboxScanBubbles)
        }
    }

    /// Starts the repeating jobs. The memory digest, the inbox scan and the journal also run once a minute or more after launch, so the
    /// agents are not started while the server is still coming up.
    package func start() {
        guard polls.isEmpty else { return }
        alertLog.start()
        todayLog.start()
        let reflector = reflector, scanner = scanner, journal = journal, welcome = welcomeBack
        polls = [
            RepeatingJob(BackgroundJobs.memoryReflector) { [weak reflector] in reflector?.tick() },
            RepeatingJob(BackgroundJobs.inboxScan) { [weak scanner] in scanner?.tick() },
            RepeatingJob(BackgroundJobs.journal) { [weak journal] in journal?.tick() },
            RepeatingJob(BackgroundJobs.welcomeBack) { [weak welcome] in welcome?.tick() },
        ]
        for poll in polls { poll.start() }
        firstTicks = [
            Self.once(after: 60) { [weak reflector] in reflector?.tick() },
            Self.once(after: 60) { [weak journal] in journal?.tick() },
            Self.once(after: 90) { [weak scanner] in scanner?.tick() },
        ]
    }

    package func stop() {
        for poll in polls { poll.stop() }
        polls = []
        for task in firstTicks { task.cancel() }
        firstTicks = []
        alertLog.stop()
        todayLog.stop()
        ThreadStore.didSave = nil
    }

    private static func once(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            action()
        }
    }

    /// Stores the brief in Notifications and shows its bubble, which names the entry so a client can open it.
    package func showBrief(_ brief: Brief, automation: Automation) {
        let id = JobBubbles.briefID(brief.kind)
        let entry = parts.api.notifications.add(JobBubbles.briefDraft(brief, automation: automation))?.id
        let bubbles = parts.bubbles
        bubbles.show(JobBubbles.briefBubble(brief, automation: automation, now: parts.now(), notificationID: entry,
                                            open: { [weak bubbles] in bubbles?.dismiss(id) }))
    }

    /// Suggestions the inbox scan filed: each goes in the activity log, and one bubble tells how many, unless the user's nudge settings
    /// hold announcements back. The notification entry keeps them either way.
    package func offerSuggestions(_ added: [TaskSuggestion], bubble: Bool) {
        guard !added.isEmpty else { return }
        for suggestion in added { activity.record(.taskSuggested(suggestion, at: parts.now())) }
        let entry = JobBubbles.taskSuggestionsDraft(added).flatMap { parts.api.notifications.add($0)?.id }
        guard bubble, parts.config.config.nudges.allowsAnnouncement(at: parts.now()) else { return }
        let bubbles = parts.bubbles
        guard let draft = JobBubbles.taskSuggestionsBubble(added, review: { [weak bubbles] in bubbles?.dismiss(JobBubbles.taskSuggestionsID) },
                                                           now: parts.now(), notificationID: entry) else { return }
        bubbles.show(draft)
    }
}
