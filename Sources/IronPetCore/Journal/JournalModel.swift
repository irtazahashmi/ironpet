import Foundation

/// An app that took a share of the day, for the icons on a timeline card.
package struct JournalApp: Codable, Equatable, Hashable {
    package init(bundleId: String, name: String) {
        self.bundleId = bundleId
        self.name = name
    }

    package var bundleId: String
    package var name: String
}

/// Time spent on one project or app. Empty until the time ledger (#629) exists; see `JournalSources.ledger`.
package struct JournalTime: Codable, Equatable {
    package init(name: String, minutes: Int) {
        self.name = name
        self.minutes = minutes
    }

    package var name: String
    package var minutes: Int

    /// "3 h 10 m", "45 m".
    package var label: String { JournalTime.format(minutes: minutes) }

    package static func format(minutes: Int) -> String {
        minutes >= 60 ? (minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) m") : "\(minutes) m"
    }
}

/// One day's journal entry: the markdown the agent wrote, and what the timeline needs next to it.
package struct JournalEntry: Codable, Equatable, Identifiable {
    package init(day: String, body: String, finalized: Bool, updated: Date, screenRecorded: Bool, topApps: [JournalApp] = [],
                 times: [JournalTime] = [], stamp: String = "") {
        self.day = day
        self.body = body
        self.finalized = finalized
        self.updated = updated
        self.screenRecorded = screenRecorded
        self.topApps = topApps
        self.times = times
        self.stamp = stamp
    }

    /// The local calendar day, `2026-12-04`.
    package var day: String
    /// Sections and bullets in markdown, without a title.
    package var body: String
    /// The end-of-day entry. A live entry (today's) is rewritten every hour.
    package var finalized: Bool
    package var updated: Date
    /// False when screen capture was off, so the entry was built without screen text.
    package var screenRecorded: Bool
    /// The apps with the most captures that day, most used first.
    package var topApps: [JournalApp]
    package var times: [JournalTime]
    /// A digest of the input the entry was written from. An unchanged input is not sent to the agent again.
    package var stamp: String

    package var id: String { day }
}

/// Day keys: the local calendar day as `yyyy-MM-dd`, which sorts the same as the date does.
package enum JournalDay {
    package static func key(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    /// The start of the day a key names. Nil for text that is not a key.
    package static func start(_ key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, key.count == 10 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Midnight to midnight. A day with a daylight saving change is 23 or 25 hours long.
    package static func interval(_ key: String, calendar: Calendar = .current) -> DateInterval? {
        guard let start = start(key, calendar: calendar), let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// Every key from `first` to `last`, both included.
    package static func keys(from first: Date, to last: Date, calendar: Calendar = .current) -> [String] {
        var keys: [String] = []
        var day = calendar.startOfDay(for: first)
        let end = calendar.startOfDay(for: last)
        while day <= end, keys.count < 400 {
            keys.append(key(day, calendar: calendar))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return keys
    }

    /// "Thursday, December 4".
    package static func title(_ key: String, calendar: Calendar = .current) -> String {
        guard let date = start(key, calendar: calendar) else { return key }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEEE, MMMM d"
        return formatter.string(from: date)
    }
}

/// The entry text the timeline and the tools read: bullets, links and the plain text of a markdown line.
package enum JournalMarkdown {
    /// The bullet lines of a body, in order, without their `- ` marker.
    package static func bullets(_ body: String) -> [String] {
        body.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            for marker in ["- ", "* ", "• "] where line.hasPrefix(marker) { return String(line.dropFirst(marker.count)) }
            return nil
        }
    }

    /// A markdown line as text: link labels kept, emphasis and code marks removed.
    package static func plain(_ markdown: String) -> String {
        var text = markdown
        if let links = try? NSRegularExpression(pattern: #"\[([^\]]*)\]\(([^)]*)\)"#) {
            text = links.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        }
        for mark in ["**", "__", "`"] { text = text.replacingOccurrences(of: mark, with: "") }
        return text.trimmingCharacters(in: .whitespaces)
    }

    package struct Link: Equatable, Identifiable {
        package var title: String
        package var url: URL
        package var id: String { url.absoluteString }
    }

    /// The http(s) links in a body, once each, in order of first appearance.
    package static func links(_ body: String) -> [Link] {
        var seen = Set<String>(), result: [Link] = []
        guard let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#) else { return [] }
        for match in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard let title = Range(match.range(at: 1), in: body), let target = Range(match.range(at: 2), in: body),
                  let url = URL(string: String(body[target])), seen.insert(url.absoluteString).inserted else { continue }
            result.append(Link(title: String(body[title]), url: url))
        }
        return result
    }
}

extension JournalMarkdown {
    package enum Block: Equatable {
        case heading(String)
        case bullet(String)
        case text(String)
    }

    /// The body as the day view draws it: a section name, a bullet or a line of text. A line that is all bold, or starts with `#`, is a name.
    package static func blocks(_ body: String) -> [Block] {
        body.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if let bullet = bullets(line).first { return .bullet(bullet) }
            if line.hasPrefix("#") { return .heading(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)) }
            if line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4, !line.dropFirst(2).dropLast(2).contains("**") {
                return .heading(String(line.dropFirst(2).dropLast(2)))
            }
            return .text(line)
        }
    }

    /// One markdown line with emphasis, code and links applied, so a screen never shows a raw `**`.
    package static func rendered(_ markdown: String) -> AttributedString {
        // Foundation on Linux has no markdown parser for AttributedString, so the plain text is returned there.
        #if canImport(Darwin)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(plain(markdown))
        #else
        return AttributedString(plain(markdown))
        #endif
    }
}
