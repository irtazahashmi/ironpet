import Foundation
#if canImport(Combine)
import Combine
#endif

/// One day on the timeline: its name, the first three bullets and the apps used most.
package struct JournalCard: Identifiable, Equatable {
    package static let bulletLimit = 3

    package var day: String
    /// "Thursday".
    package var weekday: String
    /// "December 4".
    package var date: String
    /// Markdown, at most `bulletLimit`.
    package var bullets: [String]
    /// How many bullets the entry has beyond these.
    package var more: Int
    package var apps: [JournalApp]
    /// Today's entry, which the next hour may change.
    package var live: Bool
    /// Only a line or two of text with no bullets, such as a quiet day's one-liner.
    package var summary: String?

    package var id: String { day }
}

/// One entry opened in full.
package struct JournalDayDetail: Identifiable, Equatable {
    package var day: String
    package var title: String
    package var blocks: [JournalMarkdown.Block]
    package var links: [JournalMarkdown.Link]
    package var times: [JournalTime]
    package var apps: [JournalApp]
    package var finalized: Bool
    package var screenRecorded: Bool
    package var updated: Date

    package var id: String { day }
}

/// Builds the cards and the day view from entries. Plain functions, so a test needs no window.
package enum JournalPresentation {
    package static func card(_ entry: JournalEntry, now: Date = Date(), calendar: Calendar = .current) -> JournalCard {
        let all = JournalMarkdown.bullets(entry.body)
        let date = JournalDay.start(entry.day, calendar: calendar) ?? now
        func format(_ pattern: String) -> String {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = pattern
            return formatter.string(from: date)
        }
        let loose = all.isEmpty ? JournalMarkdown.blocks(entry.body).compactMap { block -> String? in
            if case .text(let line) = block { return line }
            return nil
        }.first : nil
        return JournalCard(day: entry.day, weekday: format("EEEE"), date: format("MMMM d"), bullets: Array(all.prefix(JournalCard.bulletLimit)),
                           more: max(0, all.count - JournalCard.bulletLimit), apps: entry.topApps,
                           live: entry.day == JournalDay.key(now, calendar: calendar) && !entry.finalized, summary: loose)
    }

    package static func detail(_ entry: JournalEntry, calendar: Calendar = .current) -> JournalDayDetail {
        JournalDayDetail(day: entry.day, title: JournalDay.title(entry.day, calendar: calendar), blocks: JournalMarkdown.blocks(entry.body),
                         links: JournalMarkdown.links(entry.body), times: entry.times, apps: entry.topApps, finalized: entry.finalized,
                         screenRecorded: entry.screenRecorded, updated: entry.updated)
    }
}

#if canImport(Combine)
/// The Timeline page's content: the days newest first, the entry that is open, and the jump to a day. Rebuilt when the page is on
/// screen and an entry changes.
@MainActor
package final class JournalTimelineModel: ObservableObject {
    @Published package private(set) var cards: [JournalCard] = []
    @Published package private(set) var open: JournalDayDetail?
    /// Said under the date picker when the day it jumped to has no entry.
    @Published package private(set) var notice: String?
    @Published package private(set) var busy = false

    private let api: JournalAPI?
    private var visible = false
    private var cancellable: AnyCancellable?
    private var changeToken: ChangeToken?
    package var now: () -> Date = Date.init
    package var calendar: Calendar = .current

    package init(api: JournalAPI) {
        self.api = api
        let pending = PassthroughSubject<Void, Never>()
        changeToken = api.changes.observe { pending.send() }
        // The signal fires before the entry is saved. The debounce delays the read until it has.
        cancellable = pending.debounce(for: .milliseconds(300), scheduler: RunLoop.main).sink { [weak self] in
            guard let self, visible else { return }
            refresh()
        }
    }

    /// Fixed content for previews and tests.
    package init(entries: [JournalEntry], now: Date = Date(), calendar: Calendar = .current) {
        api = nil
        self.now = { now }
        self.calendar = calendar
        cards = entries.sorted { $0.day > $1.day }.map { JournalPresentation.card($0, now: now, calendar: calendar) }
        fixed = Dictionary(uniqueKeysWithValues: entries.map { ($0.day, $0) })
    }

    private var fixed: [String: JournalEntry] = [:]

    package var enabled: Bool { api?.enabled ?? true }
    package var lastError: String? { api?.lastError }

    package func setVisible(_ visible: Bool) {
        self.visible = visible
        if visible { refresh() }
    }

    package func refresh() {
        guard let api else { return }
        cards = api.days().map { JournalPresentation.card($0, now: now(), calendar: calendar) }
        if let day = open?.day { open = api.entry(day: day).map { JournalPresentation.detail($0, calendar: calendar) } }
    }

    package func show(day: String) {
        let entry = api?.entry(day: day) ?? fixed[day]
        open = entry.map { JournalPresentation.detail($0, calendar: calendar) }
        notice = entry == nil ? "No entry for \(JournalDay.title(day, calendar: calendar))." : nil
    }

    /// "Jump to a day": opens that day's entry, or says it has none.
    package func jump(to date: Date) { show(day: JournalDay.key(date, calendar: calendar)) }

    package func close() {
        open = nil
        notice = nil
    }

    /// Writes the open day again, for a day the user thinks is wrong.
    package func regenerateOpen() async {
        guard let api, let day = open?.day, !busy else { return }
        busy = true
        let outcome = await api.regenerate(day: day)
        busy = false
        if case .failed(let reason) = outcome { notice = "The journal could not write that day: \(reason)" } else { refresh() }
    }

    /// The chat message for "Summarise" over a range. Nil, with a notice, when it has no entry.
    package func summaryRequest(_ range: JournalRange) -> String? {
        let text = api?.summaryRequest(range) ?? Self.summary(range, entries: fixed.values.sorted { $0.day < $1.day }, now: now(), calendar: calendar)
        notice = text == nil ? "No journal entries for \(range.label)." : nil
        return text
    }

    private static func summary(_ range: JournalRange, entries: [JournalEntry], now: Date, calendar: Calendar) -> String? {
        let keys = range.keys(now: now, calendar: calendar)
        let inRange = entries.filter { $0.day >= keys.first && $0.day <= keys.last }
        guard !inRange.isEmpty else { return nil }
        return inRange.map { "## \(JournalDay.title($0.day, calendar: calendar))\n\($0.body)" }.joined(separator: "\n\n")
    }
}
#endif
