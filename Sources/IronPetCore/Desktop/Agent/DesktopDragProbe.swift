import Foundation

/// Where "Try drag variants..." saves its pictures: `<case>-<n>-before.png`, `<case>-<n>-after.png` and `<case>-<n>-after.json`. The
/// folder is outside any repository. Nothing here is ever added to the repo.
package final class DesktopDragProbeFiles {
    package static let defaultFolder = URL(fileURLWithPath: "/Users/Shared/pr1092-frames/drag-probe", isDirectory: true)

    package let folder: URL
    private let png: (DesktopPicture) -> Data?
    private let fileManager: FileManager

    package init(folder: URL = DesktopDragProbeFiles.defaultFolder, fileManager: FileManager = .default, png: @escaping (DesktopPicture) -> Data?) {
        self.folder = folder
        self.png = png
        self.fileManager = fileManager
    }

    /// False when the picture could not be turned into a PNG or written.
    @discardableResult
    package func save(_ picture: DesktopPicture, as name: String) -> Bool {
        guard let data = png(picture) else { return false }
        return write(data, name: name, ext: "png")
    }

    @discardableResult
    package func saveJSON(_ data: Data, as name: String) -> Bool { write(data, name: name, ext: "json") }

    @discardableResult
    package func saveData(_ data: Data, as name: String, ext: String) -> Bool { write(data, name: name, ext: ext) }

    @discardableResult
    package func saveText(_ text: String, as name: String) -> Bool { write(Data(text.utf8), name: name, ext: "txt") }

    private func write(_ data: Data, name: String, ext: String) -> Bool {
        guard !name.contains("/"), !name.contains("..") else { return false }
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent("\(name).\(ext)"), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// The name that keeps one run's files together: the time and the app, such as `20261219-110312-calendar`.
    package static func caseName(app: String, at date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d%02d%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let slug = app.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        return "\(stamp)-\(slug)"
    }
}

/// The Helper log card of the experiment: one line per try, plus a line that says it started and one that says how it ended.
package final class DesktopDragProbeLog: @unchecked Sendable { // `state` is touched only under `lock`.
    private let lock = NSLock()
    private var startedAt: Date?
    private var title = ""
    private var lines: [String] = []
    private var running = false

    package init() {}

    package func begin(title: String, at date: Date) {
        lock.lock(); defer { lock.unlock() }
        self.title = title
        startedAt = date
        lines = []
        running = true
    }

    package func add(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
    }

    package func end() {
        lock.lock(); defer { lock.unlock() }
        running = false
    }

    package var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// The row for the Helper log, or nil when the experiment never ran.
    package func row(now: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> DesktopHelperLog.Row? {
        lock.lock(); defer { lock.unlock() }
        guard let startedAt else { return nil }
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        style.timeZone = timeZone
        let minutes = max(0, Int(now.timeIntervalSince(startedAt) / 60))
        return DesktopHelperLog.Row(id: "drag-variants-\(Int(startedAt.timeIntervalSince1970 * 1000))", source: "Debug", time: startedAt.formatted(style),
                                    ago: minutes == 0 ? "just now" : "\(minutes) min ago", words: title, actions: lines,
                                    ending: running ? "Running" : "Done", answer: nil)
    }
}
