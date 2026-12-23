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

/// What changed, once it held still.
package struct DesktopChange: Equatable {
    package var added: [String]
    package var removed: [String]
    package var cells: [Int]
    package var columns: Int
    package var rows: Int

    package var pictureChanged: Bool { !cells.isEmpty }
    package var treeChanged: Bool { !added.isEmpty || !removed.isEmpty }
}

/// One wait, with no model call. It samples the whole screen once a second and returns when a change has held still for `settleTime`,
/// when the time is up, or when the user speaks. What keeps changing on its own (a clock, a cursor, a spinner) is masked, as long as
/// the masked cells stay a small part of the screen. `min_interval_seconds` holds a change back until the task's interval is over.
package enum DesktopWaitWatch {
    package static let sampleInterval: TimeInterval = 1
    package static let settleTime: TimeInterval = 1
    package static let gridSize = 32
    package static let cellDelta = 16
    package static let flickerFlips = 3
    /// The share of the grid that may be masked. A larger area that keeps changing (a video, a game) is a real change.
    package static let maxMaskShare = 0.05

    package enum Reason: Equatable { case change, timeUp, voice, stopped, noWindow }

    package struct Result: Equatable {
        package var reason: Reason
        /// "(the screen kept changing; ...)" and similar, for the end of the result.
        package var note: String?
        package var elapsed: TimeInterval
        package var before: DesktopPixelPrint?
        package var after: DesktopPixelPrint?
        package var mask: Set<Int>
        /// No picture could be taken, so only the front window's elements were watched.
        package var treeOnly: Bool
        /// Lines of the front window that appeared or went, when only the elements were watched.
        package var linesChanged: Int
        /// The screen was changing, or had changed and was held back, when the wait ended.
        package var pending: Bool
        /// The change had held still before the wait ended (it was held back by `min_interval_seconds`).
        package var heldStill: Bool
    }

    /// Clocks and counters change by themselves, so digits do not count when lines are compared.
    static func key(_ line: String) -> String {
        line.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
    }

    /// `sample` reads the screen: a grey print of the display, or the front window's elements when no picture can be taken. It returns nil
    /// when nothing can be read. `lastWake` is when the task last woke the model (the task's start before its first wait).
    package static func run(
        wait: DesktopWait,
        lastWake: Date,
        sample: () async -> DesktopChangeSnapshot?,
        stopped: () -> Bool,
        spoke: () -> Bool,
        now: () -> Date,
        sleep: (TimeInterval) async -> Void
    ) async -> Result {
        let began = now()
        func result(_ reason: Reason, elapsed: TimeInterval? = nil, note: String? = nil, first: DesktopChangeSnapshot? = nil,
                    last: DesktopChangeSnapshot? = nil, tracker: DesktopChangeTracker? = nil, held: Bool = false) -> Result {
            Result(reason: reason, note: note, elapsed: elapsed ?? now().timeIntervalSince(began), before: first?.pixels, after: last?.pixels,
                   mask: tracker?.mask ?? [], treeOnly: first.map { $0.pixels == nil } ?? false,
                   linesChanged: tracker?.latest.map { $0.added.count + $0.removed.count } ?? 0,
                   pending: tracker?.latest != nil, heldStill: held)
        }
        if let deadline = wait.deadline, deadline <= began { return result(.timeUp, elapsed: 0) }
        guard let first = await sample() else { return result(.noWindow, elapsed: 0) }
        var tracker = DesktopChangeTracker(baseline: first, at: 0)
        var latest = first
        // The pause of min_interval_seconds counts from the task's last wake. It only holds this wait back when it is still running.
        let intervalEnd = wait.minInterval > 0 ? lastWake.addingTimeInterval(wait.minInterval) : nil
        let paused = intervalEnd.map { $0 > began } ?? false
        var held = false
        while true {
            await sleep(sampleInterval)
            if stopped() { return result(.stopped, first: first, last: latest, tracker: tracker, held: held) }
            if spoke() { return result(.voice, first: first, last: latest, tracker: tracker, held: held) }
            let time = now().timeIntervalSince(began)
            if let sampled = await sample() { latest = sampled }
            let change = tracker.add(latest, at: time)
            let current = now()
            if let deadline = wait.deadline, current >= deadline {
                return result(.timeUp, first: first, last: latest, tracker: tracker, held: held)
            }
            if change != nil {
                if let intervalEnd, current < intervalEnd { held = true } else {
                    let note = paused && held ? "(changes during the min_interval pause were skipped; this is the latest screen)" : nil
                    return result(.change, note: note, first: first, last: latest, tracker: tracker, held: held)
                }
            }
            if paused, let intervalEnd, current >= intervalEnd, tracker.latest != nil {
                let note = held ? "(changes during the min_interval pause were skipped; this is the latest screen)"
                                : "(the screen kept changing; changes in between were skipped)"
                return result(.change, note: note, first: first, last: latest, tracker: tracker, held: held)
            }
        }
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

    /// Every line of text in a window, uncut and in reading order: static text, headings and text areas. Hidden nodes and password
    /// fields are skipped. Static text has no useful children, so the walk stops there.
    package static func textLines(in root: AXNode, maxNodes: Int = 6000) -> [String] {
        var out: [String] = []
        var visited = 0
        func walk(_ node: AXNode, _ depth: Int) {
            guard visited < maxNodes, depth < 60, !node.hidden else { return }
            visited += 1
            if ["StaticText", "TextArea", "Heading"].contains(node.role), node.subrole?.contains("Secure") != true,
               let value = node.value ?? (node.role == "TextArea" ? nil : node.title) {
                out += value.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            if node.role == "StaticText" { return }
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
        for line in lines { out[DesktopWaitWatch.key(line), default: 0] += 1 }
        return out
    }

    /// The lines of `lines` beyond `against`, as multisets of keys, in their order.
    private func extra(_ lines: [String], against: [String: Int]) -> [String] {
        var used: [String: Int] = [:]
        var out: [String] = []
        for line in lines {
            let key = DesktopWaitWatch.key(line)
            guard !maskedLines.contains(key) else { continue }
            used[key, default: 0] += 1
            if used[key]! > against[key, default: 0] { out.append(line) }
        }
        return out
    }

    /// The cells that do not count while they keep changing, or none when they cover more than `maxMaskShare` of the grid.
    package var mask: Set<Int> {
        guard let base = baseline.pixels else { return [] }
        return maskedCells.count <= max(1, Int(Double(base.width * base.height) * DesktopWaitWatch.maxMaskShare)) ? maskedCells : []
    }

    /// The change against the baseline as of the last sample, whether or not it has held still.
    package private(set) var latest: DesktopChange?

    package mutating func add(_ sample: DesktopChangeSnapshot, at time: TimeInterval) -> DesktopChange? {
        // Flicker: a line that appeared or vanished between two samples, or a cell that moved, three times.
        // Anything unmasked that moved since the last sample restarts the wait for stillness, even when the changed set looks the same.
        var moved = false
        let keys = Self.counts(sample.lines)
        for key in Set(keys.keys).union(previousKeys.keys) where keys[key, default: 0] != previousKeys[key, default: 0] {
            if !maskedLines.contains(key) { moved = true }
            lineFlips[key, default: 0] += 1
            if lineFlips[key]! >= DesktopWaitWatch.flickerFlips, maskedLines.insert(key).inserted { maskedAny = true }
        }
        previousKeys = keys

        var cells: [Int] = []
        var columns = baseline.pixels?.width ?? 0, rows = baseline.pixels?.height ?? 0
        if let base = baseline.pixels, let pixels = sample.pixels {
            if pixels.width != base.width || pixels.height != base.height {
                cells = Array(0..<(base.width * base.height)).filter { !maskedCells.contains($0) }
            } else {
                var steps: [Int] = []
                if let before = previousCells, before.count == pixels.cells.count {
                    for index in pixels.cells.indices where abs(Int(pixels.cells[index]) - Int(before[index])) >= DesktopWaitWatch.cellDelta {
                        steps.append(index)
                        cellFlips[index, default: 0] += 1
                        if cellFlips[index]! >= DesktopWaitWatch.flickerFlips, maskedCells.insert(index).inserted { maskedAny = true }
                    }
                }
                // The mask holds only while it covers a small part of the grid: a video or a game that keeps changing is a real change.
                let active = mask
                if steps.contains(where: { !active.contains($0) }) { moved = true }
                for index in pixels.cells.indices
                where !active.contains(index) && abs(Int(pixels.cells[index]) - Int(base.cells[index])) >= DesktopWaitWatch.cellDelta {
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
        let signature = Signature(added: added.map(DesktopWaitWatch.key), removed: removed.map(DesktopWaitWatch.key), cells: cells)
        if signature != current || moved {
            current = signature
            since = time
        }
        let empty = added.isEmpty && removed.isEmpty && cells.isEmpty
        let change = empty ? nil : DesktopChange(added: added, removed: removed, cells: cells, columns: columns, rows: rows)
        latest = change
        guard change != nil, time - since >= DesktopWaitWatch.settleTime else { return nil }
        return change
    }
}
