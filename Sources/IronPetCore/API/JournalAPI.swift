import Foundation
#if canImport(Combine)
import Combine
#endif

/// What a "Summarise" asks about.
package enum JournalRange: Equatable {
    case day(String)
    case thisWeek
    case lastWeek
    case thisMonth
    case lastMonth
    case days(first: String, last: String)

    package var label: String {
        switch self {
        case .day(let key): return JournalDay.title(key)
        case .thisWeek: return "this week"
        case .lastWeek: return "last week"
        case .thisMonth: return "this month"
        case .lastMonth: return "last month"
        case .days(let first, let last): return "\(first) to \(last)"
        }
    }

    /// The first and last day key, both included.
    package func keys(now: Date, calendar: Calendar) -> (first: String, last: String) {
        func key(_ date: Date) -> String { JournalDay.key(date, calendar: calendar) }
        switch self {
        case .day(let key): return (key, key)
        case .days(let first, let last): return (first, last)
        case .thisWeek, .lastWeek:
            let this = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
            guard self == .lastWeek, let before = calendar.date(byAdding: .day, value: -7, to: this) else { return (key(this), key(now)) }
            return (key(before), key(calendar.date(byAdding: .day, value: -1, to: this) ?? this))
        case .thisMonth, .lastMonth:
            let this = calendar.dateInterval(of: .month, for: now)?.start ?? calendar.startOfDay(for: now)
            guard self == .lastMonth, let before = calendar.date(byAdding: .month, value: -1, to: this) else { return (key(this), key(now)) }
            return (key(before), key(calendar.date(byAdding: .day, value: -1, to: this) ?? this))
        }
    }
}

/// The daily journal as clients see it: the entries, a request to write one again, the text of a "Summarise" and the `journal_get` tool.
/// The job that writes the entries is `JournalService`; only this type reads the store for a client.
@MainActor
package final class JournalAPI {
    package let changes = ChangeSignal()
    private let store: JournalStore
    private let service: JournalService?
    private let settings: @MainActor () -> Config.Journal
    package var now: () -> Date = Date.init
    package var calendar: Calendar = .current

    package init(store: JournalStore, service: JournalService? = nil, settings: @escaping @MainActor () -> Config.Journal = { ConfigStore.shared.config.journal }) {
        self.store = store
        self.service = service
        self.settings = settings
        service?.onChange = { [weak self] in self?.changes.send() }
    }

    package var enabled: Bool { settings().enabled }

    /// Why the last write failed, until the next one works.
    package var lastError: String? { service?.lastError }

    /// Every entry, newest first.
    package func days() -> [JournalEntry] { store.recent() }

    package func entry(day: String) -> JournalEntry? { store.entry(day) }

    /// The entries of the days from `first` to `last`, oldest first.
    package func entries(from first: String, to last: String) -> [JournalEntry] { store.entries(from: first, to: last) }

    /// Writes the day's entry again now, also when the day is finished.
    @discardableResult
    package func regenerate(day: String) async -> JournalService.Outcome {
        guard let service else { return .skipped("the journal is not available") }
        let today = JournalDay.key(now(), calendar: calendar)
        let outcome = await service.write(day: day, mode: day == today ? .hourly : .final, force: true)
        changes.send()
        return outcome
    }

    package func clear() {
        store.clear()
        changes.send()
    }

    // MARK: Summarise

    /// The chat message for "Summarise" over a range: the entries of those days and what to do with them. Nil when the range has no entry.
    package func summaryRequest(_ range: JournalRange) -> String? {
        let keys = range.keys(now: now(), calendar: calendar)
        let entries = store.entries(from: keys.first, to: keys.last)
        guard !entries.isEmpty else { return nil }
        var parts = ["Summarise \(range.label) for me in five lines or fewer: what I worked on, what got done and what is still open. "
            + "Use only the journal entries below and say so when they leave something out.", ""]
        for entry in entries { parts += ["## \(JournalDay.title(entry.day, calendar: calendar))", entry.body, ""] }
        return parts.joined(separator: "\n")
    }

    // MARK: journal_get

    /// The `journal_get` tool, which reads loose JSON arguments.
    package func callTool(_ name: String, _ args: [String: Any]) -> Result<Any, ScreenMCP.Failure> {
        guard name == "journal_get" else { return .failure(ScreenMCP.Failure(message: "unknown tool \(name)")) }
        let now = now(), calendar = calendar
        func text(_ key: String) -> String? { (args[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } }
        func day(_ key: String) -> Result<Date?, ScreenMCP.Failure> {
            guard let raw = text(key) else { return .success(nil) }
            guard let date = ScreenMCP.parse(raw, now: now, calendar: calendar) else {
                return .failure(ScreenMCP.Failure(message: "\(key) is not a day: \(raw). Use today, yesterday, 2026-11-18 or an age such as 3d."))
            }
            return .success(date)
        }
        let date: Date?, since: Date?, until: Date?
        switch (day("date"), day("since"), day("until")) {
        case (.failure(let error), _, _), (_, .failure(let error), _), (_, _, .failure(let error)): return .failure(error)
        case (.success(let a), .success(let b), .success(let c)): (date, since, until) = (a, b, c)
        }
        let first: Date, last: Date
        if let date {
            (first, last) = (date, date)
        } else if let since {
            (first, last) = (since, until ?? now)
        } else {
            return .failure(ScreenMCP.Failure(message: "give date for one day, or since (and until) for a range"))
        }
        guard first <= last else { return .failure(ScreenMCP.Failure(message: "since is after until")) }
        let keys = JournalDay.keys(from: first, to: last, calendar: calendar)
        guard keys.count <= JournalMCP.maxDays else { return .failure(ScreenMCP.Failure(message: "a range is at most \(JournalMCP.maxDays) days")) }
        let entries = store.entries(from: keys[0], to: keys[keys.count - 1])
        var result: [String: Any] = ["count": entries.count, "entries": entries.map { row($0, calendar) }]
        if entries.isEmpty {
            result["note"] = "No journal entry for \(keys.count == 1 ? keys[0] : "\(keys[0]) to \(keys[keys.count - 1])"). "
                + "The journal only holds days with activity, and only while it is on. Try screen_search for the detail."
        }
        return .success(result)
    }

    private func row(_ entry: JournalEntry, _ calendar: Calendar) -> [String: Any] {
        var row: [String: Any] = ["date": entry.day, "title": JournalDay.title(entry.day, calendar: calendar), "entry": entry.body,
                                  "finished": entry.finalized, "updated": ScreenMCP.format(entry.updated, calendar),
                                  "screen_recorded": entry.screenRecorded]
        if !entry.times.isEmpty { row["time_per_project"] = entry.times.map { ["project": $0.name, "minutes": $0.minutes] } }
        return row
    }
}

#if canImport(Combine)
extension JournalAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
