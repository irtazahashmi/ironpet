import Foundation
import IronPetKit

/// The `.unfinished` file in a meeting folder. The recorder writes it when a recording starts and removes it when the meeting is done, so
/// a folder that still has it after a quit or a crash is one the app never finished. The launch sweep (`MeetingsAPI.finishUnfinished`)
/// makes the transcript and summary that are missing. The file is a dotfile, which no scan of chunk, transcript or summary names reads.
package enum MeetingUnfinished {
    package static let fileName = ".unfinished"

    /// What a marked folder still needs.
    package enum Work: Equatable {
        /// Transcribe every saved chunk again, then summarise.
        case full
        /// The transcript is complete: only the summary is missing.
        case summaryOnly
    }

    private static func marker(_ folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    package static func mark(_ folder: URL) {
        FileManager.default.createFile(atPath: marker(folder).path, contents: Data())
    }

    package static func clear(_ folder: URL) {
        try? FileManager.default.removeItem(at: marker(folder))
    }

    package static func isMarked(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(folder).path)
    }

    /// The work a folder needs, or nil when it is not marked or has nothing left to make. A saved summary is never replaced, and a
    /// finished transcript is never transcribed again. Reads files, so call it off the main thread.
    package static func work(for folder: URL) -> Work? {
        guard isMarked(folder), !MeetingStore.hasSummary(folder) else { return nil }
        return MeetingAudioCompaction.isFinished(folder) ? .summaryOnly : .full
    }

    /// The marked folders under `root`, oldest first. Reads files, so call it off the main thread.
    package static func markedFolders(in root: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return folders.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && isMarked($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
