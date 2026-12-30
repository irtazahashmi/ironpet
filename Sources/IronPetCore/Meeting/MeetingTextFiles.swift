import Foundation
import IronPetKit

/// Files for the saved text of a meeting, so Open transcript, Open summary and Open in chat have something to open or attach.
/// With the texts in the database there is no `transcript.md` or `summary.md` in the meeting folder, and none is written there:
/// the copies go into a new folder under the attachments directory. Without a database the folder's own files are returned.
package enum MeetingTextFiles {
    package enum Kind: CaseIterable {
        case transcript, summary

        package var fileName: String {
            switch self {
            case .transcript: "transcript.md"
            case .summary: "summary.md"
            }
        }
    }

    /// The files of `kinds` that exist for the meeting in `folder`, in the order of `kinds`. A text that does not exist gives no file.
    package static func files(for folder: URL, kinds: [Kind], into directory: URL) -> [URL] {
        guard MeetingStore.database != nil else {
            return kinds.map { folder.appendingPathComponent($0.fileName) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        let texts: [(Kind, String)] = kinds.compactMap { kind in
            let text = switch kind {
            case .transcript: MeetingStore.readTranscript(folder)
            case .summary: MeetingStore.readSummary(folder)
            }
            return text.map { (kind, $0) }
        }
        guard !texts.isEmpty else { return [] }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let copyFolder = directory.appendingPathComponent("\(stamp)-\(UUID().uuidString.prefix(6))")
        var written: [URL] = []
        do {
            try FileManager.default.createDirectory(at: copyFolder, withIntermediateDirectories: true)
            for (kind, text) in texts {
                let url = copyFolder.appendingPathComponent(kind.fileName)
                try text.write(to: url, atomically: true, encoding: .utf8)
                written.append(url)
            }
        } catch {
            NSLog("ironpet: could not copy the meeting text for \(folder.lastPathComponent): \(error)")
        }
        FolderFileIntake.prune(directory)
        return written
    }
}
