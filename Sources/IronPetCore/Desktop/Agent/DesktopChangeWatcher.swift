import Foundation

/// A small grey picture of a window: `width` x `height` cells of 0 to 255, row 0 at the top, row-major.
package struct DesktopPixelPrint: Equatable, Sendable {
    package var width: Int
    package var height: Int
    package var cells: [UInt8]

    package init(width: Int, height: Int, cells: [UInt8]) {
        self.width = width
        self.height = height
        self.cells = cells
    }
}

/// One read of a window for the change watcher: the elements as keyed lines and, when a picture could be taken, its grey print.
package struct DesktopChangeSnapshot: Equatable {
    package var app: String
    package var lines: [String]
    package var pixels: DesktopPixelPrint?

    package init(app: String, lines: [String], pixels: DesktopPixelPrint? = nil) {
        self.app = app
        self.lines = lines
        self.pixels = pixels
    }
}

/// What changed in a window, once it held still.
package struct DesktopChange: Equatable {
    package var added: [String]
    package var removed: [String]
    package var cells: [Int]
    package var columns: Int
    package var rows: Int

    package var pictureChanged: Bool { !cells.isEmpty }
    package var treeChanged: Bool { !added.isEmpty || !removed.isEmpty }

    /// Where the changed cells are, in thirds of the window.
    package var region: String {
        guard !cells.isEmpty, columns > 0, rows > 0 else { return "" }
        let cols = cells.map { $0 % columns }, rowsOf = cells.map { $0 / columns }
        let (c0, c1, r0, r1) = (cols.min()!, cols.max()!, rowsOf.min()!, rowsOf.max()!)
        if (c1 - c0 + 1) * 3 > columns * 2, (r1 - r0 + 1) * 3 > rows * 2 { return "most of the window" }
        let names = [["top left", "top", "top right"], ["left", "middle", "right"], ["bottom left", "bottom", "bottom right"]]
        let column = min(2, (c0 + c1) / 2 * 3 / columns), row = min(2, (r0 + r1) / 2 * 3 / rows)
        return names[row][column]
    }
}

/// Waits for the front window to change by itself, without any model call: the other side's move in a game, a page that finishes
/// loading, a progress bar that ends. It reads the window's elements and a small picture every 0.5 s and returns once a change has held
/// still for a second. What keeps changing on its own (a clock, a cursor, a spinner) is masked.
package enum DesktopChangeWatcher {
    package static let interval: TimeInterval = 0.5
    package static let settle: TimeInterval = 1
    package static let defaultLimit: TimeInterval = 60
    package static let maxLimit: TimeInterval = 180
    package static let minLimit: TimeInterval = 3
    package static let gridSize = 32
    package static let cellDelta = 16
    package static let flickerFlips = 3
    package static let maxAdded = 30
    package static let maxRemoved = 15
    package static let lineLimit = 200
    package static let maxCharacters = 4_000

    package enum Ending: Equatable { case changed, timedOut, stopped, userSpoke, noWindow }

    package struct Outcome: Equatable {
        package var ending: Ending
        package var change: DesktopChange?
        package var elapsed: TimeInterval
        package var limit: TimeInterval
        /// The user is in another app when the wait ends.
        package var leftApp: Bool
        /// Something kept changing on its own and was ignored.
        package var maskedAny: Bool
        /// No picture could be taken, so only the elements were watched.
        package var treeOnly: Bool

        /// What the model reads.
        package var text: String {
            var out: String
            switch ending {
            case .noWindow: return "error: no window to watch"
            case .stopped: return "stopped by the user"
            case .userSpoke: out = "Stopped waiting after \(Int(elapsed.rounded())) seconds because the user spoke. Read what they said."
            case .timedOut:
                out = "No change in \(Int(limit)) seconds."
                if maskedAny { out += " Parts that kept changing on their own, such as a clock, were ignored." }
            case .changed:
                out = "The window changed after \(Int(elapsed.rounded())) seconds."
                if let change {
                    out += Self.lines("New or changed:", change.added, max: DesktopChangeWatcher.maxAdded)
                    out += Self.lines("Gone:", change.removed, max: DesktopChangeWatcher.maxRemoved)
                    if change.pictureChanged {
                        let total = change.columns * change.rows
                        let where_ = change.region == "most of the window" ? "over most of the window" : "near the \(change.region) of the window"
                        out += "\nThe picture changed \(where_) (\(change.cells.count) of \(total) cells)."
                        if !change.treeChanged { out += " The Accessibility tree did not change, so a screenshot of the window follows." }
                    }
                }
                if treeOnly { out += "\nWatched the Accessibility tree only: no picture of the window could be taken." }
            }
            if leftApp { out += DesktopReplyWatcher.leftAppSentence }
            return out
        }

        /// A block of lines under a heading, each cut at 200 characters, at most `max` of them and as many as fit the text budget.
        private static func lines(_ heading: String, _ lines: [String], max: Int) -> String {
            guard !lines.isEmpty else { return "" }
            var out = "\n" + heading
            var shown = 0
            // Two blocks and the sentences around them share 4,000 characters, so each block keeps to 1,800.
            let budget = 1_800
            var used = 0
            for line in lines.prefix(max) {
                let cut = line.count > DesktopChangeWatcher.lineLimit ? String(line.prefix(DesktopChangeWatcher.lineLimit)) + "…" : line
                if used + cut.count + 1 > budget { break }
                out += "\n" + cut
                used += cut.count + 1
                shown += 1
            }
            if shown < lines.count { out += "\n… \(lines.count - shown) more" }
            return out
        }
    }

    /// The longest wait the model asked for, kept between 3 and 180 seconds. 60 when it gave none.
    package static func limit(from value: Any?) -> TimeInterval {
        min(maxLimit, max(minLimit, DesktopToolCall.number(value) ?? defaultLimit))
    }

    /// Clocks and counters change by themselves, so digits do not count when lines are compared.
    static func key(_ line: String) -> String { DesktopReplyWatcher.key(line) }

    /// `read` takes the app to read, or nil for the app in front, and returns nil when it cannot read. The first read fixes the app and
    /// is the baseline. `sleep` and `now` are injected so a test runs without waiting.
    package static func watch(
        limit: TimeInterval,
        read: (String?) async -> DesktopChangeSnapshot?,
        now: () -> Date,
        sleep: (TimeInterval) async -> Void,
        shouldStop: () -> Bool,
        userSpoke: () -> Bool
    ) async -> Outcome {
        guard let first = await read(nil) else {
            return Outcome(ending: .noWindow, change: nil, elapsed: 0, limit: limit, leftApp: false, maskedAny: false, treeOnly: false)
        }
        let started = now()
        var tracker = DesktopChangeTracker(baseline: first, at: 0)
        var ending = Ending.timedOut
        var change: DesktopChange?
        func elapsed() -> TimeInterval { now().timeIntervalSince(started) }
        while elapsed() < limit {
            await sleep(interval)
            if shouldStop() { ending = .stopped; break }
            if userSpoke() { ending = .userSpoke; break }
            guard let next = await read(first.app) else { continue }
            if let found = tracker.add(next, at: elapsed()) { change = found; ending = .changed; break }
        }
        if ending != .changed, ending != .userSpoke, shouldStop() { ending = .stopped }
        let leftApp = await read(nil).map { $0.app != first.app } ?? false
        return Outcome(ending: ending, change: change, elapsed: elapsed(), limit: limit, leftApp: leftApp,
                       maskedAny: tracker.maskedAny, treeOnly: first.pixels == nil)
    }

    /// The elements of a window as lines, "<role>: <title> <value> <description>", for every node that shows something. Hidden nodes and
    /// password fields are skipped.
    package static func treeLines(in root: AXNode, maxNodes: Int = 6000) -> [String] {
        var out: [String] = []
        var visited = 0
        func walk(_ node: AXNode, _ depth: Int) {
            guard visited < maxNodes, depth < 60, !node.hidden else { return }
            visited += 1
            if node.subrole?.contains("Secure") != true {
                let parts = [node.title, node.value, node.description].compactMap { text -> String? in
                    let flat = text?.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) ?? ""
                    return flat.isEmpty ? nil : String(flat.prefix(400))
                }
                if !parts.isEmpty { out.append("\(node.role): " + parts.joined(separator: " ")) }
            }
            for child in node.children { walk(child, depth + 1) }
        }
        walk(root, 0)
        return out
    }
}

/// The pure part of the watch: it takes samples and says when a change has held still. A clock or a cursor that keeps changing is
/// masked after three flips, so it never counts.
package struct DesktopChangeTracker {
    private let baseline: DesktopChangeSnapshot
    private let baselineKeys: [String: Int]
    private var previousKeys: [String: Int]
    private var previousCells: [UInt8]?
    private var lineFlips: [String: Int] = [:]
    private var cellFlips: [Int: Int] = [:]
    private var maskedLines: Set<String> = []
    private var maskedCells: Set<Int> = []
    private var current: Signature?
    private var since: TimeInterval = 0

    private struct Signature: Equatable {
        var added: [String]
        var removed: [String]
        var cells: [Int]
    }

    package private(set) var maskedAny = false

    /// When the last unmasked movement was seen (the time the tracker started when none was).
    package var quietSince: TimeInterval { since }

    package init(baseline: DesktopChangeSnapshot, at: TimeInterval) {
        self.baseline = baseline
        self.baselineKeys = Self.counts(baseline.lines)
        self.previousKeys = baselineKeys
        self.previousCells = baseline.pixels?.cells
        self.since = at
    }

    private static func counts(_ lines: [String]) -> [String: Int] {
        var out: [String: Int] = [:]
        for line in lines { out[DesktopChangeWatcher.key(line), default: 0] += 1 }
        return out
    }

    /// The lines of `lines` beyond `against`, as multisets of keys, in their order.
    private func extra(_ lines: [String], against: [String: Int]) -> [String] {
        var used: [String: Int] = [:]
        var out: [String] = []
        for line in lines {
            let key = DesktopChangeWatcher.key(line)
            guard !maskedLines.contains(key) else { continue }
            used[key, default: 0] += 1
            if used[key]! > against[key, default: 0] { out.append(line) }
        }
        return out
    }

    package mutating func add(_ sample: DesktopChangeSnapshot, at time: TimeInterval) -> DesktopChange? {
        // Flicker: a line that appeared or vanished between two samples, or a cell that moved, three times.
        // Anything unmasked that moved since the last sample restarts the wait for stillness, even when the changed set looks the same.
        var moved = false
        let keys = Self.counts(sample.lines)
        for key in Set(keys.keys).union(previousKeys.keys) where keys[key, default: 0] != previousKeys[key, default: 0] {
            if !maskedLines.contains(key) { moved = true }
            lineFlips[key, default: 0] += 1
            if lineFlips[key]! >= DesktopChangeWatcher.flickerFlips, maskedLines.insert(key).inserted { maskedAny = true }
        }
        previousKeys = keys

        var cells: [Int] = []
        var columns = baseline.pixels?.width ?? 0, rows = baseline.pixels?.height ?? 0
        if let base = baseline.pixels, let pixels = sample.pixels {
            if pixels.width != base.width || pixels.height != base.height {
                cells = Array(0..<(base.width * base.height)).filter { !maskedCells.contains($0) }
            } else {
                if let before = previousCells, before.count == pixels.cells.count {
                    for index in pixels.cells.indices where abs(Int(pixels.cells[index]) - Int(before[index])) >= DesktopChangeWatcher.cellDelta {
                        if !maskedCells.contains(index) { moved = true }
                        cellFlips[index, default: 0] += 1
                        if cellFlips[index]! >= DesktopChangeWatcher.flickerFlips, maskedCells.insert(index).inserted { maskedAny = true }
                    }
                }
                for index in pixels.cells.indices
                where !maskedCells.contains(index) && abs(Int(pixels.cells[index]) - Int(base.cells[index])) >= DesktopChangeWatcher.cellDelta {
                    cells.append(index)
                }
            }
            previousCells = pixels.cells
        } else {
            columns = 0
            rows = 0
        }
        if columns == 0 { columns = baseline.pixels?.width ?? 0; rows = baseline.pixels?.height ?? 0 }

        let added = extra(sample.lines, against: baselineKeys)
        let removed = extra(baseline.lines, against: keys)
        let signature = Signature(added: added.map(DesktopChangeWatcher.key), removed: removed.map(DesktopChangeWatcher.key), cells: cells)
        if signature != current || moved {
            current = signature
            since = time
        }
        let empty = added.isEmpty && removed.isEmpty && cells.isEmpty
        guard !empty, time - since >= DesktopChangeWatcher.settle else { return nil }
        return DesktopChange(added: added, removed: removed, cells: cells, columns: columns, rows: rows)
    }
}
