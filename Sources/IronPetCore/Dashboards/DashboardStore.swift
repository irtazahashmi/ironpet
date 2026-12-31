import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// Where dashboards live. `~/.ironpet/dashboards/<id>/` holds `manifest.json`, `main.js` and `storage.json`. The user's decisions about
/// capabilities are in `approvals.json` beside the folders, so a script that rewrites its own folder cannot approve itself.
package struct DashboardPaths {
    package init(root: URL) { self.root = root }

    package var root: URL

    package static let standard = DashboardPaths(root: Paths.root.appendingPathComponent("dashboards"))

    package func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    package func manifest(_ id: String) -> URL { folder(id).appendingPathComponent("manifest.json") }
    package func script(_ id: String) -> URL { folder(id).appendingPathComponent("main.js") }
    package func storage(_ id: String) -> URL { folder(id).appendingPathComponent("storage.json") }
    package var approvals: URL { root.appendingPathComponent("approvals.json") }
}

/// The dashboards on disk, kept in step with their files. A hand edit or an agent's write to a manifest or a script is picked up
/// within two seconds, which is how "editing a dashboard's code reloads it" works. A folder that does not validate is left out and
/// the last good copy of it stays active.
///
/// Each dashboard has its own storage, a JSON object in its folder. Nothing else of IronPet's is stored there.
@MainActor
package final class DashboardStore {
    /// Fires before `dashboards` or a dashboard's storage changes.
    package let changes = ChangeSignal()
    package private(set) var dashboards: [Dashboard] = [] {
        willSet { changes.send() }
    }
    /// Where `dashboards.changed` is published for API clients, with the id of the dashboard.
    package weak var events: APIEventBus?
    /// Per-dashboard signals for the pages that show one dashboard's view.
    package let viewSignals = DashboardViewSignals()
    package let paths: DashboardPaths
    /// Problems found while reading folders, by dashboard id. Shown beside the dashboard.
    package private(set) var problems: [String: String] = [:]

    package static let maxStorageBytes = 256 * 1024

    private var approvals: [String: DashboardApproval] = [:]
    private let disk: DashboardDisk
    /// Counts every change of the state a background scan starts from. A scan that finishes after the count moved is read again.
    private var revision = 0
    /// A file poll scan is running, so the next tick does not queue a second one.
    private var scanning = false
    private var syncing = false
    /// Log writes queued whose result has not been applied here yet.
    private var logsInFlight = 0
    private var syncAgain = false
    /// File jobs and the log writes they queue, in call order. Every change the store makes here goes through it: memory changes at
    /// once, then the job writes the files and queues their log entry.
    private let ops = BackgroundFiles.shared
    /// Jobs queued whose result has not been applied here yet. A scan that finishes meanwhile is dropped.
    private var pendingOps = 0
    /// Counts the changes made here to each dashboard. A synced write skips a dashboard changed since it read the merged fields.
    private var edits: [String: Int] = [:]
    /// What the jobs and log writes report back, taken up on the main actor in the order it arrived.
    private let outbox = Outbox()

    private final class Outbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [@MainActor (DashboardStore) -> Void] = []
        func push(_ item: @escaping @MainActor (DashboardStore) -> Void) { lock.lock(); items.append(item); lock.unlock() }
        func take() -> [@MainActor (DashboardStore) -> Void] { lock.lock(); defer { lock.unlock() }; let all = items; items = []; return all }
    }

    private func drain() {
        for item in outbox.take() { item(self) }
    }
    /// Storage saves queued per dashboard whose file is not written yet. The cached storage is the truth meanwhile.
    private var storageSaves: [String: Int] = [:]
    private var stamps: [String: [Date?]] = [:]
    /// Dashboards the change log missed, with the author of the missed change (nil inside: the user). The next reload logs them,
    /// even when their files did not change, as that author's while the files are still the ones logged.
    private var pendingAuthors: [String: AgentID?] = [:]
    /// The last log write failed, so a delete may be missing: the next reload logs the deletes even when nothing changed.
    private var deletesPending = false
    /// Deletes by the store that the change log missed, with their author (nil inside: the user).
    private var missedDeletes: [String: AgentID?] = [:]
    /// The file poll. Its interval is 2 s times `PowerState.multiplier`.
    private var poll: RepeatingJob?

    /// The delay before the next file poll, nil when the store does not watch the files.
    package var pollInterval: TimeInterval? { poll?.interval }

    /// Ends the file poll, as `AutomationStore.stopWatching`.
    package func stopWatching() {
        poll?.stop()
        poll = nil
    }

    package init(paths: DashboardPaths = .standard, watch: Bool = true, power: PowerState? = nil, clock: JobClock? = nil) {
        self.paths = paths
        disk = DashboardDisk(paths: paths)
        approvals = DashboardDisk.readApprovals(paths.approvals)
        reload(force: true)
        assignHosts()
        if watch {
            poll = RepeatingJob(BackgroundJobs.dashboardPoll, power: power, clock: clock) { [weak self] in
                guard let self else { return }
                Task { await self.reloadInBackground() }
            }
            poll?.start()
        }
    }

    // MARK: Hosts

    /// This device's node id, the host of the dashboards it creates. Nil until the change log is open (`SyncFiles.shared`), and in
    /// tests that do not open one. Tests replace it.
    package var node: String? {
        get { nodeOverride ?? SyncFiles.shared?.nodeID }
        set { nodeOverride = newValue }
    }

    private var nodeOverride: String?

    /// The dashboards this device runs: hosted here, or not hosted yet.
    package var runningHere: [Dashboard] { dashboards.filter { $0.manifest.runs(on: node) } }

    /// Gives every dashboard without a host one: the Mac that logged its latest view, else the Mac that wrote it first, else this Mac.
    /// The choice goes to the change log like any manifest edit, so every Mac reads the same host. Does nothing without a node id.
    package func assignHosts() {
        guard let node else { return }
        for dashboard in dashboards where dashboard.manifest.host == nil {
            var manifest = dashboard.manifest
            let log = SyncFiles.shared
            manifest.host = log?.viewNode(dashboard.id) ?? log?.merged(SyncLog.dashboard, dashboard.id)?.firstNode ?? node
            do { try update(dashboard.id, manifest: manifest, agent: .default) } catch {
                NSLog("ironpet: could not give dashboard \(dashboard.id) a host: \(error.localizedDescription)")
            }
        }
    }

    /// Moves a dashboard to the device `node`. This device stops running it when it is another device, and the change goes to the
    /// change log like any other edit. Nothing in `storage.json` moves: the new host starts from the copy it holds.
    package func setHost(_ id: String, _ node: String, agent: AgentID? = nil) throws {
        guard let current = dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        if let problem = AutomationValidator.hostProblem(node) { throw APIError.invalid(problem) }
        guard current.manifest.host != node else { return }
        var manifest = current.manifest
        manifest.host = node
        try update(id, manifest: manifest, agent: agent)
    }

    // MARK: Reading

    package func dashboard(_ id: String) -> Dashboard? { dashboards.first { $0.id == id } }

    /// Reads every dashboard folder whose files changed since the last look, and logs what changed in the change log as the user's.
    /// The reading happens on the calling thread. The change log is written on its own queue, never here.
    package func reload(force: Bool = false) {
        // The files are read as the jobs left them.
        ops.waitForPendingWrites()
        drain()
        apply(disk.scan(known(), force: force), force: force)
    }

    /// `reload` with the reading done on a background task, which is what the file poll runs. A reload still running skips this one.
    package func reloadInBackground() async {
        guard !scanning, pendingOps == 0 else { return }
        scanning = true
        defer { scanning = false }
        await scanInBackground(force: false)
    }

    private func known() -> DashboardDisk.Known {
        DashboardDisk.Known(dashboards: dashboards, stamps: stamps, problems: problems, pendingAuthors: pendingAuthors)
    }

    /// Scans on a background task and applies the result here. A result computed before a change to the store's state is dropped and
    /// computed again, so a stale scan never overwrites a newer change.
    @discardableResult
    private func scanInBackground(force: Bool) async -> Bool {
        let disk = disk
        for _ in 0..<3 {
            let started = revision
            let state = known()
            let scan = await Task.detached(priority: .utility) { disk.scan(state, force: force) }.value
            // A change made here while the scan ran, or a job still writing, makes what the scan read old.
            if started == revision, pendingOps == 0 {
                apply(scan, force: force)
                return true
            }
        }
        return false
    }

    private func apply(_ scan: DashboardDisk.Scan, force: Bool) {
        revision += 1
        stamps = scan.stamps
        problems = scan.problems
        for id in scan.touched { storageCache[id] = nil }
        for gone in scan.gone {
            storageCache[gone] = nil
            // A folder removed by hand must not leave approvals for a later dashboard that reuses the id.
            if approvals[gone] != nil {
                approvals[gone] = nil
                writeApprovals()
            }
        }
        let listChanged = Set(scan.list.map(\.id)) != Set(dashboards.map(\.id))
        if scan.list != dashboards { dashboards = scan.list } else if !scan.changed.isEmpty { changes.send() }
        if listChanged { viewSignals.sendAll() } else { for id in scan.changed { viewSignals.send(id) } }
        for id in scan.changed { events?.publish(.dashboardsChanged, id: id) }
        if force || !scan.changed.isEmpty || !scan.toLog.isEmpty || deletesPending {
            let names = Set(scan.names), retry = scan.retry, missed = missedDeletes
            logChanges(scan.toLog, present: names, author: { id in
                if let author = retry[id] { return author }
                // A folder edited by hand since the failed write is the user's; a missed delete keeps the author of the delete.
                return names.contains(id) ? nil : missed[id] ?? nil
            })
        }
    }

    /// Queues the log of `list` and of the delete of every logged dashboard whose folder is gone. `author` gives who changed each
    /// dashboard, a deleted one included; nil is the user. Without a change log (`SyncFiles.shared` unset) nothing is logged. The log
    /// is written on the database's write queue, in call order. When it fails, the next reload logs again.
    private func logChanges(_ list: [SyncFiles.DashboardRecord], present: Set<String>, author: @escaping @Sendable (String) -> AgentID?) {
        guard let log = SyncFiles.shared else { return }
        let ids = Set(list.map(\.id))
        logsInFlight += 1
        log.enqueueDashboards(list, root: paths.root, present: present, agent: author) { [weak self] logged in
            Task { @MainActor in self?.logged(logged, ids: ids, present: present, author: author) }
        }
    }

    private func logged(_ success: Bool, ids: Set<String>, present: Set<String>, author: (String) -> AgentID?, deleted: String? = nil) {
        revision += 1
        logsInFlight -= 1
        if success {
            pendingAuthors = pendingAuthors.filter { present.contains($0.key) && !ids.contains($0.key) }
            deletesPending = false
            missedDeletes = [:]
        } else {
            for id in ids { pendingAuthors[id] = .some(author(id)) }
            if let deleted, !present.contains(deleted) { missedDeletes[deleted] = .some(author(deleted)) }
            deletesPending = true
        }
    }

    // MARK: Writing

    /// Writes a new dashboard. `id` must be free. Nothing is approved: a dashboard that declares capabilities waits for the user.
    /// `agent` made the change and is logged with it; nil is the user. The same holds for the other writes. The dashboard is in memory
    /// when this returns. Its files and log entry follow on the store's writer, in call order.
    @discardableResult
    package func create(id: String, manifest: DashboardManifest, script: String, agent: AgentID? = .default) throws -> Dashboard {
        guard DashboardValidator.isID(id) else { throw APIError.invalid("id must be lowercase letters, digits and dashes, up to 40 characters") }
        guard dashboard(id) == nil, problems[id] == nil else { throw APIError.conflict("a dashboard with id \(id) exists") }
        if let problem = DashboardValidator.problem(manifest: manifest, script: script) { throw APIError.invalid(problem) }
        // A missed delete of the same id is logged first, so the new dashboard does not continue the old record.
        if deletesPending { reload() }
        var manifest = manifest
        if manifest.host == nil { manifest.host = node }
        let created = Dashboard(id: id, manifest: manifest, script: script)
        dashboards = (dashboards + [created]).sorted { $0.id < $1.id }
        storageCache[id] = nil
        publish([id], listChanged: true)
        enqueue(id, agent: agent, dashboard: created) { try $0.write(id: id, manifest: manifest, script: script) }
        return created
    }

    /// Replaces the manifest, the script or both. A new capability in the manifest waits for the user.
    package func update(_ id: String, manifest: DashboardManifest? = nil, script: String? = nil, agent: AgentID? = .default) throws {
        guard let current = dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        var newManifest = manifest ?? current.manifest
        let newScript = script ?? current.script
        // A manifest that leaves the host out keeps the host the dashboard has. Only `setHost` moves it.
        if newManifest.host == nil { newManifest.host = current.manifest.host }
        if let problem = DashboardValidator.problem(manifest: newManifest, script: newScript) { throw APIError.invalid(problem) }
        logMissed(id)
        let updated = Dashboard(id: id, manifest: newManifest, script: newScript)
        let manifestToWrite = newManifest
        if let index = dashboards.firstIndex(where: { $0.id == id }), dashboards[index] != updated { dashboards[index] = updated }
        publish([id], listChanged: false)
        enqueue(id, agent: agent, dashboard: updated) { try $0.write(id: id, manifest: manifestToWrite, script: newScript) }
    }

    /// Removes the folder, with its storage, and the user's decisions about it.
    package func delete(_ id: String, agent: AgentID? = .default) throws {
        guard DashboardValidator.isID(id) else { throw APIError.invalid("bad id") }
        guard dashboard(id) != nil || problems[id] != nil else { throw APIError.notFound("no dashboard \(id)") }
        logMissed(id)
        dashboards.removeAll { $0.id == id }
        stamps[id] = nil
        storageCache[id] = nil
        problems[id] = nil
        approvals[id] = nil
        writeApprovals()
        publish([id], listChanged: true)
        enqueue(id, agent: agent, dashboard: nil, deleted: true) { try $0.removeFolder(id) }
    }

    /// Logs a change to `id` that the change log missed before the store writes over it, so the new write does not take it over.
    private func logMissed(_ id: String) {
        if pendingAuthors.keys.contains(id) { reload() }
    }

    private func publish(_ ids: [String], listChanged: Bool) {
        revision += 1
        if listChanged { viewSignals.sendAll() } else { for id in ids { viewSignals.send(id) } }
        for id in ids { events?.publish(.dashboardsChanged, id: id) }
    }

    /// Queues the files of one change to `id` and the log entry that follows them. `dashboard` is what the folder holds afterwards,
    /// nil when the folder is gone. The log entry reads the folder when the job runs, so it holds what the job wrote. Jobs run in call
    /// order, and the log writes they queue commit in the same order.
    private func enqueue(_ id: String, agent: AgentID?, dashboard: Dashboard?, deleted: Bool = false, storage: Bool = false,
                         work: @escaping @Sendable (DashboardDisk) throws -> Void) {
        revision += 1
        edits[id, default: 0] += 1
        pendingOps += 1
        if storage { storageSaves[id, default: 0] += 1 }
        let disk = disk, log = SyncFiles.shared, missed = missedDeletes, outbox = outbox
        if log != nil { logsInFlight += 1 }
        ops.run { [weak self] in
            do { try work(disk) } catch { NSLog("ironpet: could not write dashboard \(id): \(error.localizedDescription)") }
            if let log {
                let present = Set(disk.names())
                let records = dashboard.map { [SyncFiles.dashboardRecord($0, root: disk.paths.root)] } ?? []
                let author: @Sendable (String) -> AgentID? = { other in
                    if other == id { return agent }
                    return present.contains(other) ? nil : missed[other] ?? nil
                }
                log.enqueueDashboards(records, root: disk.paths.root, present: present, agent: author) { logged in
                    outbox.push { $0.logged(logged, ids: Set(records.map(\.id)), present: present, author: author, deleted: deleted ? id : nil) }
                    Task { @MainActor in self?.drain() }
                }
            }
            let stamp = deleted ? nil : disk.stamp(id)
            let storageStamp = storage ? disk.storageStamp(id) : nil
            outbox.push { $0.finished(id, stamp: stamp, storage: storageStamp) }
            Task { @MainActor in self?.drain() }
        }
    }

    /// A job finished: the files of `id` are as the store holds them, so the next scan finds nothing new to read.
    private func finished(_ id: String, stamp: [Date?]?, storage: StorageStamp?) {
        pendingOps -= 1
        revision += 1
        if let stamp, dashboards.contains(where: { $0.id == id }) { stamps[id] = stamp }
        if storage != nil, let saves = storageSaves[id] {
            if saves <= 1 {
                storageSaves[id] = nil
                storageCache[id]?.stamp = storage
            } else {
                storageSaves[id] = saves - 1
            }
        }
    }

    /// Blocks until every file job queued here has run and the log writes they queued have committed. For tests that read files and
    /// the log right after a change, and not for code that runs on the main thread of the app. The jobs' results reach the store at
    /// its next suspension.
    package func flush() {
        ops.waitForPendingWrites()
        SyncFiles.shared?.database.waitForPendingWrites()
        drain()
    }

    /// Returns when every change queued here is on disk, its log entry is written and its result is applied. For tests and for a quit.
    package func waitForWrites() async {
        await ops.pendingWritesFinished()
        await waitForLog()
        drain()
        while pendingOps > 0 { await Task.yield(); drain() }
    }

    // MARK: Synced changes

    /// Writes the dashboards another node changed into their folders, from their merged fields in the change log
    /// (`SyncFiles.pending`): `manifest.json`, `main.js` and `storage.json`. The files then hold what the log holds, so the reload
    /// that reads them logs nothing. A delete removes the folder. `approvals.json` is this device's and is never written from another
    /// node: a capability the manifest gains this way is undecided until the user approves it here. A dashboard that does not
    /// validate is left as it is. The reads, writes and log calls run on background tasks, and the writes on the store's writer, behind
    /// the changes made here before. A dashboard changed here after its merged fields were read is left for the next round. A call made
    /// while another runs asks that one to go through the log once more.
    package func applySynced() async {
        guard let log = SyncFiles.shared else { return }
        guard !syncing else {
            syncAgain = true
            return
        }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            await applySyncedOnce(log)
        } while syncAgain
    }

    /// `applySynced` from code that cannot wait for it, such as a push that finished.
    package func scheduleSynced() {
        Task { await applySynced() }
    }

    /// Returns when every log write queued so far has finished and its result is applied.
    package func waitForLog() async {
        await SyncFiles.shared?.database.pendingWritesFinished()
        drain()
        while logsInFlight > 0 { await Task.yield(); drain() }
    }

    /// Runs once on the main actor after `applySynced` read the merged fields and before it queues the files. Tests make a change here
    /// to see that the merged fields do not overwrite it.
    package var beforeSyncedWrite: (() -> Void)?

    private func applySyncedOnce(_ log: SyncFiles) async {
        await waitForWrites()
        // Hand edits the log has not seen are logged first, so the merged fields below include them and the files are not written over
        // them. A scan that kept going stale did not log them: go through the log again.
        guard await scanInBackground(force: false) else {
            syncAgain = true
            return
        }
        await waitForLog()
        let seenEdits = edits
        let (pending, seen) = await Task.detached(priority: .utility) { () -> ([SyncFiles.Merged], [String: [String: String]]) in
            // The versions are read before the merged fields. A push landing between the two reads is then in the fields but not in
            // `seen`, so its mark is kept. In the other order it would be in `seen` only, and its mark would be dropped unapplied.
            let seen = log.foreignVersions(SyncLog.dashboard, log.pendingIDs(SyncLog.dashboard))
            return (log.pending(SyncLog.dashboard), seen)
        }.value
        guard !pending.isEmpty else { return }
        beforeSyncedWrite?()
        beforeSyncedWrite = nil
        let disk = disk, current = dashboards
        // The check and the queueing happen together on the main actor, so no change made here can fall between them.
        let skip = Set(pending.map(\.id).filter { edits[$0, default: 0] != seenEdits[$0, default: 0] })
        revision += 1
        pendingOps += 1
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<DashboardDisk.SyncedResult, Never>) in
            ops.run { continuation.resume(returning: disk.applySynced(pending, current: current, skip: skip)) }
        }
        pendingOps -= 1
        revision += 1
        for id in result.rewritten { stamps[id] = nil }
        for id in result.storageChanged { storageCache[id] = nil }
        var dropped = false
        for id in result.removed where approvals.removeValue(forKey: id) != nil { dropped = true }
        if dropped { writeApprovals() }
        // A scan that went stale again (a local change or a log result landed meanwhile) did not show the written files in memory:
        // go through the log once more, which scans first, rather than wait for the next poll.
        if !(await scanInBackground(force: false)) { syncAgain = true }
        log.enqueueApplied(SyncLog.dashboard, seen: seen.filter { result.ids.contains($0.key) })
        if !skip.isEmpty { syncAgain = true }
        await assignHostsInBackground(log)
    }

    /// `assignHosts` with the change log read on a background task. The edits that set the hosts run here.
    private func assignHostsInBackground(_ log: SyncFiles) async {
        let missing = dashboards.filter { $0.manifest.host == nil }.map(\.id)
        guard !missing.isEmpty else { return }
        let override = nodeOverride
        let hosts: [String: String] = await Task.detached(priority: .utility) {
            guard let node = override ?? log.nodeID else { return [:] }
            return Dictionary(uniqueKeysWithValues: missing.map { id in
                (id, log.viewNode(id) ?? log.merged(SyncLog.dashboard, id)?.firstNode ?? node)
            })
        }.value
        for id in missing.sorted() {
            guard let host = hosts[id], var manifest = dashboard(id)?.manifest, manifest.host == nil else { continue }
            manifest.host = host
            do { try update(id, manifest: manifest, agent: .default) } catch {
                NSLog("ironpet: could not give dashboard \(id) a host: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Storage

    /// The dashboard's saved state. Empty when it has none or the file is damaged.
    package func data(_ id: String) -> [String: Any] { snapshot(id).data }

    /// The saved state with a version that changes whenever `storage.json` does. The parsed state is kept per dashboard and used again
    /// while the file's modification date and size are the ones it was read at, so a hand edit, a synced write and the store's own
    /// writes all show up without a second read of an unchanged file.
    package func snapshot(_ id: String) -> (data: [String: Any], version: Int) {
        // A save whose file is not written yet is the truth, and the file says nothing about it.
        if let cached = storageCache[id], storageSaves[id] != nil { return (cached.data, cached.version) }
        let url = paths.storage(id)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let stamp = StorageStamp(modified: attributes?[.modificationDate] as? Date, size: attributes?[.size] as? Int)
        if let cached = storageCache[id], cached.stamp == stamp { return (cached.data, cached.version) }
        storageReads += 1
        var object: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { object = parsed }
        nextStorageVersion += 1
        storageCache[id] = CachedStorage(stamp: stamp, data: object, version: nextStorageVersion)
        return (object, nextStorageVersion)
    }

    /// How many times `storage.json` was read. Tests use it to see that an unchanged file is not read again.
    package private(set) var storageReads = 0
    private var nextStorageVersion = 0
    private var storageCache: [String: CachedStorage] = [:]

    struct StorageStamp: Equatable {
        var modified: Date?
        var size: Int?
    }

    private struct CachedStorage {
        var stamp: StorageStamp?
        var data: [String: Any]
        var version: Int
    }

    /// Replaces the saved state.
    package func setData(_ id: String, _ value: [String: Any], agent: AgentID? = .default) throws {
        guard dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        guard JSONSerialization.isValidJSONObject(value) else { throw APIError.invalid("the data is not JSON") }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard data.count <= Self.maxStorageBytes else { throw APIError.invalid("the data is larger than \(Self.maxStorageBytes / 1024) KiB") }
        let current = snapshot(id).data
        guard JSONSerialization.isValidJSONObject(current), data != (try? JSONSerialization.data(withJSONObject: current, options: [.sortedKeys])) else { return }
        logMissed(id)
        // Memory holds the new state at once, as the file will have it after a round trip.
        nextStorageVersion += 1
        let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? value
        storageCache[id] = CachedStorage(stamp: nil, data: stored, version: nextStorageVersion)
        changes.send()
        publish([id], listChanged: false)
        enqueue(id, agent: agent, dashboard: dashboard(id), storage: true) { try $0.writeStorage(id, data) }
    }

    /// Sets the keys in `patch` on the saved state. A key whose value is null is removed. Returns the new state.
    @discardableResult
    package func merge(_ id: String, _ patch: [String: Any], agent: AgentID? = .default) throws -> [String: Any] {
        var state = data(id)
        for (key, value) in patch {
            if value is NSNull { state[key] = nil } else { state[key] = value }
        }
        try setData(id, state, agent: agent)
        return state
    }

    // MARK: Approval

    /// What the dashboard declares that the user has not decided on yet.
    package func undecided(_ id: String) -> Set<String> {
        guard let dashboard = dashboard(id) else { return [] }
        let decision = approvals[id] ?? DashboardApproval()
        return dashboard.manifest.capabilities.tokens.subtracting(decision.approved).subtracting(decision.denied)
    }

    /// Whether the user was ever asked about this dashboard. False for a new one, which is what makes the sheet read "Add dashboard".
    package func wasDecided(_ id: String) -> Bool { approvals[id] != nil }

    /// Whether the user refused something this dashboard declares.
    package func hasDenied(_ id: String) -> Bool {
        guard let dashboard = dashboard(id) else { return false }
        return !dashboard.manifest.capabilities.tokens.intersection(approvals[id]?.denied ?? []).isEmpty
    }

    /// Forgets every decision on the dashboard, so it asks again as a new one does. The script stops running what it needs until the
    /// user approves.
    package func resetApproval(_ id: String) throws {
        guard dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        approvals[id] = nil
        writeApprovals()
        changes.send()
        viewSignals.send(id)
        events?.publish(.dashboardsChanged, id: id)
    }

    /// What a script may do: declared and approved. A capability a script gains by an edit is not in it until the user approves it.
    package func allowed(_ id: String) -> Set<String> {
        guard let dashboard = dashboard(id) else { return [] }
        return dashboard.manifest.capabilities.tokens.intersection(approvals[id]?.approved ?? [])
    }

    /// Refuses a decision made on a list the dashboard no longer asks for, such as a phone that showed the list before an edit widened it.
    private func requireCurrent(_ id: String, _ tokens: Set<String>?) throws {
        guard let tokens, tokens != undecided(id) else { return }
        throw APIError.conflict("the request for \(id) changed. Look at it again before deciding.")
    }

    /// Approves everything the dashboard declares now. With `tokens`, the list the caller showed the user, it approves exactly that
    /// list, and nothing is approved when it is not what is undecided now. A capability denied earlier stays denied.
    package func approve(_ id: String, tokens: Set<String>? = nil) throws {
        guard let dashboard = dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        try requireCurrent(id, tokens)
        var decision = approvals[id] ?? DashboardApproval()
        decision.approved.formUnion(tokens ?? dashboard.manifest.capabilities.tokens)
        decision.denied.subtract(decision.approved)
        approvals[id] = decision
        writeApprovals()
        changes.send()
        viewSignals.send(id)
        events?.publish(.dashboardsChanged, id: id)
    }

    /// Declares and approves one command line or host that a click was refused for. Everything else the dashboard declares keeps
    /// its current decision, so this never approves another undecided capability.
    package func allow(_ id: String, _ need: DashboardClickError.Need) throws {
        guard let dashboard = dashboard(id) else { throw APIError.notFound("no dashboard \(id)") }
        var manifest = dashboard.manifest
        switch need.kind {
        case .run: if !manifest.capabilities.run.contains(need.value) { manifest.capabilities.run.append(need.value) }
        case .network: if !manifest.capabilities.network.map({ $0.lowercased() }).contains(need.value) { manifest.capabilities.network.append(need.value) }
        }
        try update(id, manifest: manifest, agent: nil)
        var decision = approvals[id] ?? DashboardApproval()
        decision.approved.insert(need.token)
        decision.denied.remove(need.token)
        approvals[id] = decision
        writeApprovals()
        changes.send()
        viewSignals.send(id)
        events?.publish(.dashboardsChanged, id: id)
    }

    /// Refuses what is undecided. The script keeps what was approved before, and the refused capabilities stay off.
    package func deny(_ id: String, tokens: Set<String>? = nil) throws {
        guard dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        try requireCurrent(id, tokens)
        var decision = approvals[id] ?? DashboardApproval()
        decision.denied.formUnion(undecided(id))
        approvals[id] = decision
        writeApprovals()
        changes.send()
        viewSignals.send(id)
        events?.publish(.dashboardsChanged, id: id)
    }

    /// The approvals go to the file on the background writer, in call order. Memory holds them at once.
    private func writeApprovals() {
        BackgroundFiles.shared.write(DashboardDisk.approvalsData(approvals), to: paths.approvals)
    }
}

#if canImport(Combine)
extension DashboardStore: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
