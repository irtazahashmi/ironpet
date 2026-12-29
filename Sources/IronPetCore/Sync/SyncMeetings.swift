import Foundation
import IronPetKit

/// Meetings of other devices on the Mac (sync step 7). A merge marks every `meeting` record it touched in `sync_files_pending`
/// (`SyncFiles.mark`), and `apply` writes the merged meeting into a folder under the meetings folder.
///
/// A meeting another device recorded gets a folder with its title, transcript and summary and no audio chunks. Nothing here starts a
/// transcript or a summary: `MeetingProcessingHost` does, for the meetings designated to this Mac that have audio here. A meeting this Mac recorded keeps its
/// files and takes only a title and notes from the log. A deleted meeting's folder goes to the Trash, whichever device recorded it.
///
/// The stamp of each folder written here is kept (`SyncFiles.keep`), and `SyncFiles.meeting` logs only the title of a meeting another
/// device recorded, so a synced meeting never comes back from this Mac as its own change.
package enum SyncedMeetings {
    package struct Result: Equatable {
        /// The ids of the meetings whose folder was written or removed.
        package var changed: [String] = []
        /// The folders that went to the Trash.
        package var removed: [URL] = []
        /// The summaries written into a folder in this pass, for the job host's scan of the meeting's action items.
        package var summaries: [Summary] = []
    }

    package struct Summary: Equatable {
        package var folder: URL
        package var text: String
    }

    /// Writes each meeting another node changed into its folder under `root`. Runs on the caller's thread; the app calls `schedule`.
    ///
    /// Each meeting's mark is dropped before it is read from the log, so a merge that lands while the pass runs marks it again and the
    /// next pass writes it (`ThreadStore.applySynced`).
    @discardableResult
    package static func apply(root: URL, log: SyncFiles? = SyncFiles.shared, discard: (URL) -> Void = trash) -> Result {
        var result = Result()
        guard let log else { return result }
        let node = log.nodeID
        let records = RecordRefs(database: log.database)
        for id in log.pendingIDs(SyncLog.meeting) {
            log.applied(SyncLog.meeting, [id])
            guard let merged = log.merged(SyncLog.meeting, id) else { continue }
            let existing = records.lookup(id).flatMap { $0.kind == .meeting ? root.appendingPathComponent($0.key, isDirectory: true) : nil }
                .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            if merged.deleted {
                // A database Mac keeps the texts in a `meetings` row, which goes too, whether or not the folder is still there.
                var hadRow = false
                if MeetingStore.database != nil, let record = records.lookup(id), record.kind == .meeting {
                    hadRow = MeetingStore.row(id: record.key) != nil
                    log.removing { MeetingStore.delete(id: record.key) }
                }
                guard let existing else {
                    if hadRow { result.changed.append(id) }
                    continue
                }
                discard(existing)
                // The log has the delete already; this drops the folder's stamp.
                log.removed(existing)
                result.removed.append(existing)
                result.changed.append(id)
                continue
            }
            let recorder = merged.value("recorder") as? String
            let recordedHere = recorder == nil || recorder == node
            let folder: URL
            if let existing {
                folder = existing
            } else if !recordedHere, let started = (merged.value("started_at") as? NSNumber)?.doubleValue,
                      let created = create(for: Date(timeIntervalSince1970: started), id: id, root: root, records: records) {
                folder = created
            } else {
                continue
            }
            // A meeting this Mac recorded takes the texts too when another device processed it (`MeetingProcessing`).
            let processedElsewhere = (merged.value(MeetingProcessing.processedByField) as? String).map { $0 != node } ?? false
            writeNotes(id: id, in: folder, log: log)
            if let text = write(merged, in: folder, includingTexts: !recordedHere || processedElsewhere) {
                result.summaries.append(Summary(folder: folder, text: text))
            }
            if recordedHere {
                // The folder may hold a summary this Mac wrote and has not logged yet; keeping its stamp would hide it from the catch-up.
                log.meeting(folder)
            } else {
                log.keep(meeting: folder, id: id)
            }
            result.changed.append(id)
        }
        return result
    }

    /// `apply` on the log's queue, so the first sync of a year of meetings does not write their folders on the main actor. `done` runs
    /// on the main actor afterwards with what changed, when anything did. Calls made while one waits are dropped.
    package static func schedule(root: URL, log: SyncFiles? = SyncFiles.shared, done: @escaping @MainActor (Result) -> Void) {
        log?.scheduleMeetingFiles {
            let result = apply(root: root, log: log)
            guard !result.changed.isEmpty else { return }
            Task { @MainActor in done(result) }
        }
    }

    private static func create(for date: Date, id: String, root: URL, records: RecordRefs) -> URL? {
        let folder = MeetingLibrary.newFolder(for: date, in: root)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // The id is kept where `MeetingIdentity` reads it: the `meetings` table, or the marker file without a database.
            if MeetingStore.database != nil {
                MeetingStore.writeRef(id, in: folder)
            } else {
                try (id + "\n").write(to: folder.appendingPathComponent(MeetingIdentity.markerName), atomically: true, encoding: .utf8)
            }
        } catch {
            NSLog("ironpet: could not create the folder of a synced meeting: \(error.localizedDescription)")
            return nil
        }
        // Registers the id for the folder's name, so the folder is the meeting the log names.
        guard MeetingIdentity.ref(folder: folder, records: records) == id else {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return folder
    }

    /// The notes of another device, for every meeting. Notes this Mac wrote last are left alone: its file is at least as new as the
    /// log, which gets a typed change a moment after the file does. Notes typed here that the log does not have yet are logged first,
    /// so the later of the two edits wins and a change from another device does not overwrite what was just typed.
    package static func writeNotes(id: String, in folder: URL, log: SyncFiles) {
        log.logUnloggedNotes(folder)
        guard let merged = log.merged(SyncLog.meeting, id), merged.fieldNodes[MeetingNotes.field] != log.nodeID,
              let text = merged.value(MeetingNotes.field) as? String else { return }
        if (try? MeetingNotes.save(text, in: folder)) == true { log.keepNotes(folder) }
    }

    /// The title always; the transcript and summary only for a meeting another device recorded or processed. A field no device logged
    /// is left as it is. A `null` title clears the title. A `null` transcript or summary never removes one that is saved: only a
    /// meeting with no text yet is logged with `null`. Returns the summary when this call wrote a new one.
    private static func write(_ merged: SyncFiles.Merged, in folder: URL, includingTexts: Bool) -> String? {
        if merged.fields["title"] != nil {
            let title = (merged.value("title") as? String) ?? ""
            if MeetingSuggestions.title(in: folder) != title.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                try? MeetingSuggestions.setTitle(title, in: folder)
            }
        }
        guard includingTexts else { return nil }
        var summary: String?
        // An empty text is the one an earlier version logged for a meeting it processed; it does not replace a saved one either.
        let saved = (transcript: MeetingStore.readTranscript(folder), summary: MeetingStore.readSummary(folder))
        if let text = merged.value("transcript") as? String, saved.transcript != text, !(text.isEmpty && saved.transcript != nil) {
            try? MeetingStore.writeTranscript(text, in: folder)
        }
        if let text = merged.value("summary") as? String, saved.summary != text, !(text.isEmpty && saved.summary != nil) {
            try? MeetingStore.writeSummary(text, in: folder)
            if !text.isEmpty { summary = text }
        }
        return summary
    }

    /// The Trash, as deleting a meeting here does, so the audio of a meeting this Mac recorded can be got back.
    package static func trash(_ folder: URL) {
        #if canImport(Darwin)
        if (try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)) != nil { return }
        #endif
        try? FileManager.default.removeItem(at: folder)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
