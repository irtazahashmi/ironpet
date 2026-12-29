import Foundation
import IronPetKit

/// What `MeetingLibrary` shows: the meetings newest first, and the suggestions of the meetings that have any.
package struct MeetingList: Sendable, Equatable {
    package var records: [MeetingRecord] = []
    /// The proposed title and speaker names, by meeting id. A meeting with nothing proposed has no entry.
    package var suggestions: [String: MeetingSuggestions] = [:]
}

extension MeetingRecord: Sendable {}

/// The database and folder reads of `MeetingLibrary`. Every method is synchronous and runs only off the main thread, inside the
/// library's background load or its write queue.
struct MeetingDisk: Sendable {
    let root: URL
    let database: Database?

    /// What the change log and the devices say about who recorded each meeting. Read once for a whole load.
    struct Recorders: Sendable {
        var byRef: [String: String] = [:]
        var node: String?
        var devices: SessionDevices?
    }

    /// Builds the whole list: one query for the rows, one listing of the root, one listing of each meeting folder, and the recorders.
    func load(recorders: Recorders?, records recordRefs: RecordRefs?, labels: (@Sendable ([MeetingRecord]) -> [String: ChatDeviceLabel])?,
              elsewhere: (@Sendable ([MeetingRecord]) -> Set<String>)?) -> MeetingList {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var byID: [String: MeetingRecord] = [:]
        var refs: [String: String] = [:]
        var suggestions: [String: MeetingSuggestions] = [:]
        if database != nil {
            for row in MeetingStore.listRows(in: database) {
                byID[row.id] = record(from: row)
                if let ref = Self.meetingRef(row.meetingRef) { refs[row.id] = ref }
                if let json = row.suggestionsJSON, let found = try? JSONDecoder().decode(MeetingSuggestions.self, from: Data(json.utf8)), !found.isEmpty {
                    suggestions[row.id] = found
                }
            }
        }
        for folder in folders {
            let id = folder.lastPathComponent
            guard byID[id] == nil, let record = fileRecord(folder) else { continue }
            byID[id] = record
            if let ref = MeetingIdentity.storedRef(folder: folder) { refs[id] = ref }
            let found = MeetingSuggestions.load(folder)
            if !found.isEmpty { suggestions[id] = found }
        }
        let records = byID.values.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
        let deviceLabels = labels?(records) ?? Self.labels(records, refs: refs, recorders)
        let elsewhereIDs = elsewhere?(records) ?? Self.elsewhere(records, refs: refs, recorders)
        return MeetingList(records: records.map { record in
            var record = record
            record.device = deviceLabels[record.id]
            record.recordedElsewhere = elsewhereIDs.contains(record.id)
            record.hasAudio = record.hasAudio || record.canTranscribeFromFile
            if let recordRefs { record.ref = MeetingIdentity.ref(folder: record.folder, stored: refs[record.id], records: recordRefs) }
            return record
        }, suggestions: suggestions)
    }

    private static func meetingRef(_ text: String?) -> String? {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.flatMap { RecordID.parse($0)?.kind == .meeting ? $0 : nil }
    }

    /// The device that recorded each meeting: the node the change log names, or this Mac for a meeting the log does not name yet.
    private static func labels(_ records: [MeetingRecord], refs: [String: String], _ recorders: Recorders?) -> [String: ChatDeviceLabel] {
        guard let recorders, let devices = recorders.devices else { return [:] }
        var labels: [String: ChatDeviceLabel] = [:]
        for record in records {
            let device = devices.device(refs[record.id].flatMap { recorders.byRef[$0] })
            labels[record.id] = ChatDeviceLabel(name: device.name, symbol: device.symbol)
        }
        return labels
    }

    /// The ids of the meetings another device recorded, from the recorders the change log names.
    private static func elsewhere(_ records: [MeetingRecord], refs: [String: String], _ recorders: Recorders?) -> Set<String> {
        guard let recorders else { return [] }
        return Set(records.compactMap { record in
            refs[record.id].flatMap { recorders.byRef[$0] }.flatMap { $0 != recorders.node ? record.id : nil }
        })
    }

    func record(from row: MeetingStore.ListRow) -> MeetingRecord {
        let folder = root.appendingPathComponent(row.id)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let room = row.isRoom || files.contains { MeetingFolderScan.chunkName($0)?.track == .room }
        return MeetingRecord(
            folder: folder, date: row.date, preview: row.head.flatMap(MeetingLibrary.firstLine) ?? "", hasSummary: row.hasSummary,
            hasTranscript: row.hasTranscript, hasAudio: files.contains { MeetingFolderScan.chunkName($0) != nil }, isRoom: room, title: row.title,
            hasCompressedAudio: files.contains(MacMeetingAudio.fileName),
            audioRemoved: files.contains(MacMeetingAudio.removedName) && !files.contains(MacMeetingAudio.fileName)
                && !files.contains { MeetingFolderScan.chunkName($0) != nil },
            hasChatFiles: files.contains("transcript.md") || files.contains("summary.md")
        )
    }

    /// A folder the database has no row for: the meeting is read from its files.
    func fileRecord(_ folder: URL) -> MeetingRecord? {
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
              let date = MeetingLibrary.date(folderName: folder.lastPathComponent) else { return nil }
        let summary = folder.appendingPathComponent("summary.md"), transcript = folder.appendingPathComponent("transcript.md")
        let hasSummary = FileManager.default.fileExists(atPath: summary.path)
        let hasTranscript = FileManager.default.fileExists(atPath: transcript.path)
        let preview = (hasSummary ? Self.head(of: summary) : hasTranscript ? Self.head(of: transcript) : nil).flatMap(MeetingLibrary.firstLine) ?? ""
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        // A room meeting has `room-NNN.wav` chunks, and its transcript header names the app "Room".
        let room = files.contains { MeetingFolderScan.chunkName($0)?.track == .room }
            || (hasTranscript && MeetingFolderScan.appName(fromTranscript: Self.head(of: transcript)) == AudioApps.roomMeetingName)
        return MeetingRecord(folder: folder, date: date, preview: preview, hasSummary: hasSummary, hasTranscript: hasTranscript,
                             hasAudio: files.contains { MeetingFolderScan.chunkName($0) != nil }, isRoom: room,
                             title: database == nil ? MeetingSuggestions.title(in: folder) : nil, hasCompressedAudio: files.contains(MacMeetingAudio.fileName),
                             audioRemoved: files.contains(MacMeetingAudio.removedName) && !files.contains(MacMeetingAudio.fileName)
                                && !files.contains { MeetingFolderScan.chunkName($0) != nil },
                             hasChatFiles: files.contains("transcript.md") || files.contains("summary.md"))
    }

    /// The first few KB, enough for a preview line, so a long transcript is not read for the list.
    static func head(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4096)).flatMap { String(decoding: $0, as: UTF8.self) }
    }

    /// One meeting from the database row or, with no row, from its folder.
    static func record(_ folder: URL) -> MeetingRecord? {
        guard var record = single(folder) else { return nil }
        // Who recorded the meeting is not known here, so the compressed file counts, as for a meeting recorded on this device.
        record.hasAudio = record.hasAudio || record.canTranscribeFromFile
        return record
    }

    private static func single(_ folder: URL) -> MeetingRecord? {
        let disk = MeetingDisk(root: folder.deletingLastPathComponent(), database: MeetingStore.database)
        guard disk.database != nil, let row = MeetingStore.row(id: folder.lastPathComponent) else { return disk.fileRecord(folder) }
        let text = row.summary ?? row.transcript
        return disk.record(from: MeetingStore.ListRow(
            id: row.id, date: row.date, title: row.title, isRoom: row.isRoom, hasSummary: row.summary != nil, hasTranscript: row.transcript != nil,
            head: text.map { String($0.prefix(MeetingStore.previewLength)) }, meetingRef: row.meetingRef, suggestionsJSON: row.suggestionsJSON))
    }

    // MARK: Writes

    /// Stores the accepted title and uses up the suggested one.
    func acceptTitle(_ title: String, in folder: URL) -> Bool {
        do { try MeetingSuggestions.setTitle(title, in: folder) } catch { return false }
        var left = MeetingSuggestions.load(folder)
        left.title = nil
        left.save(to: folder)
        return true
    }

    enum SpeakerResult: Sendable { case renamed, notSuggested, failed }

    /// Renames a voice in the transcript and the summary, and drops its suggestion.
    func acceptSpeaker(label: String, name: String, in folder: URL) -> SpeakerResult {
        let transcript = MeetingStore.readTranscript(folder) ?? ""
        guard SpeakerRename.hasSpeaker(label, in: transcript) else { return .notSuggested }
        guard SpeakerRename.renameInFolder(folder, from: label, to: name) else { return .failed }
        var left = MeetingSuggestions.load(folder)
        left.speakers[label] = nil
        left.save(to: folder)
        return .renamed
    }

    func dismiss(in folder: URL) { MeetingSuggestions().save(to: folder) }

    /// Moves the folder to the Trash rather than deleting it, so a wrong click can be undone in Finder.
    func delete(id: String, folder: URL) throws {
        let remove = {
            if MeetingStore.database != nil { MeetingStore.delete(id: id) }
            if FileManager.default.fileExists(atPath: folder.path) {
                #if canImport(Darwin)
                try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                #else
                try FileManager.default.removeItem(at: folder)
                #endif
            }
        }
        if let log = SyncFiles.shared { try log.removing(remove) } else { try remove() }
        SyncFiles.shared?.removed(folder)
    }
}
