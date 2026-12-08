import Foundation

/// The compressed audio of the meetings on the standalone phone (sync step 7c): `<directory>/<meeting ref>.m4a`. The phone keeps the file
/// it made from its own recordings, since the WAV chunks go once the meeting is transcribed, and the file it received from the device that
/// recorded the meeting. The Keep recordings setting ages these files out, and `<ref>.removed` notes that it did.
public final class PhoneMeetingAudio: MeetingAudioExpiring, @unchecked Sendable {
    private let directory: URL
    private let database: Database

    public init(directory: URL, database: StandaloneDatabase) {
        self.directory = directory
        self.database = database.database
    }

    /// Where the audio of a meeting is, whether or not it is there yet.
    public func url(ref: String) -> URL { directory.appendingPathComponent("\(ref).m4a") }

    public func hasAudio(ref: String) -> Bool { FileManager.default.fileExists(atPath: url(ref: ref).path) }

    public func wanted() -> [MeetingAudioItem] {
        meetings().filter { $0.recorder != nil && $0.recorder != $0.node && !hasAudio(ref: $0.item.ref) }.map(\.item)
    }

    public func offered() -> [MeetingAudioItem] {
        meetings().filter { $0.recorder == $0.node && hasAudio(ref: $0.item.ref) }.map(\.item)
    }

    public func destination(ref: String) -> URL { url(ref: ref) }

    public func file(ref: String) async throws -> URL? { hasAudio(ref: ref) ? url(ref: ref) : nil }

    public func hasPushed(ref: String, peer: String) -> Bool { MeetingAudioMarkers(file: marker(ref)).has(peer) }
    public func markPushed(ref: String, peer: String) { MeetingAudioMarkers(file: marker(ref)).add(peer) }

    /// Keeps the file of a meeting this phone recorded, made from the chunks of its recording in order.
    public func keep(ref: String, chunks: [URL], using encoder: any MeetingAudioEncoding) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoder.encode(groups: chunks.map { [$0] }, to: url(ref: ref))
        // The file is not worth a place in a backup: it can be fetched again from the device that has it.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var file = url(ref: ref)
        try? file.setResourceValues(excluded)
    }

    /// The Keep recordings limit removed this meeting's audio from the phone.
    public func wasRemoved(ref: String) -> Bool { FileManager.default.fileExists(atPath: removedMarker(ref).path) && !hasAudio(ref: ref) }

    /// Meetings that have a transcript (lines made here, or the text another device logged) and whose audio is stored here.
    public func expirable() -> [MeetingAudioItem] {
        let rows = (try? database.read { db in
            try db.rows("SELECT ref, started_at FROM standalone_meetings WHERE ref IS NOT NULL AND (lines <> '[]' OR COALESCE(transcript, '') <> '')")
        }) ?? []
        return rows.compactMap { row in
            guard let ref = row[0] as? String, RecordIDShape.isMeeting(ref), let started = row[1] as? Double, hasAudio(ref: ref) else { return nil }
            return MeetingAudioItem(ref: ref, startedAt: Date(timeIntervalSince1970: started))
        }
    }

    /// Deletes the audio of a meeting and leaves a marker, so the meeting says its recording was removed.
    public func removeAudio(ref: String) {
        try? FileManager.default.removeItem(at: url(ref: ref))
        try? FileManager.default.removeItem(at: marker(ref))
        try? FileManager.default.removeItem(at: MeetingAudioReceiver.part(of: url(ref: ref)))
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data().write(to: removedMarker(ref))
    }

    /// Removes a meeting's audio with the meeting.
    public func remove(ref: String) {
        try? FileManager.default.removeItem(at: removedMarker(ref))
        try? FileManager.default.removeItem(at: url(ref: ref))
        try? FileManager.default.removeItem(at: marker(ref))
        try? FileManager.default.removeItem(at: MeetingAudioReceiver.part(of: url(ref: ref)))
    }

    private func removedMarker(_ ref: String) -> URL { directory.appendingPathComponent("\(ref).removed") }

    private func marker(_ ref: String) -> URL { directory.appendingPathComponent("\(ref).pushed") }

    private struct Row {
        var item: MeetingAudioItem
        var recorder: String?
        var node: String?
    }

    private func meetings() -> [Row] {
        (try? database.read { db in
            let node = NodeIdentity.nodeID(db)
            return try db.rows("SELECT ref, started_at, recorder FROM standalone_meetings WHERE ref IS NOT NULL").compactMap { row in
                guard let ref = row[0] as? String, RecordIDShape.isMeeting(ref), let started = row[1] as? Double else { return nil }
                return Row(item: MeetingAudioItem(ref: ref, startedAt: Date(timeIntervalSince1970: started)), recorder: row[2] as? String, node: node)
            }
        }) ?? []
    }
}

/// A meeting's `meeting_` id is the name of its audio file, so an id that could name another path is not one.
enum RecordIDShape {
    static func isMeeting(_ ref: String) -> Bool {
        ref.hasPrefix("meeting_") && ref.count > 8 && ref.dropFirst(8).allSatisfy { $0.isLetter || $0.isNumber }
    }
}
