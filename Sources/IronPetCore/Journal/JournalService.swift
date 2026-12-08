import Foundation

/// The background job that writes the journal. It runs from a one-minute tick the app owns and does the work in three cases:
///
/// - Today's entry is written on the first activity and rewritten every hour after that, only when something new happened, on the
///   agent's cheap model.
/// - An entry that is still live from an earlier day is finished on the agent's normal model, and so is today's once nothing has
///   happened for `idleBeforeFinal`. The first activity of a new day catches up on the days before it that have no entry.
/// - A finished entry of an earlier day is never rewritten by new captures. Only `write(day:force:)`, which the user asks for, does.
@MainActor
package final class JournalService {
    package enum Tier: Equatable {
        /// The agent's cheap model, for the hourly update.
        case cheap
        /// The agent's default model, for the end-of-day entry.
        case normal
    }

    /// Runs one prompt on the active agent, which may only answer, and returns what it said.
    package typealias Runner = @MainActor (_ prompt: String, _ tier: Tier) async -> Result<String, ReflectionError>

    package enum Outcome: Equatable {
        case written(JournalEntry)
        /// Nothing new since the entry was written.
        case unchanged
        /// The day holds nothing to write about, so it has no entry.
        case empty
        case skipped(String)
        case failed(String)
    }

    package static let updateInterval: TimeInterval = 3_600
    package static let idleBeforeFinal: TimeInterval = 3 * 3_600
    /// The sources are read at most this often. A day's captures are many rows, and the tick comes every minute.
    package static let checkInterval: TimeInterval = 600
    package static let catchUpDays = 3

    package let store: JournalStore
    package var sources: JournalSources
    package var runner: Runner
    package var config: () -> Config.Journal = { ConfigStore.shared.config.journal }
    package var now: () -> Date = Date.init
    package var calendar: Calendar = .current
    /// Off in test mode, where only an explicit `write` runs.
    package var automatic = true
    /// Whether this Mac runs the background jobs (`JobHost`). The app sets it from `IronPetAPI.runsJobs`. A tick on a Mac that is not the
    /// job host starts nothing. The manual runs are not gated.
    package var runsJobs: () -> Bool = { true }
    /// Called after an entry was written or deleted.
    package var onChange: (() -> Void)?

    package private(set) var running = false
    package private(set) var lastError: String?
    private var lastCheck: Date = .distantPast
    private var lastPrune: Date = .distantPast

    package init(store: JournalStore, sources: JournalSources, runner: @escaping Runner) {
        self.store = store
        self.sources = sources
        self.runner = runner
    }

    /// Called every minute by the app.
    package func tick() {
        guard automatic, runsJobs(), config().enabled, !running else { return }
        Task { [weak self] in await self?.maintain() }
    }

    /// One pass of the three cases above. Returns when it is done, so a test can wait for it.
    package func maintain() async {
        guard config().enabled, !running else { return }
        running = true
        defer { running = false }
        let current = now()
        let today = JournalDay.key(current, calendar: calendar)
        if current.timeIntervalSince(lastPrune) > 86_400 {
            lastPrune = current
            store.prune(olderThanDays: config().retentionDays, now: current, calendar: calendar)
        }
        guard current.timeIntervalSince(lastCheck) >= Self.checkInterval else { return }
        lastCheck = current
        for entry in store.live() where entry.day < today {
            _ = await write(day: entry.day, mode: .final, force: false, exclusive: false)
        }
        for offset in (1...Self.catchUpDays).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: current) else { continue }
            let day = JournalDay.key(date, calendar: calendar)
            if store.entry(day) == nil { _ = await write(day: day, mode: .final, force: false, exclusive: false) }
        }
        let existing = store.entry(today)
        if let existing, current.timeIntervalSince(existing.updated) < Self.updateInterval { return await finishIfIdle(existing, today: today) }
        _ = await write(day: today, mode: .hourly, force: false, exclusive: false)
        if let written = store.entry(today) { await finishIfIdle(written, today: today) }
    }

    /// Finishes today's entry once nothing has happened for a while. New activity after that makes it live again.
    private func finishIfIdle(_ entry: JournalEntry, today: String) async {
        guard !entry.finalized, let input = JournalBuilder.input(day: today, sources: sources, calendar: calendar),
              let last = input.lastActivity, now().timeIntervalSince(last) >= Self.idleBeforeFinal else { return }
        _ = await write(day: today, mode: .final, force: false, exclusive: false)
    }

    /// Writes one day's entry now. `force` is for the user asking to write a finished day again.
    @discardableResult
    package func write(day: String, mode: JournalPrompt.Mode, force: Bool) async -> Outcome {
        await write(day: day, mode: mode, force: force, exclusive: true)
    }

    private func write(day: String, mode: JournalPrompt.Mode, force: Bool, exclusive: Bool) async -> Outcome {
        if exclusive {
            guard !running else { return .skipped("the journal is busy") }
            running = true
        }
        defer { if exclusive { running = false } }
        let today = JournalDay.key(now(), calendar: calendar)
        let existing = store.entry(day)
        if let existing, existing.finalized, day != today, !force { return .skipped("the day is finished") }
        guard let input = JournalBuilder.input(day: day, sources: sources, calendar: calendar) else { return .failed("not a day: \(day)") }
        guard !input.isEmpty else { return .empty }
        let stamp = ReflectionReading.stamp(JournalPrompt.facts(input, calendar: calendar).joined(separator: "\n"))
        if !force, let existing, existing.stamp == stamp, mode == .hourly || existing.finalized {
            return .unchanged
        }
        let prompt = JournalPrompt.build(input, mode: mode, previous: force && mode == .final ? nil : existing, calendar: calendar)
        switch await runner(prompt, mode == .hourly ? .cheap : .normal) {
        case .failure(let error):
            lastError = error.message
            return .failed(error.message)
        case .success(let answer):
            guard let body = JournalPrompt.entryBody(from: answer, screenRecorded: input.screenRecorded) else {
                lastError = "the agent wrote no entry"
                return .failed("the agent wrote no entry")
            }
            lastError = nil
            let entry = JournalEntry(day: day, body: body, finalized: mode == .final, updated: now(), screenRecorded: input.screenRecorded,
                                     topApps: input.topApps, times: input.times, stamp: stamp)
            store.save(entry)
            onChange?()
            return .written(entry)
        }
    }

    /// Deletes every entry, for the Settings "Delete the journal" button.
    package func clear() {
        store.clear()
        onChange?()
    }
}
