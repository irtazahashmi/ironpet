import Foundation

/// Which device transcribes and summarises a meeting, and the marker that says it was done (sync step 7e).
///
/// The rule: a meeting is processed by the job host (`JobHost`), as read when the host looks, so a host change moves a meeting that still
/// waits. A phone set to "On this iPhone" never leaves a waiting meeting: it saves the finished one, which carries the marker.
///
/// One field of the `meeting` record carries the marker:
/// - `processed_by` is the node that claimed the meeting. It is logged before the work starts and cleared when the work fails, so
///   the merge's last-writer-wins decides between two devices that claim at the same time: the loser sees another node in the field
///   and drops its result (`finish`).
///
/// Every function here takes the change log of the device that calls it. Nothing starts a job by itself.
public enum MeetingProcessing {
    package static let processedByField = "processed_by"

    /// What a meeting needs now, as one device sees it.
    public enum Need: Equatable, Sendable {
        /// Another device or this one finished it (or claimed it and is working).
        case done
        /// This device should process it, once it has the audio.
        case here
        /// The device `node` should process it. This device waits.
        case waiting(forNode: String)
    }

    /// What a meeting needs from the point of view of `node`.
    public static func need(processedBy: String?, jobHost: String?, node: String) -> Need {
        if let processedBy, !processedBy.isEmpty { return .done }
        guard let target = jobHost else { return .done }
        return target == node ? .here : .waiting(forNode: target)
    }

    // MARK: Reading

    /// The merged `recorder` and `processed_by` of a meeting, and whether it is deleted or has no fields yet.
    package struct Fields: Equatable {
        package var recorder: String?
        package var processedBy: String?
        /// The log holds a transcript. A meeting from before this step has one and no `processed_by`, and is done.
        package var hasTranscript = false
    }

    package static func fields(_ db: Database.Connection, ref: String) throws -> Fields? {
        guard try SyncLog.version(db, SyncLog.meeting, ref, "") == nil else { return nil }
        var fields = Fields()
        var seen = false
        for row in try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ?", [SyncLog.meeting, ref]) {
            guard let field = row[0] as? String, let json = row[1] as? String else { continue }
            seen = true
            let value = SyncLog.value(json) as? String
            switch field {
            case "recorder": fields.recorder = value
            case processedByField: fields.processedBy = value
            case "transcript": fields.hasTranscript = !(value ?? "").isEmpty
            default: break
            }
        }
        return seen ? fields : nil
    }

    /// The refs of the meetings `node` should process now: not deleted, not claimed, designated to `node`, and with audio here.
    package static func pending(_ db: Database.Connection, node: String, jobHost: String?, hasAudio: (String) -> Bool) throws -> [String] {
        var refs: [String] = []
        for row in try db.rows("SELECT DISTINCT record_id FROM sync_versions WHERE record_type = ? ORDER BY record_id", [SyncLog.meeting]) {
            guard let ref = row[0] as? String, let fields = try fields(db, ref: ref) else { continue }
            // A claim this node holds without a transcript is a run that was cut short (the app quit), so it is taken up again.
            let unfinished = fields.processedBy == node
            if !fields.hasTranscript, unfinished || need(processedBy: fields.processedBy, jobHost: jobHost, node: node) == .here, hasAudio(ref) {
                refs.append(ref)
            }
        }
        return refs
    }

    // MARK: Claiming

    /// Claims the meeting for `node`. True when this node holds the claim after the write: it was free, or this node already held it
    /// (a retry after a crash). False when another node holds it.
    @discardableResult
    package static func claim(_ db: Database.Connection, ref: String, node: String, now: Date = Date()) throws -> Bool {
        guard let current = try fields(db, ref: ref) else { return false }
        if let held = current.processedBy, !held.isEmpty { return held == node }
        // Text without a marker is a meeting from before this step, or one whose marker has not synced yet. Nothing to claim.
        if current.hasTranscript { return false }
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [(processedByField, node)]), agent: nil, now: now)
        return true
    }

    /// Whether `node` still holds the claim, after a merge may have replaced it.
    package static func holds(_ db: Database.Connection, ref: String, node: String) throws -> Bool {
        try fields(db, ref: ref)?.processedBy == node
    }

    /// Gives the claim up after a failure, so the next pass (here or on the host) tries again. Does nothing when another node holds it.
    package static func release(_ db: Database.Connection, ref: String, node: String, now: Date = Date()) throws {
        guard try holds(db, ref: ref, node: node) else { return }
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [(processedByField, nil)]), agent: nil, now: now)
    }

    /// What a finished job produced.
    public struct Output: Equatable, Sendable {
        public var transcript: String
        public var summary: String?
        public init(transcript: String, summary: String?) { self.transcript = transcript; self.summary = summary }
    }

    /// Logs the transcript and summary when `node` still holds the claim. False, and nothing logged, when the merge gave the claim to
    /// another node while this one worked.
    @discardableResult
    package static func finish(_ db: Database.Connection, ref: String, node: String, output: Output, now: Date = Date()) throws -> Bool {
        guard try holds(db, ref: ref, node: node) else { return false }
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: ref,
                                             fields: [("transcript", output.transcript), ("summary", output.summary)]), agent: nil, now: now)
        return true
    }
}

/// Runs the meetings designated to this device, one at a time, with the work injected: the Mac adapter transcribes the synced audio, the
/// phone adapter runs its own pipeline. Both log through `MeetingProcessing`, so a meeting is processed once across devices.
package final class MeetingProcessingHost: @unchecked Sendable { // `failures` is touched only under `lock`; the rest is set at init.
    private let database: Database
    private let node: @Sendable () -> String?
    private let jobHost: @Sendable () -> String?
    private let hasAudio: @Sendable (String) -> Bool
    private let process: @Sendable (String) async throws -> MeetingProcessing.Output
    private let persist: @Sendable (String, MeetingProcessing.Output) -> Void
    private let lock = NSLock()
    private var failures: [String: Date] = [:]
    /// A meeting that failed is not tried again for this long, so a missing model does not write a claim to the log on every pass.
    package static let retryDelay: TimeInterval = 600

    /// `jobHost` is read on every pass, so a host change applies to the next one. `persist` writes the result where this device keeps
    /// meetings (the Mac folder), after the claim was confirmed and the result logged.
    package init(database: Database, node: @escaping @Sendable () -> String?, jobHost: @escaping @Sendable () -> String?,
                hasAudio: @escaping @Sendable (String) -> Bool,
                process: @escaping @Sendable (String) async throws -> MeetingProcessing.Output,
                persist: @escaping @Sendable (String, MeetingProcessing.Output) -> Void = { _, _ in }) {
        self.database = database; self.node = node; self.jobHost = jobHost; self.hasAudio = hasAudio; self.process = process; self.persist = persist
    }

    /// The refs this pass finished.
    @discardableResult
    package func runPending() async -> [String] {
        guard let node = node() else { return [] }
        let host = jobHost()
        let refs = (try? database.read { try MeetingProcessing.pending($0, node: node, jobHost: host, hasAudio: hasAudio) }) ?? []
        var finished: [String] = []
        for ref in refs {
            if let failed = lock.withLock({ failures[ref] }), Date().timeIntervalSince(failed) < Self.retryDelay { continue }
            guard (try? database.write { try MeetingProcessing.claim($0, ref: ref, node: node) }) == true else { continue }
            do {
                let output = try await process(ref)
                let logged = try database.write { try MeetingProcessing.finish($0, ref: ref, node: node, output: output) }
                if logged {
                    persist(ref, output)
                    finished.append(ref)
                }
            } catch {
                NSLog("ironpet: processing a meeting failed: \(error.localizedDescription)")
                lock.withLock { failures[ref] = Date() }
                try? database.write { try MeetingProcessing.release($0, ref: ref, node: node) }
            }
        }
        return finished
    }
}
