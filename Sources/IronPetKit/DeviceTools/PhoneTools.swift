import Foundation

private func answer(_ lines: [String]) -> String { lines.joined(separator: "\n") }

public struct CalendarEntry: Equatable, Sendable {
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var location: String?

    public init(title: String, start: Date, end: Date, allDay: Bool = false, location: String? = nil) {
        self.title = title; self.start = start; self.end = end; self.allDay = allDay; self.location = location
    }
}

/// The phone's calendar and reminders. The app implements it with EventKit, which asks the user for permission the first time a method runs.
public protocol DeviceCalendarHost: Sendable {
    func events(from start: Date, to end: Date) async throws -> [CalendarEntry]
    func addReminder(title: String, due: Date?) async throws
}

/// `calendar_events` and `reminder_add`. They run behind the iOS permission prompts, and a refusal comes back as the tool's answer.
public enum CalendarTools {
    public static func all(_ host: any DeviceCalendarHost, now: @escaping @Sendable () -> Date = { Date() }) -> [any AgentTool] {
        [Events(host: host, now: now), AddReminder(host: host)]
    }

    struct Events: AgentTool {
        let host: any DeviceCalendarHost
        let now: @Sendable () -> Date
        var name: String { "calendar_events" }
        var detail: String { "List the user's calendar events from now for the next days (1 to 14, default 1)." }
        var schema: [String: AgentJSON] { Self.objectSchema(["days": Self.property("integer", "How many days ahead, 1 to 14")]) }
        func run(_ arguments: [String: Any]) async throws -> String {
            let days = min(14, max(1, Int(AgentArguments.string(arguments, "days") ?? "") ?? 1))
            let start = now()
            let events = try await host.events(from: start, to: start.addingTimeInterval(Double(days) * 86_400))
            guard !events.isEmpty else { return "No events in the next \(days) day\(days == 1 ? "" : "s")." }
            let format = ISO8601DateFormatter()
            return answer(events.map { "- \($0.title), \($0.allDay ? "all day " + format.string(from: $0.start).prefix(10) : format.string(from: $0.start))" + ($0.location.map { ", at \($0)" } ?? "") })
        }
    }

    struct AddReminder: AgentTool {
        let host: any DeviceCalendarHost
        var name: String { "reminder_add" }
        var detail: String { "Add a reminder to the iOS Reminders app." }
        var schema: [String: AgentJSON] {
            Self.objectSchema(["title": Self.property("string", "The reminder"), "due": Self.property("string", "Date as YYYY-MM-DD, optional")], required: ["title"])
        }
        func run(_ arguments: [String: Any]) async throws -> String {
            let title = try AgentArguments.required(arguments, "title")
            var due: Date?
            if let text = AgentArguments.string(arguments, "due") {
                let parts = text.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 3 else { throw AgentError("due must be YYYY-MM-DD") }
                var components = DateComponents()
                components.year = parts[0]; components.month = parts[1]; components.day = parts[2]; components.hour = 9
                due = Calendar(identifier: .gregorian).date(from: components)
            }
            try await host.addReminder(title: title, due: due)
            return "Added the reminder \"\(title)\"."
        }
    }
}
