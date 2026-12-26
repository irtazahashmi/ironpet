import Foundation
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

    package init(paths: DashboardPaths = .standard, watch: Bool = true, power: PowerState? = nil, clock: JobClock? = nil) {
        self.paths = paths
        approvals = Self.readApprovals(paths.approvals)
        reload(force: true)
        assignHosts()
        if watch {
            poll = RepeatingJob(BackgroundJobs.dashboardPoll, power: power, clock: clock) { [weak self] in self?.reload() }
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
    package func reload(force: Bool = false) { reload(force: force, write: nil) }

    /// `write` is the dashboard the store just wrote and the agent that wrote it, which the change log records instead of the user.
    private func reload(force: Bool, write: (id: String, agent: AgentID?, storageOnly: Bool)?) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: paths.root.path)) ?? [])
            .filter { DashboardValidator.isID($0) && Self.isDirectory(paths.folder($0)) }.sorted()
        var list = dashboards
        var changed: [String] = []
        // Valid dashboards whose files changed, for the change log. A folder that does not validate is logged once it does.
        var toLog: [Dashboard] = []
        // Authors of dashboards whose log write failed and whose files did not change since: the retry logs the change as theirs.
        var retry: [String: AgentID?] = [:]
        for gone in dashboards.map(\.id) where !names.contains(gone) {
            list.removeAll { $0.id == gone }
            stamps[gone] = nil
            storageCache[gone] = nil
            problems[gone] = nil
            // A folder removed by hand must not leave approvals for a later dashboard that reuses the id.
            if approvals[gone] != nil {
                approvals[gone] = nil
                try? writeApprovals()
            }
            changed.append(gone)
        }
        for id in names {
            let stamp = [paths.manifest(id), paths.script(id), paths.storage(id)].map(Self.modificationDate)
            let pending = pendingAuthors.keys.contains(id)
            // Windows NTFS timestamps tick every ~15.6 ms, so a write right after an earlier one can keep the same stamp.
            let wroteThis = write?.id == id
            guard force || wroteThis || stamps[id] != stamp || pending else { continue }
            if pending, !wroteThis, stamps[id] == stamp, let author = pendingAuthors[id] {
                retry[id] = author
                // Only the log missed it: the dashboard itself did not change, so nothing is published.
                if !force {
                    if problems[id] == nil, let current = list.first(where: { $0.id == id }) { toLog.append(current) }
                    continue
                }
            }
            let storageOnly = wroteThis ? (write?.storageOnly ?? false) : (stamps[id].map { $0[0] == stamp[0] && $0[1] == stamp[1] } ?? false)
            stamps[id] = stamp
            storageCache[id] = nil
            if storageOnly, let current = list.first(where: { $0.id == id }) {
                if problems[id] == nil { toLog.append(current) }
                changed.append(id)
                continue
            }
            switch Self.read(paths, id) {
            case .success(let dashboard):
                problems[id] = nil
                toLog.append(dashboard)
                if let index = list.firstIndex(where: { $0.id == id }) {
                    if list[index] != dashboard { list[index] = dashboard }
                } else {
                    list.append(dashboard)
                }
            case .failure(let message):
                problems[id] = message
            }
            changed.append(id)
        }
        list.sort { $0.id < $1.id }
        let listChanged = Set(list.map(\.id)) != Set(dashboards.map(\.id))
        if list != dashboards { dashboards = list } else if !changed.isEmpty { changes.send() }
        if listChanged { viewSignals.sendAll() } else { for id in changed { viewSignals.send(id) } }
        for id in changed { events?.publish(.dashboardsChanged, id: id) }
        if force || !changed.isEmpty || !toLog.isEmpty || deletesPending {
            logChanges(toLog, present: Set(names), author: { id in
                if let write, write.id == id { return write.agent }
                if let author = retry[id] { return author }
                // A folder edited by hand since the failed write is the user's; a missed delete keeps the author of the delete.
                return names.contains(id) ? nil : self.missedDeletes[id] ?? nil
            }, write: write.map { ($0.id, $0.agent) })
        }
    }

    /// Logs `list` and the delete of every logged dashboard whose folder is gone. `author` gives who changed each dashboard, a deleted
    /// one included; nil is the user. Without a change log (`SyncFiles.shared` unset) nothing is logged.
    private func logChanges(_ list: [Dashboard], present: Set<String>, author: (String) -> AgentID?, write: (id: String, agent: AgentID?)?) {
        guard let log = SyncFiles.shared else { return }
        let ids = Set(list.map(\.id))
        if log.dashboards(list, root: paths.root, present: present, agent: author) {
            pendingAuthors = pendingAuthors.filter { present.contains($0.key) && !ids.contains($0.key) }
            deletesPending = false
            missedDeletes = [:]
        } else {
            for id in ids { pendingAuthors[id] = .some(author(id)) }
            if let write, !present.contains(write.id) { missedDeletes[write.id] = .some(write.agent) }
            deletesPending = true
        }
    }

    private enum ReadResult {
        case success(Dashboard)
        case failure(String)
    }

    private static func read(_ paths: DashboardPaths, _ id: String) -> ReadResult {
        guard let manifestData = try? Data(contentsOf: paths.manifest(id)) else { return .failure("manifest.json is missing") }
        let manifest: DashboardManifest
        do { manifest = try JSONDecoder().decode(DashboardManifest.self, from: manifestData) } catch {
            return .failure("manifest.json: \(describe(error))")
        }
        let script = (try? String(contentsOf: paths.script(id), encoding: .utf8)) ?? ""
        if let problem = DashboardValidator.problem(manifest: manifest, script: script) { return .failure(problem) }
        return .success(Dashboard(id: id, manifest: manifest, script: script))
    }

    private static func describe(_ error: Error) -> String {
        if case DecodingError.keyNotFound(let key, _) = error { return "\"\(key.stringValue)\" is missing" }
        if case DecodingError.dataCorrupted = error { return "it is not valid JSON" }
        return "it does not match the format"
    }

    // MARK: Writing

    /// Writes a new dashboard. `id` must be free. Nothing is approved: a dashboard that declares capabilities waits for the user.
    /// `agent` made the change and is logged with it; nil is the user. The same holds for the other writes.
    @discardableResult
    package func create(id: String, manifest: DashboardManifest, script: String, agent: AgentID? = .default) throws -> Dashboard {
        guard DashboardValidator.isID(id) else { throw APIError.invalid("id must be lowercase letters, digits and dashes, up to 40 characters") }
        guard dashboard(id) == nil, !FileManager.default.fileExists(atPath: paths.folder(id).path) else { throw APIError.conflict("a dashboard with id \(id) exists") }
        if let problem = DashboardValidator.problem(manifest: manifest, script: script) { throw APIError.invalid(problem) }
        // A missed delete of the same id is logged first, so the new dashboard does not continue the old record.
        if deletesPending { reload() }
        var manifest = manifest
        if manifest.host == nil { manifest.host = node }
        try write(id: id, manifest: manifest, script: script)
        reload(force: false, write: (id, agent, false))
        guard let created = dashboard(id) else { throw APIError.failed("the dashboard could not be read back") }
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
        try write(id: id, manifest: newManifest, script: newScript)
        reload(force: false, write: (id, agent, false))
    }

    /// Removes the folder, with its storage, and the user's decisions about it.
    package func delete(_ id: String, agent: AgentID? = .default) throws {
        guard dashboard(id) != nil || FileManager.default.fileExists(atPath: paths.folder(id).path) else { throw APIError.notFound("no dashboard \(id)") }
        guard DashboardValidator.isID(id) else { throw APIError.invalid("bad id") }
        logMissed(id)
        try FileManager.default.removeItem(at: paths.folder(id))
        approvals[id] = nil
        try? writeApprovals()
        reload(force: false, write: (id, agent, false))
    }

    /// Logs a change to `id` that the change log missed before the store writes over it, so the new write does not take it over.
    private func logMissed(_ id: String) {
        if pendingAuthors.keys.contains(id) { reload() }
    }

    private func write(id: String, manifest: DashboardManifest, script: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: paths.folder(id), withIntermediateDirectories: true)
        try encoder.encode(manifest).write(to: paths.manifest(id), options: .atomic)
        try Data(script.utf8).write(to: paths.script(id), options: .atomic)
    }

    // MARK: Synced changes

    /// Writes the dashboards another node changed into their folders, from their merged fields in the change log
    /// (`SyncFiles.pending`): `manifest.json`, `main.js` and `storage.json`. The files then hold what the log holds, so the reload
    /// that reads them logs nothing. A delete removes the folder. `approvals.json` is this device's and is never written from another
    /// node: a capability the manifest gains this way is undecided until the user approves it here. A dashboard that does not
    /// validate is left as it is.
    package func applySynced() {
        guard let log = SyncFiles.shared else { return }
        let pending = log.pending(SyncLog.dashboard)
        guard !pending.isEmpty else { return }
        // Hand edits the log has not seen are logged first, so they merge with what came in instead of being written over.
        reload()
        for record in pending where DashboardValidator.isID(record.id) {
            do {
                if record.deleted {
                    guard FileManager.default.fileExists(atPath: paths.folder(record.id).path) else { continue }
                    try FileManager.default.removeItem(at: paths.folder(record.id))
                    if approvals.removeValue(forKey: record.id) != nil { try? writeApprovals() }
                } else {
                    try write(record)
                }
            } catch {
                NSLog("ironpet: could not write synced dashboard \(record.id): \(error.localizedDescription)")
            }
        }
        reload()
        log.applied(SyncLog.dashboard, pending.map(\.id))
        assignHosts()
    }

    /// Writes the merged fields of one dashboard over what its folder holds. A field no node logged keeps what the file has.
    private func write(_ record: SyncFiles.Merged) throws {
        let id = record.id
        let manifestData = try? Data(contentsOf: paths.manifest(id))
        var manifest = manifestData.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        for field in SyncFiles.manifestFields {
            guard let value = record.value(field) else { continue }
            manifest[field] = value is NSNull ? nil : value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: manifest),
              let decoded = try? JSONDecoder().decode(DashboardManifest.self, from: data) else { return }
        let script = record.value("script").map { $0 as? String ?? "" } ?? (try? String(contentsOf: paths.script(id), encoding: .utf8)) ?? ""
        if let problem = DashboardValidator.problem(manifest: decoded, script: script) {
            // A new one whose fields have not all arrived yet is written when the rest of them do.
            if manifestData != nil { NSLog("ironpet: synced dashboard \(id) does not validate: \(problem)") }
            return
        }
        if dashboard(id) != Dashboard(id: id, manifest: decoded, script: script) || manifestData == nil {
            try write(id: id, manifest: decoded, script: script)
            stamps[id] = nil
        }
        switch record.value("storage") {
        case nil: break
        case let object as [String: Any]:
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            if data != (try? Data(contentsOf: paths.storage(id))) {
                try data.write(to: paths.storage(id), options: .atomic)
                stamps[id] = nil
            }
            storageCache[id] = nil
        default:
            storageCache[id] = nil
            if FileManager.default.fileExists(atPath: paths.storage(id).path) {
                try FileManager.default.removeItem(at: paths.storage(id))
                stamps[id] = nil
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

    private struct StorageStamp: Equatable {
        var modified: Date?
        var size: Int?
    }

    private struct CachedStorage {
        var stamp: StorageStamp
        var data: [String: Any]
        var version: Int
    }

    /// Replaces the saved state.
    package func setData(_ id: String, _ value: [String: Any], agent: AgentID? = .default) throws {
        guard dashboard(id) != nil else { throw APIError.notFound("no dashboard \(id)") }
        guard JSONSerialization.isValidJSONObject(value) else { throw APIError.invalid("the data is not JSON") }
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard data.count <= Self.maxStorageBytes else { throw APIError.invalid("the data is larger than \(Self.maxStorageBytes / 1024) KiB") }
        guard data != (try? Data(contentsOf: paths.storage(id))) else { return }
        logMissed(id)
        try data.write(to: paths.storage(id), options: .atomic)
        storageCache[id] = nil
        reload(force: false, write: (id, agent, true))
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
        try writeApprovals()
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
        try writeApprovals()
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
        try writeApprovals()
        changes.send()
        viewSignals.send(id)
        events?.publish(.dashboardsChanged, id: id)
    }

    private func writeApprovals() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try encoder.encode(approvals).write(to: paths.approvals, options: .atomic)
    }

    private static func readApprovals(_ url: URL) -> [String: DashboardApproval] {
        guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([String: DashboardApproval].self, from: data) else { return [:] }
        return list
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

#if canImport(Combine)
extension DashboardStore: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
