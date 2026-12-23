import Foundation

/// What the helper saves of every picture it sends to the model, so a black or wrong frame can be looked at afterwards. It is off unless
/// `desktopControl.saveFramesFolder` names a folder or the environment variable `IRONPET_SAVE_FRAMES=<folder>` is set (the variable
/// wins). It works in any build, takes only an absolute path (a leading `~` counts), and never writes inside a git repository. The folder
/// gets `<task>-<step>-<source>.png` (the picture as sent, after blanking) and a `.json` with the same name. At most 500 frames are kept,
/// and frames older than 7 days are deleted, so the option cannot fill the disk.
/// The facts of one drag check, saved with the frame that follows it.
package struct DesktopDragDetail: Codable, Equatable {
    package var boxX: Double
    package var boxY: Double
    package var boxWidth: Double
    package var boxHeight: Double
    /// "changed", "no effect" or "cannot tell".
    package var verdict: String
    package var changedShare: Double?
    package var changedPixels: Int?
    package var visibleShare: Double?
    package var points: Int
    package var beforeAt: Date?
    package var afterAt: Date?
    package var upAt: Date?

    package init(box: DesktopRect, verdict: String, changedShare: Double?, changedPixels: Int?, visibleShare: Double?, points: Int,
                 beforeAt: Date?, afterAt: Date?, upAt: Date?) {
        self.boxX = box.x
        self.boxY = box.y
        self.boxWidth = box.width
        self.boxHeight = box.height
        self.verdict = verdict
        self.changedShare = changedShare
        self.changedPixels = changedPixels
        self.visibleShare = visibleShare
        self.points = points
        self.beforeAt = beforeAt
        self.afterAt = afterAt
        self.upAt = upAt
    }
}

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
    /// Windows of ironpet itself that were left out of the blanks.
    package var ownWindowsSkipped: Int = 0
    /// What the check after the last drag found, for a frame taken after a drag.
    package var dragCheck: String?
    /// What the check measured: the path box, the verdict, the changed share and the capture times.
    package var dragDetail: DesktopDragDetail?
    /// The app the last pixel click was aimed at, for a frame taken after one.
    package var clickOwner: String?
    /// The ironpet windows drawn into the picture as grey boxes, in picture pixels.
    package var covered: [DesktopCoveredBox] = []
    /// The working region of this step (part AY), when the model kept one.
    package var region: DesktopRegionFacts?
    /// The picture's size, scale, limit and tiles (part AZ).
    package var picture: DesktopPictureFacts?
    /// The effort level of the request this picture goes with (part BA) and why it is that level: picker, model, clamped, refused_done or at_max.
    /// Never a model name or a key.
    package var effort: String?
    package var effortSource: String?
    package var screenBlock: String
}

package final class DesktopFrameSaver {
    package static let variable = "IRONPET_SAVE_FRAMES"

    package static let maxFrames = 500
    package static let maxAge: TimeInterval = 7 * 24 * 3600

    /// The folder to save into, or nil: nothing set, a relative path, or a place inside a git repository. The variable wins when it is
    /// set, even when its value is not usable: then nothing is saved, and the setting is not used instead.
    package static func folder(setting: String, environment: [String: String], fileManager: FileManager = .default) -> URL? {
        let variableValue = environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = variableValue.isEmpty ? setting.trimmingCharacters(in: .whitespacesAndNewlines) : variableValue
        let path = raw.hasPrefix("~") ? (raw as NSString).expandingTildeInPath : raw
        guard isAbsolute(path) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var probe = url
        // Stop at the volume root. Some Foundation versions give "/.." as the parent of "/", so a parent that is
        // not strictly shorter ends the walk, and the count bounds it in any case.
        for _ in 0..<256 {
            if fileManager.fileExists(atPath: probe.appendingPathComponent(".git").path) { return nil }
            let parent = probe.deletingLastPathComponent()
            if probe.path == "/" || parent.path.count >= probe.path.count { break }
            probe = parent
        }
        return url
    }

    /// A path that starts at the root of a volume. On Windows that is a drive letter or a leading slash or backslash.
    private static func isAbsolute(_ path: String) -> Bool {
        if path.hasPrefix("/") { return true }
        #if os(Windows)
        if path.hasPrefix("\\") { return true }
        let chars = Array(path)
        if chars.count >= 3, chars[0].isLetter, chars[1] == ":", chars[2] == "/" || chars[2] == "\\" { return true }
        #endif
        return false
    }

    package let folder: URL
    /// The PNG bytes of a picture (decoded from the JPEG that was sent). The Mac target supplies it.
    private let png: (DesktopPicture) -> Data?
    private let fileManager: FileManager
    private let now: () -> Date
    private let limit: Int
    private let age: TimeInterval

    /// Deletes frames that are too old or too many as soon as it is made, which is at launch or when the setting turns on.
    package init(folder: URL, png: @escaping (DesktopPicture) -> Data?, fileManager: FileManager = .default, now: @escaping () -> Date = Date.init,
                 maxFrames: Int = DesktopFrameSaver.maxFrames, maxAge: TimeInterval = DesktopFrameSaver.maxAge) {
        self.folder = folder
        self.png = png
        self.fileManager = fileManager
        self.now = now
        self.limit = maxFrames
        self.age = maxAge
        prune()
    }

    /// Deletes frames older than the age limit, then the oldest ones past the count limit. A frame is its `.png` and its `.json`.
    package func prune() {
        guard let urls = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var frames: [String: Date] = [:]
        for url in urls where ["png", "json"].contains(url.pathExtension) {
            let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            var name = url.deletingPathExtension().lastPathComponent
            // The region picture belongs to its frame and goes with it.
            if name.hasSuffix("-region") { name = String(name.dropLast("-region".count)) }
            if let tile = name.range(of: #"-tile\d+$"#, options: .regularExpression) { name = String(name[..<tile.lowerBound]) }
            // Only files this saver names are touched, so a folder with other files in it keeps them.
            guard name.range(of: #"^\d{8}-\d{6}-\d{3}-[a-z-]+$"#, options: .regularExpression) != nil else { continue }
            frames[name] = max(frames[name] ?? .distantPast, stamp)
        }
        let cutoff = now().addingTimeInterval(-age)
        var doomed = Set(frames.filter { $0.value < cutoff }.keys)
        let kept = frames.filter { !doomed.contains($0.key) }.sorted { $0.value < $1.value }
        if kept.count > limit { doomed.formUnion(kept.prefix(kept.count - limit).map(\.key)) }
        for name in doomed {
            for suffix in ["", "-region", "-tile1", "-tile2", "-tile3"] {
                for ext in ["png", "json"] { try? fileManager.removeItem(at: folder.appendingPathComponent(name + suffix + "." + ext)) }
            }
        }
    }

    /// Writes the frame and its facts. Returns the file name (without the extension), or nil when nothing could be written.
    package func save(picture: DesktopPicture, facts: DesktopFrameFacts?, screenBlock: String, task: String, step: Int,
                      regionPicture: DesktopPicture? = nil, regionFacts: DesktopRegionFacts? = nil, tiles: [DesktopPicture] = [],
                      effort: String? = nil, effortSource: String? = nil) -> String? {
        let source = facts?.sourceFileName ?? "stream"
        let name = "\(task)-\(String(format: "%03d", step))-\(source)"
        guard let data = png(picture) else { return nil }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: folder.appendingPathComponent(name + ".png"), options: .atomic)
            if let regionPicture, let regionData = png(regionPicture) {
                try regionData.write(to: folder.appendingPathComponent(name + "-region.png"), options: .atomic)
            }
            // Each tile as it was sent, next to the whole picture.
            for (index, tile) in tiles.enumerated() {
                guard let tileData = png(tile) else { continue }
                try tileData.write(to: folder.appendingPathComponent(name + "-tile\(index + 1).png"), options: .atomic)
            }
            let record = DesktopFrameRecord(task: task, step: step, source: source, capturedAt: facts?.capturedAt, actionEnd: facts?.actionEnd,
                                            mean: facts?.mean, windowMean: facts?.windowMean, paintedShare: facts?.paintedShare ?? 0,
                                            painted: facts?.painted.rawValue ?? "no", frontApp: facts?.app ?? "", blanks: facts?.blanks ?? [], ownWindowsSkipped: facts?.ownWindowsSkipped ?? 0, dragCheck: facts?.dragCheck, dragDetail: facts?.dragDetail, clickOwner: facts?.clickOwner,
                                            covered: facts?.covered ?? [], region: regionFacts, picture: facts?.picture,
                                            effort: effort, effortSource: effortSource, screenBlock: screenBlock)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: folder.appendingPathComponent(name + ".json"), options: .atomic)
            prune()
            return name
        } catch {
            return nil
        }
    }
}
