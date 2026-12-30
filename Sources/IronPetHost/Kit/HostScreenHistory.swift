import Foundation
import IronPetCore
import IronPetKit

/// What reads the screen history on a server, however the text got there: the journal, the memory digest and inbox scan, the weekly
/// review and the daily writing style learning. The Mac server (`MacServerCapture`, which reads its own screen) and the Windows and Linux
/// server (`ClientHostCapture`, which stores what desktop apps send) both build one from their store, ledger and privacy gate.
@MainActor
package final class HostScreenHistory {
    package let store: CaptureStore
    package let ledger: TimeLedger
    package let privacy: CapturePrivacy
    private var jobs: [RepeatingJob] = []
    private var writingStyleRunning = false
    private var reviewSync: (() -> Void)?

    package init(store: CaptureStore, ledger: TimeLedger, privacy: CapturePrivacy) {
        self.store = store
        self.ledger = ledger
        self.privacy = privacy
    }

    /// Hooks the journal, the jobs and the review to this history and starts the daily learning check.
    package func attach(to host: HostApp) {
        attachJournal(host)
        attachJobs(host)
        attachReview(host)
        startWritingStyleJob(host)
    }

    package func stop() {
        for job in jobs { job.stop() }
        jobs = []
    }

    /// Call when the config changed. The review's schedule follows the switch, and its retention follows the setting.
    package func configChanged(old: Config, new: Config) {
        if new.review != old.review || new.screenCapture.enabled != old.screenCapture.enabled { reviewSync?() }
    }

    // MARK: Journal

    /// What the journal reads from capture: the stored screen text and the time per project. Both are empty with capture off.
    package static func journalSources(store: CaptureStore, ledger: TimeLedger?, into sources: inout JournalSources) {
        let config = { ConfigStore.shared.config }
        sources.captures = { [weak store] range in store?.captures(in: range) ?? [] }
        sources.captureEnabled = { config().screenCapture.enabled }
        sources.excludedApps = { config().screenCapture.excludedApps }
        // Time per project from the active-time ledger, which already leaves out paused, locked, excluded and private-window time.
        // It adds up the time of every computer that sent spans.
        sources.ledger = { [weak ledger] range in
            guard config().screenCapture.enabled, let ledger else { return [] }
            let report = ledger.report(since: range.start, until: range.end, groupBy: .project, rules: config().review.projectRules)
            return report.groups.prefix(8).filter { $0.minutes > 0 }.map { JournalTime(name: $0.name, minutes: $0.minutes) }
        }
    }

    private func attachJournal(_ host: HostApp) {
        guard let journal = host.api.journal?.service else { return }
        var sources = journal.sources
        Self.journalSources(store: store, ledger: ledger, into: &sources)
        journal.sources = sources
    }

    /// The memory digest and the inbox scan read the latest screen text, as `AppDelegate.setUpMemory` and `setUpInboxScan` give them.
    /// `HostApp.init` builds both before any extension starts.
    private func attachJobs(_ host: HostApp) {
        host.hostJobs.reflector.captures = { [weak store] in store?.recent(limit: 200) ?? [] }
        host.hostJobs.scanner.captures = { [weak store] in store?.recent(limit: 200) ?? [] }
    }

    // MARK: Weekly review

    private func attachReview(_ host: HostApp) {
        let config = ConfigStore.shared
        let reviews = ReviewStore(database: host.database)
        let tasks = host.reviewer.store
        let ledger = ledger
        let job = ReviewJob(store: reviews, tasks: tasks, ledger: { ledger }, captureEnabled: { config.config.screenCapture.enabled })
        let review = host.api.review
        review.ledger = ledger
        review.captureEnabled = { config.config.screenCapture.enabled }
        review.loadReviews = { reviews.reviews() }
        review.reasonSource = { job.unavailableReason }
        review.suggestions = { tasks.suggestions }
        review.projectRules = { config.config.review.projectRules }
        // The press is the user's go-ahead to start the chat. The prompt tells the agent to ask before it creates anything.
        review.startChat = { [weak api = host.api] prompt, _ in
            guard let api else { return }
            Task { @MainActor in _ = try? await api.chat.send(SendChatRequest(text: prompt)) }
        }
        let automations = host.automationService
        automations.runGate = { automation in automation.id == ReviewAPI.automationID ? job.gate() : .run }
        automations.transformAnswer = { [weak review] automation, answer in
            guard automation.id == ReviewAPI.automationID else { return answer }
            defer { review?.changes.send() }
            return job.process(answer)
        }
        reviewSync = {
            let current = config.config
            ReviewJob.sync(automations.store, config: current.review, captureOn: current.screenCapture.enabled)
            reviews.prune(olderThanDays: current.screenCapture.retentionDays)
        }
        reviewSync?()
    }

    // MARK: Writing style

    /// Once a day the active agent turns the messages capture stored into writing rules per app or website. The Swift app checks
    /// on the memory digest's minute tick, so this does too.
    private func startWritingStyleJob(_ host: HostApp) {
        let job = RepeatingJob(every: 60) { [weak self, weak host] in
            guard let self, let host else { return }
            self.runWritingStyleLearningIfDue(host)
        }
        job.start()
        jobs.append(job)
    }

    package func runWritingStyleLearningIfDue(_ host: HostApp) {
        let config = ConfigStore.shared.config
        let rules = WritingStyleStore.shared
        guard !writingStyleRunning, config.screenCapture.enabled,
              WritingStyleLearning.isDue(lastRun: rules.lastLearningRun(), runsJobs: host.api.runsJobs) else { return }
        privacy.setExcluded(config.screenCapture.excludedApps)
        let api = host.api, spawner = host.spawner
        let context = WritingStyleLearning.Context(capture: store, rules: rules, privacy: privacy) { [weak api] prompt in
            guard let api else { return .failure(ReflectionError("ironpet is closing")) }
            return await Self.draft(prompt, api: api, spawner: spawner)
        }
        writingStyleRunning = true
        Task { [weak self] in
            await WritingStyleLearning.run(context)
            self?.writingStyleRunning = false
        }
    }

    /// The agent picked in Settings (else the active one) drafts: a tool-less turn on the picked model, else its cheap model.
    private static func draft(_ prompt: String, api: IronPetAPI, spawner: ProcessSpawner) async -> Result<String, ReflectionError> {
        let id = api.chats.activeAgentID
        let kind = api.agentRecords?.registry.list().first { $0.id == id }?.agentCli ?? api.chats.session(for: id)?.agent.id
        guard let kind else { return .failure(ReflectionError("no agent is set up")) }
        let reader = ConfigStore.shared.config.replyDraft.reader(chatAgent: kind)
        return await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: spawner, scratch: "writing-style", feature: .replyDraft,
                                         refusal: "\(PetName.current)'s reply draft only answers", settings: "General",
                                         timeout: WritingStyleLearning.timeout)
    }
}
