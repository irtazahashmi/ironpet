import Foundation

/// How long a device keeps the audio of a meeting (sync step 7d). The meeting, its transcript and its summary stay; only the audio goes.
/// The choice is logged as a `settings` record, so it syncs to every device, and each device applies it to its own audio.
public enum KeepRecordings: String, CaseIterable, Identifiable, Sendable {
    case week = "7"
    case month = "30"
    case quarter = "90"
    case forever

    public static let `default`: KeepRecordings = .month

    static let group = "meetings"
    static let field = "keep_recordings"

    public var id: String { rawValue }

    public var days: Int? { Int(rawValue) }

    /// The age, in seconds from the start of a meeting, after which its audio goes. Nil keeps it for ever.
    public var maxAge: TimeInterval? { days.map { TimeInterval($0) * 86400 } }

    public var label: String { days.map { "\($0) days" } ?? "Forever" }

    /// Whether audio of a meeting that started at `start` has outlived the limit.
    public func expired(startedAt start: Date, now: Date) -> Bool {
        maxAge.map { now.timeIntervalSince(start) > $0 } ?? false
    }

    /// The setting as the log holds it after the merge, so a change another device made counts as soon as it synced. The default when no
    /// device chose one, or when the value is one this version does not know.
    package static func current(_ db: Database.Connection) -> KeepRecordings {
        let rows = (try? db.rows("SELECT value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ?",
                                 [SyncLog.settings, group, field])) ?? []
        guard let json = rows.first?.first as? String, let text = SyncLog.value(json) as? String else { return .default }
        return KeepRecordings(rawValue: text) ?? .default
    }

    package static func current(in database: Database) -> KeepRecordings {
        (try? database.read { current($0) }) ?? .default
    }

    /// Logs the choice. Does nothing when it is the one already in the log.
    package static func set(_ value: KeepRecordings, in database: Database, now: Date = Date()) {
        do {
            try database.write { db in
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.settings, id: group, fields: [(field, value.rawValue)]), agent: nil, now: now)
            }
        } catch {
            NSLog("ironpet: could not log the Keep recordings setting for sync: \(error.localizedDescription)")
        }
    }
}

extension StandaloneDatabase {
    /// The Keep recordings setting, as this phone and the devices it synced with last chose it.
    public var keepRecordings: KeepRecordings {
        get { KeepRecordings.current(in: database) }
        set { KeepRecordings.set(newValue, in: database) }
    }
}

/// Audio a device can delete once it is older than the Keep recordings limit. The Mac keeps the compressed file in a meeting folder, and the
/// WAV chunks until the meeting is transcribed; the phone keeps one compressed file per meeting.
public protocol MeetingAudioExpiring: MeetingAudioStorage {
    /// Meetings whose audio is stored here and that are processed, which means they have a transcript. A meeting still waiting for its
    /// transcript is never listed, whatever its age, since the audio is what the transcript is made from.
    func expirable() -> [MeetingAudioItem]
    /// Deletes the audio of a meeting and notes that it was removed, so the meeting can say so.
    func removeAudio(ref: String)
}

public enum MeetingAudioCleanup {
    /// Deletes the audio of every listed meeting that started more than `keep` ago. Returns the meetings it deleted audio of.
    @discardableResult
    public static func run(_ storage: any MeetingAudioExpiring, keep: KeepRecordings, now: Date = Date()) -> [String] {
        guard keep.maxAge != nil else { return [] }
        let expired = storage.expirable().filter { keep.expired(startedAt: $0.startedAt, now: now) }
        for item in expired { storage.removeAudio(ref: item.ref) }
        return expired.map(\.ref)
    }
}
