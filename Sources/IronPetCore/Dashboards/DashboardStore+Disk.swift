import Foundation

/// What `DashboardStore` does with the dashboards folder. Everything here is synchronous, takes and returns values, and touches no
/// store state, so the store runs it on a background task and applies the result on the main actor. This file has no main-actor marker
/// on purpose: the main-thread IO guard counts only files that have one.
struct DashboardDisk: Sendable {
    let paths: DashboardPaths

    /// The store's state a scan starts from.
    struct Known: Sendable {
        var dashboards: [Dashboard]
        var stamps: [String: [Date?]]
        var problems: [String: String]
        /// Dashboards the change log missed, with the author of the missed change (nil inside: the user).
        var pendingAuthors: [String: AgentID?]
    }

    struct Scan: Sendable {
        var names: [String] = []
        var list: [Dashboard] = []
        var changed: [String] = []
        /// Valid dashboards whose files changed, for the change log, read from their folders at scan time.
        var toLog: [SyncFiles.DashboardRecord] = []
        /// Authors of dashboards whose log write failed and whose files did not change since: the retry logs the change as theirs.
        var retry: [String: AgentID?] = [:]
        /// Dashboards whose files were looked at again, so their cached storage is stale.
        var touched: [String] = []
        var stamps: [String: [Date?]] = [:]
        var problems: [String: String] = [:]
        /// Dashboards whose folder is gone.
        var gone: [String] = []
    }

    /// The ids of the dashboard folders.
    func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: paths.root.path)) ?? [])
            .filter { DashboardValidator.isID($0) && Self.isDirectory(paths.folder($0)) }.sorted()
    }

    /// The modification dates of a dashboard's three files, as the scan compares them.
    func stamp(_ id: String) -> [Date?] { [paths.manifest(id), paths.script(id), paths.storage(id)].map(Self.modificationDate) }

    /// What the cache of a dashboard's storage compares: the file's modification date and size.
    func storageStamp(_ id: String) -> DashboardStore.StorageStamp {
        let attributes = try? FileManager.default.attributesOfItem(atPath: paths.storage(id).path)
        return .init(modified: attributes?[.modificationDate] as? Date, size: attributes?[.size] as? Int)
    }

    func writeStorage(_ id: String, _ data: Data) throws { try data.write(to: paths.storage(id), options: .atomic) }

    func removeFolder(_ id: String) throws { try FileManager.default.removeItem(at: paths.folder(id)) }

    /// Reads every dashboard folder whose files changed since `known` and returns the new state. Reads only those folders.
    func scan(_ known: Known, force: Bool) -> Scan {
        var scan = Scan()
        scan.stamps = known.stamps
        scan.problems = known.problems
        scan.names = names()
        let names = Set(scan.names)
        var list = known.dashboards
        for gone in known.dashboards.map(\.id) where !names.contains(gone) {
            list.removeAll { $0.id == gone }
            scan.stamps[gone] = nil
            scan.problems[gone] = nil
            scan.gone.append(gone)
            scan.changed.append(gone)
        }
        for id in scan.names {
            let stamp = self.stamp(id)
            let pending = known.pendingAuthors.keys.contains(id)
            guard force || known.stamps[id] != stamp || pending else { continue }
            if pending, known.stamps[id] == stamp, let author = known.pendingAuthors[id] {
                scan.retry[id] = author
                // Only the log missed it: the dashboard itself did not change, so nothing is published.
                if !force {
                    if scan.problems[id] == nil, let current = list.first(where: { $0.id == id }) { scan.toLog.append(record(current)) }
                    continue
                }
            }
            let storageOnly = known.stamps[id].map { $0[0] == stamp[0] && $0[1] == stamp[1] } ?? false
            scan.stamps[id] = stamp
            scan.touched.append(id)
            if storageOnly, let current = list.first(where: { $0.id == id }) {
                if scan.problems[id] == nil { scan.toLog.append(record(current)) }
                scan.changed.append(id)
                continue
            }
            switch read(id) {
            case .success(let dashboard):
                scan.problems[id] = nil
                scan.toLog.append(record(dashboard))
                if let index = list.firstIndex(where: { $0.id == id }) {
                    if list[index] != dashboard { list[index] = dashboard }
                } else {
                    list.append(dashboard)
                }
            case .failure(let message):
                scan.problems[id] = message
            }
            scan.changed.append(id)
        }
        list.sort { $0.id < $1.id }
        scan.list = list
        return scan
    }

    private func record(_ dashboard: Dashboard) -> SyncFiles.DashboardRecord {
        SyncFiles.dashboardRecord(dashboard, root: paths.root)
    }

    enum ReadResult {
        case success(Dashboard)
        case failure(String)
    }

    func read(_ id: String) -> ReadResult {
        guard let manifestData = try? Data(contentsOf: paths.manifest(id)) else { return .failure("manifest.json is missing") }
        let manifest: DashboardManifest
        do { manifest = try JSONDecoder().decode(DashboardManifest.self, from: manifestData) } catch {
            return .failure("manifest.json: \(Self.describe(error))")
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

    static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    static func readApprovals(_ url: URL) -> [String: DashboardApproval] {
        guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([String: DashboardApproval].self, from: data) else { return [:] }
        return list
    }

    static func approvalsData(_ approvals: [String: DashboardApproval]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(approvals)) ?? Data("{}".utf8)
    }

    // MARK: Synced changes

    struct SyncedResult: Sendable {
        /// The records the log held, which the caller marks as applied once the files are looked at again.
        var ids: [String] = []
        /// Dashboards whose manifest or script file was written, or whose storage file was written or removed.
        var rewritten: Set<String> = []
        /// Dashboards whose cached storage is stale.
        var storageChanged: Set<String> = []
        /// Folders removed because the log says the dashboard is deleted.
        var removed: [String] = []
    }

    /// Writes the dashboards another node changed into their folders, from their merged fields in the change log: `manifest.json`,
    /// `main.js` and `storage.json`. A dashboard that does not validate is left as it is. `current` is what the store holds now, and
    /// `skip` the dashboards the store changed here since the fields were read.
    func applySynced(_ pending: [SyncFiles.Merged], current: [Dashboard], skip: Set<String>) -> SyncedResult {
        var result = SyncedResult()
        // A dashboard the store changed here since its merged fields were read keeps its file, and its mark stays for the next round.
        result.ids = pending.map(\.id).filter { !skip.contains($0) }
        for record in pending where DashboardValidator.isID(record.id) && !skip.contains(record.id) {
            do {
                if record.deleted {
                    guard FileManager.default.fileExists(atPath: paths.folder(record.id).path) else { continue }
                    try FileManager.default.removeItem(at: paths.folder(record.id))
                    result.removed.append(record.id)
                } else {
                    try write(record, current: current, into: &result)
                }
            } catch {
                NSLog("ironpet: could not write synced dashboard \(record.id): \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Writes the merged fields of one dashboard over what its folder holds. A field no node logged keeps what the file has.
    private func write(_ record: SyncFiles.Merged, current: [Dashboard], into result: inout SyncedResult) throws {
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
        if current.first(where: { $0.id == id }) != Dashboard(id: id, manifest: decoded, script: script) || manifestData == nil {
            try write(id: id, manifest: decoded, script: script)
            result.rewritten.insert(id)
        }
        switch record.value("storage") {
        case nil: break
        case let object as [String: Any]:
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            if data != (try? Data(contentsOf: paths.storage(id))) {
                try data.write(to: paths.storage(id), options: .atomic)
                result.rewritten.insert(id)
            }
            result.storageChanged.insert(id)
        default:
            result.storageChanged.insert(id)
            if FileManager.default.fileExists(atPath: paths.storage(id).path) {
                try FileManager.default.removeItem(at: paths.storage(id))
                result.rewritten.insert(id)
            }
        }
    }

    func write(id: String, manifest: DashboardManifest, script: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: paths.folder(id), withIntermediateDirectories: true)
        try encoder.encode(manifest).write(to: paths.manifest(id), options: .atomic)
        try Data(script.utf8).write(to: paths.script(id), options: .atomic)
    }
}
