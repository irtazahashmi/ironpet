import Foundation
import IronPetKit

/// How long a meeting on the Mac ran, for the change log: the Mac keeps no record of it, so it is read from the folder.
package enum MeetingDuration {
    /// The length of the longer audio track, from the chunk files' sizes, so no file is read. A meeting whose audio is gone gets the
    /// time of the last line of its transcript after the start in its header. Nil when neither says.
    package static func of(folder: URL) -> TimeInterval? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var seconds: [MeetingTrack: TimeInterval] = [:]
        for name in names {
            guard let (track, _) = MeetingFolderScan.chunkName(name),
                  let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.size] as? NSNumber else { continue }
            seconds[track, default: 0] += Double(max(0, size.intValue - 44)) / Double(WAV.sampleRate * 2)
        }
        if let longest = seconds.values.max(), longest > 0 { return longest.rounded() }
        guard let text = try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8) else { return nil }
        return fromTranscript(text)
    }

    /// `# Meeting 2026-11-14 14:00 (Zoom)` and lines that start `[14:02:10]`. A meeting that crosses midnight adds a day.
    static func fromTranscript(_ text: String) -> TimeInterval? {
        let lines = text.components(separatedBy: "\n")
        guard let header = lines.first, header.hasPrefix("# Meeting "), let start = minutes(header.dropFirst("# Meeting ".count).split(separator: " ").dropFirst().first),
              let last = lines.last(where: { $0.hasPrefix("[") }), let end = seconds(last.dropFirst().prefix(8)) else { return nil }
        var length = end - start * 60
        if length < 0 { length += 86400 }
        return length
    }

    private static func minutes(_ text: Substring?) -> TimeInterval? {
        let parts = (text ?? "").split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
    }

    private static func seconds(_ text: Substring) -> TimeInterval? {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        return parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : nil
    }
}
