import Foundation

/// Parses and formats the dates the Calendar and Reminders tools take and give, in one time zone, so tests can fix the zone.
package struct DeviceDates {
    package var timeZone: TimeZone

    package init(timeZone: TimeZone) { self.timeZone = timeZone }

    package var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    package struct Parsed: Equatable {
        package var date: Date
        /// True for `YYYY-MM-DD`, where `date` is the start of that day.
        package var dateOnly: Bool
    }

    /// `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM` (also with seconds or a space) in this zone, or ISO 8601 with an offset or `Z`.
    package func parse(_ text: String) -> Parsed? {
        let text = text.trimmingCharacters(in: .whitespaces)
        let parts = text.split(separator: "T", maxSplits: 1, omittingEmptySubsequences: false).flatMap { $0.split(separator: " ", maxSplits: 1) }
        guard let first = parts.first, let day = Self.day(first) else { return nil }
        guard let valid = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)),
              calendar.dateComponents([.year, .month, .day], from: valid) == DateComponents(year: day.year, month: day.month, day: day.day) else { return nil }
        if parts.count == 1 { return Parsed(date: valid, dateOnly: true) }
        guard parts.count == 2 else { return nil }
        let rest = String(parts[1])
        if let clock = Self.clock(rest) {
            var components = DateComponents(year: day.year, month: day.month, day: day.day, hour: clock.hour, minute: clock.minute, second: clock.second)
            components.timeZone = timeZone
            guard let date = calendar.date(from: components) else { return nil }
            return Parsed(date: date, dateOnly: false)
        }
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = options
            if let date = formatter.date(from: text) { return Parsed(date: date, dateOnly: false) }
        }
        return nil
    }

    /// `2026-12-28T09:30:00+01:00`, in `zone` or this zone.
    package func iso(_ date: Date, in zone: TimeZone? = nil) -> String {
        let zone = zone ?? timeZone
        var calendar = self.calendar
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let offset = zone.secondsFromGMT(for: date)
        let sign = offset < 0 ? "-" : "+"
        let magnitude = abs(offset)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d%@%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0,
                      sign, magnitude / 3600, magnitude % 3600 / 60)
    }

    /// `2026-12-28`, in `zone` or this zone.
    package func day(_ date: Date, in zone: TimeZone? = nil) -> String {
        var calendar = self.calendar
        calendar.timeZone = zone ?? timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The last day an all-day event covers: its end may be the start of the next day or the last moment of its last day.
    package func lastDay(start: Date, end: Date, in zone: TimeZone? = nil) -> String {
        day(end > start ? end.addingTimeInterval(-1) : start, in: zone)
    }

    package func startOfDay(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    package func addingDays(_ days: Int, to date: Date) -> Date { calendar.date(byAdding: .day, value: days, to: date) ?? date.addingTimeInterval(Double(days) * 86400) }

    /// A reminder's due date from a parsed value: date-only has no time.
    package func due(_ parsed: Parsed) -> DeviceDue {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: parsed.date)
        return DeviceDue(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0, hour: parsed.dateOnly ? nil : c.hour,
                         minute: parsed.dateOnly ? nil : c.minute, timeZone: parsed.dateOnly ? nil : timeZone.identifier)
    }

    /// The moment a due date with a time falls on, or nil for a date-only one.
    package func moment(of due: DeviceDue) -> Date? {
        guard let hour = due.hour else { return nil }
        var calendar = self.calendar
        if let id = due.timeZone, let zone = TimeZone(identifier: id) { calendar.timeZone = zone }
        return calendar.date(from: DateComponents(year: due.year, month: due.month, day: due.day, hour: hour, minute: due.minute ?? 0))
    }

    /// `2026-12-28` or `2026-12-28T09:00`.
    package func text(of due: DeviceDue) -> String {
        let day = String(format: "%04d-%02d-%02d", due.year, due.month, due.day)
        guard let hour = due.hour else { return day }
        return day + String(format: "T%02d:%02d", hour, due.minute ?? 0)
    }

    private static func day(_ text: Substring) -> (year: Int, month: Int, day: Int)? {
        let pieces = text.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0].count == 4, pieces[1].count == 2, pieces[2].count == 2,
              let year = Int(pieces[0]), let month = Int(pieces[1]), let day = Int(pieces[2]) else { return nil }
        return (year, month, day)
    }

    /// `HH:MM` or `HH:MM:SS` with nothing after it.
    private static func clock(_ text: String) -> (hour: Int, minute: Int, second: Int)? {
        let pieces = text.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count == 2 || pieces.count == 3, pieces.allSatisfy({ $0.count == 2 }),
              let hour = Int(pieces[0]), let minute = Int(pieces[1]), hour < 24, minute < 60 else { return nil }
        let second = pieces.count == 3 ? Int(pieces[2]) : 0
        guard let second, second < 60 else { return nil }
        return (hour, minute, second)
    }
}
