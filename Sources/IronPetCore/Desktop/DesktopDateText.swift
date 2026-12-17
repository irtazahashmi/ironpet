import Foundation

/// Reads and writes the text of a date or time field: the form the tree shows ("2026-12-17 14:00") and the shorter forms an agent
/// types ("14:00", "2:30 pm", "2026-12-18").
package enum DesktopDateText {
    private static let full = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss"]
    private static let dayOnly = ["yyyy-MM-dd"]
    private static let timeOnly = ["HH:mm", "H:mm", "HH:mm:ss", "h:mm a", "h:mma", "h a", "ha"]

    /// The shown text of a date, local time.
    package static func text(_ date: Date, calendar: Calendar = .current) -> String {
        format(date, "yyyy-MM-dd HH:mm", calendar)
    }

    /// The date `text` names. A time alone keeps the day of `current`, and a day alone keeps its time. Nil when it is neither.
    package static func parse(_ text: String, current: Date?, calendar: Calendar = .current) -> Date? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ".", with: "")
        for pattern in full { if let date = read(clean, pattern, calendar) { return date } }
        guard let current else { return nil }
        for pattern in dayOnly {
            if let day = read(clean, pattern, calendar) {
                let time = calendar.dateComponents([.hour, .minute], from: current)
                return calendar.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: 0, of: day)
            }
        }
        for pattern in timeOnly {
            let upper = clean.uppercased().replacingOccurrences(of: "PM", with: " PM").replacingOccurrences(of: "AM", with: " AM")
                .replacingOccurrences(of: "  ", with: " ")
            for candidate in [clean, upper] {
                if let time = read(candidate, pattern, calendar) {
                    let parts = calendar.dateComponents([.hour, .minute], from: time)
                    return calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: 0, of: current)
                }
            }
        }
        return nil
    }

    /// The digits of `text` in groups, for typing one digit per key event with a Tab between the groups: "14:30" gives [["1","4"], ["3","0"]].
    package static func digitGroups(_ text: String) -> [[String]] {
        var groups: [[String]] = []
        var open = false
        for character in text {
            if character.isASCII, character.isNumber {
                if open { groups[groups.count - 1].append(String(character)) } else { groups.append([String(character)]); open = true }
            } else {
                open = false
            }
        }
        return groups
    }

    private static func format(_ date: Date, _ pattern: String, _ calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    private static func read(_ text: String, _ pattern: String, _ calendar: Calendar) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        formatter.isLenient = false
        return formatter.date(from: text)
    }
}
