import Foundation
import IronPetKit

/// A meeting's public id. The id lives in the `meetings` table when database storage is active (or in `meeting.id`
/// in file-only test mode), so the folder's name stays the meeting's own key.
package enum MeetingIdentity {
    package static let markerName = "meeting.id"

    /// The id in the folder's marker, without assigning one. Nil for a meeting no log has seen.
    package static func storedRef(folder: URL) -> String? {
        if MeetingStore.database != nil {
            let text = MeetingStore.readRef(folder)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.flatMap { RecordID.parse($0)?.kind == .meeting ? $0 : nil }
        }
        let text = (try? String(contentsOf: folder.appendingPathComponent(markerName), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.flatMap { RecordID.parse($0)?.kind == .meeting ? $0 : nil }
    }

    /// The id of the meeting in `folder`. The first read assigns one and writes the marker; a marker that names a meeting id is
    /// adopted, and when the database already has a different id for that folder, the database's id wins and the marker follows it.
    package static func ref(folder: URL, records: RecordRefs) -> String? {
        let marker = folder.appendingPathComponent(markerName)
        let stored: String?
        if MeetingStore.database != nil {
            stored = MeetingStore.readRef(folder)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stored = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ref(folder: folder, stored: stored, records: records)
    }

    /// `ref(folder:records:)` for a caller that already read the stored id, such as the meeting list's one query.
    package static func ref(folder: URL, stored: String?, records: RecordRefs) -> String? {
        let key = folder.lastPathComponent
        let marker = folder.appendingPathComponent(markerName)
        let ref: String?
        if let stored, RecordID.parse(stored)?.kind == .meeting {
            ref = records.adopt(stored, .meeting, key)
        } else {
            ref = records.ref(.meeting, key)
        }
        if let ref, ref != stored {
            if MeetingStore.database != nil {
                MeetingStore.writeRef(ref, in: folder)
            } else {
                try? (ref + "\n").write(to: marker, atomically: true, encoding: .utf8)
            }
        }
        return ref
    }
}
