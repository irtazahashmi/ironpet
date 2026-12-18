import Foundation

/// The parameters of the `wait` tool: the longest wait, an end time, and the least time between two wakes.
package struct DesktopWait: Equatable {
    /// The longest wait in seconds, as the model gave it. Nil when it gave none and gave an `until`.
    package var maxSeconds: Double?
    package var until: Date?
    /// The least time between two wakes of the task, 0 for none.
    package var minInterval: Double
    /// The earlier of now + `maxSeconds` and `until`, taken when the arguments were parsed. Nil means no time limit.
    package var deadline: Date?

    package static let defaultSeconds: Double = 60
    package static let errorArguments = "wait takes max_seconds, until and min_interval_seconds."
    package static let errorMaxSeconds = "max_seconds must be more than 0."
    package static let errorUntil = "until is a time like 17:15 or 2026-12-18T17:15:00+01:00."
    package static let errorUntilPast = "until is already past. Give a later time, or use max_seconds."
    package static let errorMinInterval = "min_interval_seconds cannot be negative."

    /// Why the arguments were refused: the text the model reads.
    package struct Failure: Error, Equatable {
        package var message: String
    }

    /// `args` are the arguments of the call. The error is the text the model reads, and no wait starts.
    package static func parse(args: [String: Any], now: Date, timeZone: TimeZone = .current) -> Result<DesktopWait, Failure> {
        let known: Set<String> = ["max_seconds", "until", "min_interval_seconds"]
        if !Set(args.keys).isSubset(of: known) { return .failure(Failure(message: errorArguments)) }
        var maxSeconds: Double?
        if let raw = args["max_seconds"], !(raw is NSNull) {
            guard let value = DesktopToolCall.number(raw), value > 0, value.isFinite else { return .failure(Failure(message: errorMaxSeconds)) }
            maxSeconds = value
        }
        var until: Date?
        if let raw = args["until"], !(raw is NSNull) {
            guard let text = raw as? String, let parsed = Self.parseUntil(text, now: now, timeZone: timeZone) else { return .failure(Failure(message: errorUntil)) }
            guard parsed > now else { return .failure(Failure(message: errorUntilPast)) }
            until = parsed
        }
        var minInterval = 0.0
        if let raw = args["min_interval_seconds"], !(raw is NSNull) {
            guard let value = DesktopToolCall.number(raw), value.isFinite else { return .failure(Failure(message: errorMinInterval)) }
            if value < 0 { return .failure(Failure(message: errorMinInterval)) }
            minInterval = value
        }
        if maxSeconds == nil, until == nil { maxSeconds = defaultSeconds }
        var deadline: Date?
        if let maxSeconds { deadline = now.addingTimeInterval(maxSeconds) }
        if let until { deadline = deadline.map { min($0, until) } ?? until }
        return .success(DesktopWait(maxSeconds: maxSeconds, until: until, minInterval: minInterval, deadline: deadline))
    }

    /// "HH:mm" today in `timeZone`, or an ISO 8601 date-time with an offset.
    static func parseUntil(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let clock = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if clock.count == 2, clock[0].count <= 2, clock[1].count == 2, let hour = Int(clock[0]), let minute = Int(clock[1]),
           (0...23).contains(hour), (0...59).contains(minute) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now)
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: trimmed) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: trimmed)
    }

    /// "38 s", "4 min 12 s", "15 min", "1 h 2 min".
    package static func durationText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total) s" }
        if total < 3600 {
            let minutes = total / 60, rest = total % 60
            return rest == 0 ? "\(minutes) min" : "\(minutes) min \(rest) s"
        }
        let hours = total / 3600, minutes = (total % 3600) / 60
        return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) min"
    }
}

/// What a wait tells the model about the screen it woke to: where it changed, and what came to the front. No tree text and no labels
/// other than the window title.
package enum DesktopWaitChange {
    package static let regionNames = [["top left", "top", "top right"], ["left", "middle", "right"], ["bottom left", "bottom", "bottom right"]]

    /// The cells of `after` that differ from `before` by at least `DesktopWaitWatch.cellDelta`, outside `mask`.
    package static func changedCells(before: DesktopPixelPrint?, after: DesktopPixelPrint?, mask: Set<Int>) -> [Int] {
        guard let before, let after, before.width == after.width, before.height == after.height, before.cells.count == after.cells.count else { return [] }
        return after.cells.indices.filter {
            !mask.contains($0) && abs(Int(after.cells[$0]) - Int(before.cells[$0])) >= DesktopWaitWatch.cellDelta
        }
    }

    /// "Changed: top right and middle, about 12 % of the screen." The line also says what came to the front when the front app or window
    /// changed, and "Nothing changed." when neither did.
    package static func describe(before: DesktopPixelPrint?, after: DesktopPixelPrint?, mask: Set<Int>,
                                 front: (before: (app: String, window: String), after: (app: String, window: String))? = nil) -> String {
        var parts: [String] = []
        let cells = changedCells(before: before, after: after, mask: mask)
        if !cells.isEmpty, let before {
            let total = before.width * before.height
            let percent = max(1, Int((Double(cells.count) / Double(total) * 100).rounded()))
            parts.append("Changed: \(regionText(cells: cells, width: before.width, height: before.height)), about \(percent) % of the screen.")
        }
        if let front, front.before.app != front.after.app || front.before.window != front.after.window, !front.after.app.isEmpty {
            let window = front.after.window.isEmpty ? "" : ", window \"\(front.after.window)\""
            parts.append("Now in front: \(front.after.app)\(window).")
        }
        return parts.isEmpty ? "Nothing changed." : parts.joined(separator: " ")
    }

    /// The parts of a 3 x 3 grid that hold changed cells: those with at least a tenth of their cells changed, else the busiest one.
    static func regionText(cells: [Int], width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "the screen" }
        var counts = [[Int]](repeating: [0, 0, 0], count: 3)
        var sizes = [[Int]](repeating: [0, 0, 0], count: 3)
        for row in 0..<height { for column in 0..<width { sizes[min(2, row * 3 / height)][min(2, column * 3 / width)] += 1 } }
        for cell in cells { counts[min(2, (cell / width) * 3 / height)][min(2, (cell % width) * 3 / width)] += 1 }
        var picked: [(row: Int, column: Int)] = []
        var busiest = (row: 0, column: 0, count: -1)
        for row in 0..<3 { for column in 0..<3 {
            let count = counts[row][column]
            if count > busiest.count { busiest = (row, column, count) }
            if count > 0, count * 10 >= sizes[row][column] { picked.append((row, column)) }
        } }
        if picked.isEmpty { picked = [(busiest.row, busiest.column)] }
        if picked.count >= 6 { return "most of the screen" }
        let names = picked.map { regionNames[$0.row][$0.column] }
        if names.count == 1 { return names[0] }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}

/// The time and the task's start, the first line of every screen the model gets. It has no seconds, so it changes at most once a minute.
package enum DesktopTaskClock {
    private static let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let named: [String: (standard: String, daylight: String)] = [
        "Europe/Amsterdam": ("CET", "CEST"), "Europe/Berlin": ("CET", "CEST"), "Europe/Paris": ("CET", "CEST"), "Europe/Madrid": ("CET", "CEST"),
        "Europe/Rome": ("CET", "CEST"), "Europe/Zurich": ("CET", "CEST"), "Europe/Vienna": ("CET", "CEST"), "Europe/Brussels": ("CET", "CEST"),
        "Europe/Stockholm": ("CET", "CEST"), "Europe/Oslo": ("CET", "CEST"), "Europe/Copenhagen": ("CET", "CEST"), "Europe/Warsaw": ("CET", "CEST"),
        "Europe/London": ("GMT", "BST"), "Europe/Dublin": ("GMT", "IST"), "Europe/Helsinki": ("EET", "EEST"), "Europe/Athens": ("EET", "EEST"),
        "America/New_York": ("EST", "EDT"), "America/Toronto": ("EST", "EDT"), "America/Chicago": ("CST", "CDT"), "America/Denver": ("MST", "MDT"),
        "America/Los_Angeles": ("PST", "PDT"), "UTC": ("UTC", "UTC"), "GMT": ("GMT", "GMT"),
    ]

    /// "20261218-170244": a task's start as part of a file name.
    package static func fileStamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    /// "Time: Fri 2026-12-18 17:02 CET. Task started 16:47 (15 min ago)."
    package static func line(now: Date, started: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func parts(_ date: Date) -> (day: String, date: String, time: String) {
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: date)
            return (days[(c.weekday ?? 1) - 1], String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0),
                    String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0))
        }
        let current = parts(now), begun = parts(started)
        let minutes = max(0, Int(now.timeIntervalSince(started) / 60))
        let ago: String
        if minutes < 1 { ago = "just now" }
        else if minutes < 60 { ago = "\(minutes) min ago" }
        else { ago = (minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min") + " ago" }
        let sameDay = current.date == begun.date
        let start = sameDay ? begun.time : "\(begun.day) \(begun.date) \(begun.time)"
        return "Time: \(current.day) \(current.date) \(current.time) \(zoneName(timeZone, at: now)). Task started \(start) (\(ago))."
    }

    /// "CET" or "EST" for the zones named above, else the offset: "GMT+5:30".
    static func zoneName(_ zone: TimeZone, at date: Date) -> String {
        if let known = named[zone.identifier] { return zone.isDaylightSavingTime(for: date) ? known.daylight : known.standard }
        let seconds = zone.secondsFromGMT(for: date)
        if seconds == 0 { return "GMT" }
        let sign = seconds < 0 ? "-" : "+"
        let hours = abs(seconds) / 3600, minutes = (abs(seconds) % 3600) / 60
        return "GMT\(sign)\(hours)" + (minutes == 0 ? "" : String(format: ":%02d", minutes))
    }
}
