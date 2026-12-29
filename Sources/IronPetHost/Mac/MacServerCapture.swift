import Foundation
import IronPetCore
import IronPetHostKit
import IronPetKit

/// Screen history on the Mac server. The capture loop reads the focused window through Accessibility (and Vision OCR where it gives
/// nothing), keeps the redacted text in `CaptureStore`, and feeds the time ledger. The journal reads both, the weekly review reads the
/// ledger, and the daily writing style learning reads the sent messages.
///
/// The Swift app builds the same pieces in `AppDelegate.setUpScreenCapture`, `setUpReview`, `setUpJournal` and
/// `runWritingStyleLearningIfDue`. Nothing here starts a source while `screenCapture.enabled` is off.
@MainActor
package final class MacServerCapture {
    /// The extension `MacHostExtras` registers. `dependencies` is what tests replace with a fake source and fake permissions.
    package static func hostExtension(dependencies: CaptureService.Dependencies = CaptureService.Dependencies()) -> HostApp.Extension {
        MacServerCapture(dependencies: dependencies).hostExtension()
    }

    /// The same extension for an instance another extension reads, such as the desktop agent, which takes its privacy rules from `service`.
    package func hostExtension() -> HostApp.Extension {
        HostApp.Extension(name: "capture", startup: { [self] host in start(on: host) }, shutdown: { [self] _ in stop() })
    }

    /// The capture of the running host, for the services that read what it stored (reply drafts).
    package private(set) static weak var current: MacServerCapture?
    package private(set) var service: CaptureService?
    private let dependencies: CaptureService.Dependencies
    private var token: ChangeToken?
    private var applied = Config()
    private var jobs: [RepeatingJob] = []
    private var writingStyleRunning = false
    private var reviewSync: (() -> Void)?

    package init(dependencies: CaptureService.Dependencies = CaptureService.Dependencies()) {
        self.dependencies = dependencies
    }

    /// Builds the service on the host's database and applies the switch. With the switch off nothing starts.
    package func start(on host: HostApp) {
        guard service == nil else { return }
        Self.current = self
        let config = ConfigStore.shared
        let store = CaptureStore(database: host.database)
        CaptureStore.restrictPermissions(of: host.database)
        let service = CaptureService(store: store, config: { config.config.screenCapture }, dependencies: dependencies)
        service.projectRules = { config.config.review.projectRules }
        self.service = service
        host.api.attach(capture: service)
        attachJournal(host, service)
        attachJobs(host, service)
        attachReview(host, service)
        applied = config.config
        token = config.changes.observe { [weak self] in
            // `ConfigStore` publishes before it stores, so the new value is read on the next main-actor turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.configChanged() } }
        }
        startWritingStyleJob(host, service)
        service.refreshModel()
        service.apply()
    }

    package func stop() {
        for job in jobs { job.stop() }
        jobs = []
        token = nil
        service?.apply(Config.ScreenCapture())
    }

    private func configChanged() {
        let new = ConfigStore.shared.config
        guard new != applied, let service else { return }
        let old = applied
        applied = new
        if new.review != old.review || new.screenCapture.enabled != old.screenCapture.enabled { reviewSync?() }
        if new.screenCapture != old.screenCapture { service.apply(new.screenCapture) }
    }

    // MARK: Journal

    /// What the journal reads from capture: the stored screen text and the time per project. Both are empty with capture off.
    package static func journalSources(_ service: CaptureService, into sources: inout JournalSources) {
        let config = { ConfigStore.shared.config }
        sources.captures = { [weak service] range in service?.store.captures(in: range) ?? [] }
        sources.captureEnabled = { config().screenCapture.enabled }
        sources.excludedApps = { config().screenCapture.excludedApps }
        // Time per project from the active-time ledger, which already leaves out paused, locked, excluded and private-window time.
        sources.ledger = { [weak service] range in
            guard config().screenCapture.enabled, let ledger = service?.ledger else { return [] }
            let report = ledger.report(since: range.start, until: range.end, groupBy: .project, rules: config().review.projectRules)
            return report.groups.prefix(8).filter { $0.minutes > 0 }.map { JournalTime(name: $0.name, minutes: $0.minutes) }
        }
    }

    private func attachJournal(_ host: HostApp, _ service: CaptureService) {
        guard let journal = host.api.journal?.service else { return }
        var sources = journal.sources
        Self.journalSources(service, into: &sources)
        journal.sources = sources
    }

    /// The memory digest and the inbox scan read the latest screen text, as `AppDelegate.setUpMemory` and `setUpInboxScan` give them.
    /// `HostApp.init` builds both before any extension starts.
    private func attachJobs(_ host: HostApp, _ service: CaptureService) {
        host.hostJobs.reflector.captures = { [weak service] in service?.store.recent(limit: 200) ?? [] }
        host.hostJobs.scanner.captures = { [weak service] in service?.store.recent(limit: 200) ?? [] }
    }

    // MARK: Weekly review

    private func attachReview(_ host: HostApp, _ service: CaptureService) {
        let config = ConfigStore.shared
        let store = ReviewStore(database: host.database)
        let tasks = host.reviewer.store
        let job = ReviewJob(store: store, tasks: tasks, ledger: { [weak service] in service?.ledger },
                            captureEnabled: { config.config.screenCapture.enabled })
        let review = host.api.review
        review.ledger = service.ledger
        review.captureEnabled = { config.config.screenCapture.enabled }
        review.loadReviews = { store.reviews() }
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
            store.prune(olderThanDays: current.screenCapture.retentionDays)
        }
        reviewSync?()
    }

    // MARK: Writing style

    /// Once a day the active agent turns the messages capture stored into writing rules per app or website. The Swift app checks
    /// on the memory digest's minute tick, so this does too.
    private func startWritingStyleJob(_ host: HostApp, _ service: CaptureService) {
        let job = RepeatingJob(every: 60) { [weak self, weak host, weak service] in
            guard let self, let host, let service else { return }
            self.runWritingStyleLearningIfDue(host, service)
        }
        job.start()
        jobs.append(job)
    }

    package func runWritingStyleLearningIfDue(_ host: HostApp, _ service: CaptureService) {
        let config = ConfigStore.shared.config
        let rules = WritingStyleStore.shared
        guard !writingStyleRunning, config.screenCapture.enabled,
              WritingStyleLearning.isDue(lastRun: rules.lastLearningRun(), runsJobs: host.api.runsJobs) else { return }
        service.privacy.setExcluded(config.screenCapture.excludedApps)
        let api = host.api, spawner = host.spawner
        let context = WritingStyleLearning.Context(capture: service.store, rules: rules, privacy: service.privacy) { [weak api] prompt in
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
