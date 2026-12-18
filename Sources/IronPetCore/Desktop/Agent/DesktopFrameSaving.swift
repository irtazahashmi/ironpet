import Foundation

/// What a dev build saves of every picture the helper sends to the model, so a black or wrong frame can be looked at afterwards. It is
/// switched on by `IRONPET_SAVE_FRAMES=<folder>`, honoured only by a dev build (`IronPetDevBuild`), and never writes inside a git
/// repository. The folder gets `<task>-<step>-<source>.png` (the picture as sent, after blanking) and a `.json` with the same name.
package struct DesktopFrameRecord: Codable, Equatable {
    package var task: String
    package var step: Int
    package var source: String
    package var capturedAt: Date?
    package var actionEnd: Date?
    package var mean: Double?
    package var windowMean: Double?
    package var paintedShare: Double
    package var painted: String
    package var frontApp: String
    package var blanks: [DesktopFrameFacts.Blank]
    package var screenBlock: String
}

package final class DesktopFrameSaver {
    package static let variable = "IRONPET_SAVE_FRAMES"

    /// The folder to save into, or nil: not a dev build, no variable, a relative path, or a place inside a git repository.
    package static func folder(environment: [String: String], isDev: Bool, fileManager: FileManager = .default) -> URL? {
        guard isDev, let raw = environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines), raw.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        var probe = url
        while probe.path != "/", !probe.path.isEmpty {
            if fileManager.fileExists(atPath: probe.appendingPathComponent(".git").path) { return nil }
            probe.deleteLastPathComponent()
        }
        return url
    }

    package let folder: URL
    /// The PNG bytes of a picture (decoded from the JPEG that was sent). The Mac target supplies it.
    private let png: (DesktopPicture) -> Data?
    private let fileManager: FileManager

    package init(folder: URL, png: @escaping (DesktopPicture) -> Data?, fileManager: FileManager = .default) {
        self.folder = folder
        self.png = png
        self.fileManager = fileManager
    }

    /// Writes the frame and its facts. Returns the file name (without the extension), or nil when nothing could be written.
    package func save(picture: DesktopPicture, facts: DesktopFrameFacts?, screenBlock: String, task: String, step: Int) -> String? {
        let source = facts?.sourceFileName ?? "stream"
        let name = "\(task)-\(String(format: "%03d", step))-\(source)"
        guard let data = png(picture) else { return nil }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            let record = DesktopFrameRecord(task: task, step: step, source: source, capturedAt: facts?.capturedAt, actionEnd: facts?.actionEnd,
                                            mean: facts?.mean, windowMean: facts?.windowMean, paintedShare: facts?.paintedShare ?? 0,
                                            painted: facts?.painted.rawValue ?? "no", frontApp: facts?.app ?? "", blanks: facts?.blanks ?? [],
                                            screenBlock: screenBlock)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
            return name
        } catch {
            return nil
        }
    }
}
