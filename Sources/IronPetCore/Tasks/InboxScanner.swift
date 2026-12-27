import Foundation

/// The background scan that keeps the Inbox current by itself. Every `tasks.inboxScanMinutes` it reads the chat messages written since
/// its last run and, with `tasks.inboxScanScreen` on, the screen text captured since. It gives one agent the new text and the open
/// items with their ids, and the agent answers with the things the user committed to or must act on, and the open items the text gives
/// a missing link, due date, note or source. Adds go through `TaskStore`, the path every agent-made
/// item takes, so an item already in the Inbox is not added again and one the user removed does not come back. An update fills only
/// what an item lacks, and replaces a due date when the text gives a different one. The scan never resolves an item.
///
/// A finished meeting summary is a third kind of job. The summary marks who owns each action item, and the scan reads only the ones
/// marked as the user's. Each source has its own switch: `tasks.inboxScan` for chats, `tasks.meetingSuggestions` for meetings and
/// `tasks.inboxScanScreen` for the screen. The meeting job runs when the summary is written, not on the schedule. An item the Inbox already holds gains the meeting as a source instead of a second copy.
///
/// The agent runs restricted, like the memory digest: no MCP servers, a scratch folder, every permission request refused. It only
/// answers with JSON. A chat goes to its own agent and screen text to the chat's agent, so no text reaches a provider that did not
/// already have it. A run reads only what is new, at most `maxInput` characters, and files at most `maxItems` items.
@MainActor
package final class InboxScanner {
    /// Runs one prompt on the reader's agent and returns its answer, or why it failed.
    package typealias Runner = @MainActor (_ prompt: String, _ reader: ReflectionReader) async -> Result<String, ReflectionError>

    package enum Job: Equatable {
        case thread(String)
        case screen(agent: String)
        /// The summary text of the meeting in `folder`, read by the agent that wrote it.
        case meeting(folder: URL, summary: String, agent: String)

        package var isMeeting: Bool { if case .meeting = self { return true } else { return false } }
    }

    package struct Outcome: Equatable {
        package var job: Job
        package var added: [TaskSuggestion] = []
        /// Open items that gained a link, a due date, a note or a source.
        package var updated: [TaskSuggestion] = []
        package var error: String?
        /// True when there was nothing new to read or the switch for it is off.
        package var skipped = false
    }

    /// Most characters of new text one run sends.
    package static let maxInput = 12_000
    /// Most items one run files, and most updates it applies.
    package static let maxItems = 8
    /// The name the notes the scan adds carry.
    package static let noteAuthor = "Inbox scan"
    /// Most open items the prompt lists.
    static let maxListed = 100
    /// Most recently closed (done, removed or resolved) items the prompt lists so the scan does not re-add them.
    static let maxClosedListed = 50
    package static let timeout: TimeInterval = 180
    /// The cursor row of the last screen capture a scan read.
    static let screenKey = "screen"
    /// The cursor row that says the text from before the scan existed was marked as read.
    static let seededKey = "seeded"
    /// The cursor row that says this Mac took the job host's place and started the other devices' text from its end ("1"), or lost it ("0").
    static let hostedKey = "host:remote"

    package let store: TaskStore
    package var runner: Runner
    package var config: () -> Config.Tasks = { ConfigStore.shared.config.tasks }
    package var now: () -> Date = Date.init
    /// The date a meeting happened, from its folder name. Nil when the name holds no date.
    package var meetingDate: (URL) -> Date? = { MeetingLibrary.date(folderName: $0.lastPathComponent) }
    /// Every thread of this Mac and the other devices. The scan reads the other devices' only while this Mac is the job host.
    package var recentThreads: () -> [ChatThread] = { ThreadStore.recent(limit: 50, automationLimit: 0, items: true) }
    /// Whether this Mac runs a thread, as opposed to a thread synced from another device.
    package var isLocal: (ChatThread) -> Bool = ThreadStore.isLocal
    /// The screen text other devices logged, newest first. Read only while this Mac is the job host.
    package var remoteCaptures: () -> [StoredCapture] = { [] }
    package var threads: (String) -> ChatThread? = ThreadStore.load
    /// Newest first, as `CaptureStore.recent` returns them.
    package var captures: () -> [StoredCapture] = { [] }
    /// The chat's agent, which reads screen text. Nil when no chat has an agent yet.
    package var digestAgent: () -> String? = { nil }
    package var petName: () -> String = { ConfigStore.shared.config.pet.name }
    /// Off in test mode, where only `scanNow` runs a scan.
    package var automatic = true
    /// Whether this Mac runs the background jobs (`JobHost`). The app sets it from `IronPetAPI.runsJobs`. A tick on a Mac that is not the
    /// job host starts nothing. The manual runs are not gated.
    package var runsJobs: () -> Bool = { true }
    /// Called with the items a run added and the job that found them, for the bubble and the notification.
    package var added: (([TaskSuggestion], Job) -> Void)?
    /// Called after a run added items or failed.
    package var onChange: (() -> Void)?

    package private(set) var lastOutcome: Outcome?
    /// Forgets the last outcome, so a test can wait for the next one.
    package func lastOutcomeReset() { lastOutcome = nil }
    private var lastScan: Date?
    private var queue: [Job] = []
    private var running: Job?
    private var waiting: [(Job, CheckedContinuation<Outcome, Never>)] = []

    package init(store: TaskStore, spawner: ProcessSpawner = UnsupportedProcessSpawner(), runner: Runner? = nil) {
        self.store = store
        self.runner = runner ?? { prompt, reader in
            await ReflectionAgent.run(prompt: prompt, reader: reader, spawner: spawner, scratch: "inbox-scan", feature: .taskScan,
                                      refusal: "\(PetName.current)'s inbox scan only answers", settings: "Inbox", timeout: InboxScanner.timeout)
        }
    }

    // MARK: Triggers

    /// Scans when `tasks.inboxScanMinutes` have passed since the last scan, or when none has run yet. With chats and the screen both off it does nothing.
    /// The app calls it every minute.
    package func tick() {
        let config = config()
        guard automatic else { return }
        guard runsJobs() else { leaveHost(); return }
        // Mark the other devices' text as read even while the scan is off, so turning it on later does not read their history.
        takeOverHost()
        guard config.inboxScan || config.inboxScanScreen else { return }
        let minutes = max(config.inboxScanMinutes, Config.Tasks.inboxScanMinutesRange.lowerBound)
        if let lastScan, now().timeIntervalSince(lastScan) < Double(minutes) * 60 { return }
        scan()
    }

    /// Queues what is new: each chat with unread messages and, with the screen switch on, the new captures.
    package func scan() {
        let config = config()
        guard automatic, config.inboxScan || config.inboxScanScreen else { return }
        lastScan = now()
        let host = runsJobs()
        if host { takeOverHost() }
        if config.inboxScan {
            for thread in recentThreads() where !thread.isAutomationRun && thread.job == nil && (host || isLocal(thread)) {
                if !unread(in: thread).isEmpty { enqueue(.thread(thread.id)) }
            }
        }
        if config.inboxScanScreen, let agent = digestAgent(), hasFreshCaptures(remote: host) { enqueue(.screen(agent: agent)) }
    }

    /// The first scan after this Mac became the job host: the other devices' chats and screen text start at their current end, so the
    /// scan does not read what they wrote before. Their text from then on is read.
    private func takeOverHost() {
        guard store.scanCursor(Self.hostedKey)?.item != "1" else { return }
        for thread in recentThreads() where !isLocal(thread) {
            if let last = thread.items.last { store.setScanCursor(thread.id, item: last.id.uuidString) }
        }
        if let newest = remoteCaptures().first { store.setScanCursor(ReflectionReading.remoteScreenKey, item: String(newest.id)) }
        store.setScanCursor(Self.hostedKey, item: "1")
    }

    /// Records that this Mac is not the job host, so becoming it again starts the other devices' text from its end again.
    private func leaveHost() {
        if store.scanCursor(Self.hostedKey)?.item == "1" { store.setScanCursor(Self.hostedKey, item: "0") }
    }

    /// Queues the user's own action items of a finished or regenerated meeting summary. It does not wait for the schedule and
    /// reads nothing when `tasks.meetingSuggestions` is off. A regenerated summary adds nothing twice, because each item's id follows its wording.
    package func scanMeeting(folder: URL, summary: String, agent: String) {
        // Only the job host files a meeting's action items, so a meeting seen on two Macs adds each item once.
        guard automatic, runsJobs(), config().meetingSuggestions,
              !newMeetingItems(folder: folder, summary: summary).0.isEmpty else { return }
        enqueue(.meeting(folder: folder, summary: summary, agent: agent))
    }

    /// The cursor row of a meeting: its folder name, which is the same on every run and restart.
    static func meetingKey(_ folder: URL) -> String { "meeting:" + folder.lastPathComponent }

    /// One own action item as the cursor holds it: its wording and its due date, so a changed due date counts as a change.
    private static func stamp(_ item: (title: String, due: String?, waitingOn: String?)) -> String {
        ReflectionReading.stamp(ActionItems.normalized(item.title) + "|" + (item.due ?? ""))
    }

    /// The own items not sent yet, and the cursor that holds them and every item sent before.
    private func newMeetingItems(folder: URL, summary: String) -> ([(title: String, due: String?, waitingOn: String?)], (key: String, item: String)) {
        let key = Self.meetingKey(folder)
        let sent = Set((store.scanCursor(key)?.item ?? "").split(separator: ",").map(String.init))
        let new = Self.ownItems(summary).filter { !sent.contains(Self.stamp($0)) }
        let all = sent.union(new.map(Self.stamp))
        return (new, (key, all.sorted().joined(separator: ",")))
    }

    /// The newest date among the thread's items the messages came from.
    private static func newestDate(of messages: [ReflectionReading.Message], in thread: ChatThread) -> Date? {
        let ids = Set(messages.map(\.id))
        return thread.items.filter { ids.contains($0.id.uuidString) }.compactMap(\.date).max()
    }

    /// The action items the summary marks as the user's. Someone else's items stay in the summary.
    private static func ownItems(_ summary: String) -> [(title: String, due: String?, waitingOn: String?)] {
        ActionItems.suggestions(summary)
    }

    /// Once, at the first launch with the scan: marks the chats and captures from before it as read, so turning it on does not send
    /// the whole history. Runs whether or not the scan is on, since it only writes cursors.
    package func seedIfNeeded() {
        guard store.scanCursor(Self.seededKey) == nil else { return }
        for thread in recentThreads() where isLocal(thread) {
            if let last = thread.items.last, store.scanCursor(thread.id) == nil { store.setScanCursor(thread.id, item: last.id.uuidString) }
        }
        if let newest = captures().first { store.setScanCursor(Self.screenKey, item: String(newest.id)) }
        store.setScanCursor(Self.seededKey, item: "1")
    }

    /// Runs the job now, after any that are queued, and returns what it did. For the test endpoint.
    package func scanNow(_ job: Job) async -> Outcome {
        await withCheckedContinuation { continuation in
            waiting.append((job, continuation))
            enqueue(job, force: true)
        }
    }

    private func enqueue(_ job: Job, force: Bool = false) {
        if force || (!queue.contains(job) && running != job) { queue.append(job) }
        pump()
    }

    private func pump() {
        guard running == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        running = job
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.perform(job)
            self.lastOutcome = outcome
            self.running = nil
            if let at = self.waiting.firstIndex(where: { $0.0 == job }) { self.waiting.remove(at: at).1.resume(returning: outcome) }
            if !outcome.added.isEmpty { self.added?(outcome.added, job) }
            if !outcome.added.isEmpty || !outcome.updated.isEmpty || outcome.error != nil { self.onChange?() }
            self.pump()
        }
    }

    // MARK: Input

    package func unread(in thread: ChatThread) -> [ReflectionReading.Message] {
        ReflectionReading.unread(in: thread, after: store.scanCursor(thread.id) ?? startCursor(for: thread))
    }

    /// Where a chat with no cursor starts: after the seed for a chat of this Mac, after the takeover for another device's chat, so
    /// a chat that appeared later is not read from its first message. Nil when there is no such row, which reads from the start.
    private func startCursor(for thread: ChatThread) -> (item: String, at: Date)? {
        if isLocal(thread) { return store.scanCursor(Self.seededKey).map { ("", $0.at) } }
        guard let hosted = store.scanCursor(Self.hostedKey), hosted.item == "1" else { return nil }
        return ("", hosted.at)
    }

    /// The screen text since the cursors. `remote` adds what other devices logged, which only the job host reads.
    private func freshSources(remote: Bool) -> (local: [StoredCapture], remote: [StoredCapture]) {
        (ReflectionReading.freshCaptures(captures(), after: store.scanCursor(Self.screenKey)?.item),
         remote ? ReflectionReading.freshCaptures(remoteCaptures(), after: store.scanCursor(ReflectionReading.remoteScreenKey)?.item) : [])
    }

    private func hasFreshCaptures(remote: Bool) -> Bool {
        let sources = freshSources(remote: remote)
        return !sources.local.isEmpty || !sources.remote.isEmpty
    }

    private struct Input {
        let text: String
        let kind: String
        let agent: String
        let source: TaskSource
        let ref: String
        /// What a successful run records: the chat and screen positions, or a meeting's sent action items.
        let cursors: [(key: String, item: String)]
        /// When the text was written. Nil when unknown, which counts as new.
        var textDate: Date?
    }

    private func input(for job: Job) -> Input? {
        switch job {
        case .thread(let id):
            // A thread of another device queued while this Mac was the host is dropped once it is not.
            guard let thread = threads(id), !thread.isAutomationRun, thread.job == nil, runsJobs() || isLocal(thread) else { return nil }
            let messages = unread(in: thread)
            guard !messages.isEmpty, let last = thread.items.last else { return nil }
            let text = ReflectionReading.transcript(messages, petName: petName(), maxInput: Self.maxInput)
            return Input(text: text, kind: "a chat between the user and \(petName())", agent: thread.agent, source: .chat, ref: "chat:" + id,
                         cursors: [(id, last.id.uuidString)], textDate: Self.newestDate(of: messages, in: thread))
        case .meeting(let folder, let summary, let agent):
            guard config().meetingSuggestions else { return nil }
            let (own, cursor) = newMeetingItems(folder: folder, summary: summary)
            guard !own.isEmpty else { return nil }
            let lines = own.map { item in "- " + item.title + (item.due.map { " (due: \($0))" } ?? "") }
            return Input(text: lines.joined(separator: "\n"),
                         kind: "the action items a meeting summary marks as the user's own, from the meeting \(folder.lastPathComponent)", agent: agent,
                         source: .meeting, ref: folder.path, cursors: [cursor], textDate: meetingDate(folder))
        case .screen(let agent):
            // A job queued before the switch was turned off must not read the screen after it.
            guard config().inboxScanScreen else { return nil }
            let sources = freshSources(remote: runsJobs())
            let fresh = (sources.local + sources.remote).sorted { $0.at > $1.at }
            guard let newest = fresh.first else { return nil }
            // Each source's cursor moves to its newest capture.
            let cursors = [sources.local.first.map { (key: Self.screenKey, item: String($0.id)) },
                           sources.remote.first.map { (key: ReflectionReading.remoteScreenKey, item: String($0.id)) }].compactMap { $0 }
            return Input(text: ReflectionReading.screenText(fresh, maxInput: Self.maxInput),
                         kind: "the text on the user's screen, as captured while they worked", agent: agent, source: .capture,
                         ref: "capture:\(newest.id)", cursors: cursors, textDate: newest.at)
        }
    }

    // MARK: Run

    /// Each job follows the switch of its own source: chats, the screen or meetings.
    private func enabled(_ job: Job) -> Bool {
        switch job {
        case .thread: return config().inboxScan
        case .screen: return config().inboxScanScreen
        case .meeting: return config().meetingSuggestions
        }
    }

    private func perform(_ job: Job) async -> Outcome {
        var outcome = Outcome(job: job)
        guard enabled(job), let input = input(for: job) else {
            outcome.skipped = true
            return outcome
        }
        let reader = ReflectionReader(agent: input.agent, model: Config.Memory.cheapModels[input.agent])
        let open = Array(store.suggestions.prefix(Self.maxListed))
        let closed = store.recentlyClosed(limit: Self.maxClosedListed)
        let prompt = Self.prompt(input: input.text, kind: input.kind, open: open, closed: closed, petName: petName(), today: now(),
                                 textDate: input.textDate)
        let isOld = input.textDate.map { now().timeIntervalSince($0) > Self.oldAfter } ?? false
        let today = Self.day(now())
        let answer = await runner(prompt, reader)
        // The switch was turned off while the agent ran.
        guard enabled(job) else {
            outcome.skipped = true
            return outcome
        }
        switch answer {
        case .failure(let failure):
            // The cursor stays, so the next scan reads the same text again.
            outcome.error = failure.message
            NSLog("ironpet: inbox scan failed: \(failure.message)")
        case .success(let answer):
            guard let parsed = Self.parseAnswer(answer) else {
                outcome.error = "the agent did not answer with the items JSON"
                return outcome
            }
            // Only items the prompt listed can change, and only while they are still open.
            let listed = Set(open.map(\.id))
            let reference = TaskStore.refText(["ref": input.ref, "reason": "Found by the inbox scan in \(input.kind)"]) ?? ""
            for update in parsed.updates.prefix(Self.maxItems) where listed.contains(update.id) {
                guard let before = open.first(where: { $0.id == update.id }) else { continue }
                var changed = false
                store.fill(update.id, url: update.url, due: update.due, notes: update.notes, replaceDue: !isOld)
                // A due date that replaced another is recorded as a note, so the user can see what it was.
                if !isOld, let was = before.due, let new = update.due, was != new,
                   (try? store.addNote(update.id, text: "Due date changed from \(was) to \(new) by the inbox scan.", by: Self.noteAuthor)) != nil { changed = true }
                // A note is added when the item already has notes, since `fill` only writes empty ones.
                if let notes = update.notes, !before.shownNotes.isEmpty, !before.shownNotes.contains(notes),
                   (try? store.addNote(update.id, text: notes, by: Self.noteAuthor)) != nil { changed = true }
                // The place this run read becomes a source of the item.
                let covers = TaskSuggestion.Draft(key: "scan:source:" + update.id, title: before.title, sameAs: update.id)
                _ = store.file(covers, agent: input.source, sourceRef: reference)
                if let item = store.suggestions.first(where: { $0.id == update.id }), changed || item != before { outcome.updated.append(item) }
            }
            for var draft in parsed.drafts.prefix(Self.maxItems) {
                // Text more than 3 days old adds only a commitment whose due date is still ahead. Day strings compare in order.
                if isOld, (draft.due ?? "") < today { continue }
                // An open item with the same title gains this source, so the same action seen in two places stays one item.
                if let same = store.suggestions.first(where: { ActionItems.normalized($0.title) == ActionItems.normalized(draft.title) }) {
                    draft.sameAs = same.id
                    if same.due != nil { draft.due = nil }
                } else if store.wasClosed(title: draft.title, url: draft.url) {
                    // Already marked done, removed or resolved in any scope: do not re-add from a later scan.
                    continue
                }
                for filing in store.file(draft, agent: input.source, sourceRef: reference) where filing.change == .added {
                    if let item = filing.item { outcome.added.append(item) }
                }
            }
            for cursor in input.cursors { store.setScanCursor(cursor.key, item: cursor.item) }
        }
        return outcome
    }

    // MARK: Prompt and answer

    /// The text is `prompts/inbox-scan.md`. The lists and the dates are built here.
    package static func prompt(input: String, kind: String, open: [TaskSuggestion], closed: [ClosedSuggestion] = [], petName: String, today: Date,
                               textDate: Date? = nil) -> String {
        let existing = open.isEmpty ? "(none)" : open.map(listing).joined(separator: "\n")
        let recentlyDone = closed.isEmpty ? "(none)" : closed.map(closedListing).joined(separator: "\n")
        return Prompts.render(id: "inbox-scan", [
            "pet": petName, "kind": kind, "inbox": existing, "recentlyDone": recentlyDone, "maxItems": String(maxItems),
            "today": day(today), "textDate": textDate.map(localDay) ?? "an unknown date", "input": input,
        ])
    }

    /// `yyyy-MM-dd` in UTC, the format of the "Today" line and of a due date.
    /// The date of a meeting folder name is local time, so the prompt names the local day.
    private static func localDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func day(_ date: Date) -> String { String(ISO8601DateFormatter().string(from: date).prefix(10)) }

    /// Text older than this adds only items whose due date is still ahead.
    static let oldAfter: TimeInterval = 3 * 86_400

    private static func closedListing(_ item: ClosedSuggestion) -> String {
        let day = ISO8601DateFormatter().string(from: item.closedAt).prefix(10)
        return "- \(item.title) (\(item.kind), \(day)) | link: \(item.url?.absoluteString ?? "none")"
    }

    /// One open item as a prompt line: its id, title, link, due date, notes and sources.
    private static func listing(_ item: TaskSuggestion) -> String {
        let notes = item.shownNotes.replacingOccurrences(of: "\n", with: " ")
        let sources = item.sources.map { source in [source.kind.rawValue, source.label, source.ref, source.url?.absoluteString]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
        return "- \(item.id) | \(item.title) | link: \(item.url?.absoluteString ?? "none") | due: \(item.due ?? "none") | notes: \(notes.isEmpty ? "none" : String(notes.prefix(300))) | sources: \(sources.isEmpty ? "none" : sources.joined(separator: "; "))"
    }

    /// What the agent answered: items to add and information to add to open items.
    package struct Answer: Equatable {
        package var drafts: [TaskSuggestion.Draft] = []
        package var updates: [Update] = []
    }

    package struct Update: Equatable {
        package var id: String
        package var url: URL?
        package var due: String?
        package var notes: String?
    }

    /// The drafts in the agent's answer. Nil when the answer is not the items object.
    package static func parse(_ answer: String) -> [TaskSuggestion.Draft]? { parseAnswer(answer)?.drafts }

    /// Each draft's id comes from its title, so the same commitment seen in a later scan has the same id and is not filed a second time.
    /// An update names an item by id. An answer's "resolves" list is ignored: the scan has no way to resolve an item.
    package static func parseAnswer(_ answer: String) -> Answer? {
        guard let object = ReflectionReading.jsonObject(in: answer),
              ["items", "updates", "resolves"].contains(where: { object[$0] is [[String: Any]] }) else { return nil }
        var result = Answer()
        for item in object["items"] as? [[String: Any]] ?? [] {
            let title = TaskSuggestion.Draft.clean(item["title"] as? String ?? "", limit: TaskSuggestion.Draft.maxTitle, newlines: false)
            guard !title.isEmpty else { continue }
            let notes = TaskSuggestion.Draft.clean(item["notes"] as? String ?? "", limit: TaskSuggestion.Draft.maxNotes, newlines: false)
            let key = "scan:" + ReflectionReading.stamp(ActionItems.normalized(title))
            result.drafts.append(TaskSuggestion.Draft(key: key, title: title, due: due(item["due"]), notes: notes, url: url(item["url"])))
        }
        for update in object["updates"] as? [[String: Any]] ?? [] {
            let id = TaskSuggestion.Draft.clean(update["id"] as? String ?? "", limit: TaskSuggestion.Draft.maxKey, newlines: false)
            guard !id.isEmpty else { continue }
            let notes = TaskSuggestion.Draft.clean(update["notes"] as? String ?? "", limit: TaskSuggestion.Draft.maxNotes, newlines: false)
            let parsed = Update(id: id, url: url(update["url"]), due: due(update["due"]), notes: notes.isEmpty ? nil : notes)
            result.updates.append(parsed)
        }
        return result
    }

    private static func due(_ value: Any?) -> String? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespaces), raw.count == 10, (try? TaskValidator.due(raw)) != nil else { return nil }
        return raw
    }

    private static func url(_ value: Any?) -> URL? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespaces), raw.count <= TaskSuggestion.Draft.maxURL,
              let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return nil }
        return url
    }
}
