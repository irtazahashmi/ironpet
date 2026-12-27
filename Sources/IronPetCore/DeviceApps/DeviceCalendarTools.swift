import Foundation

/// The tools that read and add to the Calendar and Reminders apps on this Mac. The device that owns the data decides everything here:
/// whether the app is connected, whether macOS allows access, and whether the user approves a write. Nothing in this file knows about
/// the MCP server or a Mac framework, so a client can offer the same definitions later.
@MainActor
package final class DeviceCalendarTools {
    /// The longest range `calendar_events` reads.
    static let maxDays = 62
    static let notesLimit = 500

    private let store: DeviceCalendarStore
    private let state: DeviceAppsStore
    private let approver: AppsApprover
    private let now: () -> Date
    private let timeZone: () -> TimeZone

    package init(store: DeviceCalendarStore, state: DeviceAppsStore, approver: AppsApprover, now: @escaping () -> Date = { Date() },
                 timeZone: @escaping () -> TimeZone = { TimeZone.current }) {
        self.store = store
        self.state = state
        self.approver = approver
        self.now = now
        self.timeZone = timeZone
    }

    private var dates: DeviceDates { DeviceDates(timeZone: timeZone()) }

    package func handles(_ name: String) -> Bool { DeviceToolNames.names.contains(name) }

    /// The MCP definitions of the tools of the apps that are connected, in the shape `RemoteTool` uses.
    package func definitions() -> [[String: Any]] {
        var list: [[String: Any]] = []
        if state.isConnected(.calendar) { list += Self.calendarDefinitions }
        if state.isConnected(.reminders) { list += Self.reminderDefinitions }
        return list
    }

    // MARK: Definitions

    private static let notice = AppsMCP.dataNotice
    private static let when = "`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM` in the Mac's time zone, or ISO 8601 with an offset such as `2026-12-28T09:30:00+01:00`."

    static var calendarDefinitions: [[String: Any]] {
        [
            ["name": DeviceToolNames.eventsName,
             "description": """
                In the Calendar app on this Mac, list the events that overlap a range: the title, start, end, calendar, location and notes of each. \
                Give `from` and `to`, or `days` from now. Without any, it lists the rest of today. A range is at most \(maxDays) days. \
                A date-only `to` includes that whole day. All-day events come with a date and `all_day: true`. \(notice)
                """,
             "inputSchema": ["type": "object", "properties": [
                "from": ["type": "string", "description": "Start of the range, " + when],
                "to": ["type": "string", "description": "End of the range, " + when + " A date alone covers that whole day."],
                "days": ["type": "integer", "minimum": 1, "maximum": 14, "description": "Instead of from and to: the next this many days from now."],
             ]]],
            ["name": DeviceToolNames.addEventName,
             "description": """
                In the Calendar app on this Mac, add an event. The user is asked first. Give `end` or `duration_minutes` (default 60). \
                For an all-day event set `all_day` and give dates. It cannot edit or delete events. \(notice)
                """,
             "inputSchema": ["type": "object", "required": ["title", "start"], "properties": [
                "title": ["type": "string"],
                "start": ["type": "string", "description": "When the event starts, " + when],
                "end": ["type": "string", "description": "When it ends, in the same forms. For an all-day event, its last day."],
                "duration_minutes": ["type": "integer", "minimum": 1, "description": "Instead of end. Default 60."],
                "all_day": ["type": "boolean"],
                "location": ["type": "string"],
                "notes": ["type": "string"],
                "calendar": ["type": "string", "description": "The calendar's name. Default: the Calendar app's default calendar."],
             ]]],
        ]
    }

    static var reminderDefinitions: [[String: Any]] {
        [
            ["name": DeviceToolNames.remindersName,
             "description": """
                In the Reminders app on this Mac, list reminders: the id, title, due date, list and notes of each. Open ones only, unless \
                `include_completed` is set. \(notice)
                """,
             "inputSchema": ["type": "object", "properties": [
                "list": ["type": "string", "description": "Only this list, by name."],
                "include_completed": ["type": "boolean", "description": "Default false."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 200, "description": "Default 50."],
             ]]],
            ["name": DeviceToolNames.addReminderName,
             "description": """
                In the Reminders app on this Mac, add a reminder. The user is asked first. A `due` with a time also sets an alarm at that time. \
                This is the user's own Reminders app. Use `inbox_add` for ironpet's own inbox. \(notice)
                """,
             "inputSchema": ["type": "object", "required": ["title"], "properties": [
                "title": ["type": "string"],
                "due": ["type": "string", "description": "`YYYY-MM-DD` for a day, or `YYYY-MM-DDTHH:MM` for a time in the Mac's time zone."],
                "notes": ["type": "string"],
                "list": ["type": "string", "description": "The list's name. Default: the Reminders app's default list."],
             ]]],
            ["name": DeviceToolNames.doneName,
             "description": """
                In the Reminders app on this Mac, mark a reminder done. The user is asked first. Take the `id` from reminders_list. \
                It cannot delete reminders. \(notice)
                """,
             "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": ["type": "string", "description": "From reminders_list."]]]],
        ]
    }

    // MARK: Calls

    package func call(_ name: String, _ arguments: [String: Any], caller: String?, agent: String?) async -> (text: String, isError: Bool) {
        guard let app = DeviceToolNames.app(for: name) else { return ("\(name) is not a Calendar or Reminders tool.", true) }
        guard state.isConnected(app) else {
            return ("\(app.title) is not connected. The user can connect it in Settings → Connect apps, under This Mac. Nothing was read or changed.", true)
        }
        guard store.access(for: app) == .granted else {
            return ("macOS does not allow IronPet to use \(app.title). The user can turn it on in System Settings → Privacy & Security → \(app.permission.title). Nothing was read or changed.", true)
        }
        do {
            switch name {
            case DeviceToolNames.eventsName: return try await events(arguments)
            case DeviceToolNames.addEventName: return try await addEvent(arguments, caller: caller, agent: agent)
            case DeviceToolNames.remindersName: return try await reminders(arguments)
            case DeviceToolNames.addReminderName: return try await addReminder(arguments, caller: caller, agent: agent)
            default: return try await done(arguments, caller: caller, agent: agent)
            }
        } catch let error as ArgumentError {
            return ("Not run. \(error.message) Nothing was changed.", true)
        } catch {
            return ("\(app.title) could not run \(name): \(error.localizedDescription)", true)
        }
    }

    private struct ArgumentError: Error { var message: String }

    private func events(_ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let dates = dates
        let current = now()
        var from = current, to = dates.addingDays(1, to: dates.startOfDay(current))
        if let days = try Self.integer(arguments["days"], "days") {
            guard (1...14).contains(days) else { throw ArgumentError(message: "days must be from 1 to 14.") }
            guard arguments["from"] == nil, arguments["to"] == nil else { throw ArgumentError(message: "Give days, or from and to, not both.") }
            to = dates.addingDays(days, to: current)
        } else {
            if let text = try Self.string(arguments["from"], "from") {
                guard let parsed = dates.parse(text) else { throw ArgumentError(message: "from must be \(Self.when)") }
                from = parsed.date
                // Without a `to`, a date-only `from` covers that day, and a time covers the rest of that day.
                to = dates.addingDays(1, to: dates.startOfDay(from))
            }
            if let text = try Self.string(arguments["to"], "to") {
                guard let parsed = dates.parse(text) else { throw ArgumentError(message: "to must be \(Self.when)") }
                to = parsed.dateOnly ? dates.addingDays(1, to: parsed.date) : parsed.date
            }
        }
        guard to > from else { throw ArgumentError(message: "to must be after from.") }
        guard to.timeIntervalSince(from) <= Double(Self.maxDays) * 86400 + 3600 else { throw ArgumentError(message: "The range is at most \(Self.maxDays) days.") }
        let found = try await store.events(from: from, to: to).filter { $0.start < to && ($0.end > from || $0.start >= from) }
        let sorted = found.sorted { ($0.start, $0.title) < ($1.start, $1.title) }
        let list = sorted.map { eventJSON($0, dates) }
        return (Self.json(["time_zone": dates.timeZone.identifier, "from": dates.iso(from), "to": dates.iso(to), "count": list.count, "events": list]), false)
    }

    private func eventJSON(_ event: DeviceEvent, _ dates: DeviceDates) -> [String: Any] {
        var entry: [String: Any] = ["id": event.id, "title": event.title, "all_day": event.isAllDay, "calendar": event.calendar]
        if event.isAllDay {
            entry["start"] = dates.day(event.start)
            entry["end"] = dates.lastDay(start: event.start, end: event.end)
        } else {
            entry["start"] = dates.iso(event.start)
            entry["end"] = dates.iso(event.end)
        }
        if let location = event.location, !location.isEmpty { entry["location"] = location }
        if let notes = event.notes, !notes.isEmpty { entry["notes"] = Self.cut(notes, Self.notesLimit) }
        return entry
    }

    private func addEvent(_ arguments: [String: Any], caller: String?, agent: String?) async throws -> (text: String, isError: Bool) {
        let dates = dates
        guard let title = try Self.string(arguments["title"], "title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw ArgumentError(message: "title is required.")
        }
        guard let startText = try Self.string(arguments["start"], "start") else { throw ArgumentError(message: "start is required.") }
        guard let start = dates.parse(startText) else { throw ArgumentError(message: "start must be \(Self.when)") }
        let allDay = try Self.bool(arguments["all_day"], "all_day") ?? false
        let endText = try Self.string(arguments["end"], "end")
        let duration = try Self.integer(arguments["duration_minutes"], "duration_minutes")
        if endText != nil, duration != nil { throw ArgumentError(message: "Give end or duration_minutes, not both.") }
        var from = start.date, to: Date
        if allDay {
            from = dates.startOfDay(start.date)
            var last = from
            if let endText {
                guard let end = dates.parse(endText) else { throw ArgumentError(message: "end must be \(Self.when)") }
                last = dates.startOfDay(end.date)
            }
            guard last >= from else { throw ArgumentError(message: "end is before start.") }
            to = dates.addingDays(1, to: last)
        } else if let endText {
            guard let end = dates.parse(endText) else { throw ArgumentError(message: "end must be \(Self.when)") }
            // A date-only end of a timed event is the start of that day, which is almost never meant.
            guard !end.dateOnly else { throw ArgumentError(message: "end needs a time unless all_day is set.") }
            to = end.date
            guard to > from else { throw ArgumentError(message: "end must be after start.") }
        } else {
            guard !start.dateOnly else { throw ArgumentError(message: "start needs a time unless all_day is set.") }
            let minutes = duration ?? 60
            guard minutes >= 1, minutes <= 60 * 24 * 7 else { throw ArgumentError(message: "duration_minutes must be from 1 to 10080.") }
            to = from.addingTimeInterval(Double(minutes) * 60)
        }
        let calendars = try await store.calendars()
        let calendar = try Self.pick(arguments["calendar"], "calendar", among: calendars)
        let draft = DeviceEventDraft(title: title, start: from, end: to, isAllDay: allDay, location: try Self.string(arguments["location"], "location"),
                                     notes: try Self.string(arguments["notes"], "notes"), calendar: calendar)
        if let declined = await ask(DeviceToolNames.addEventName, in: .calendar, title: "Add an event to Calendar on this Mac?", arguments: arguments, caller: caller, agent: agent) {
            return declined
        }
        let added = try await store.addEvent(draft)
        return (Self.json(["added": true, "event": eventJSON(added, dates)]), false)
    }

    private func reminders(_ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let dates = dates
        let lists = try await store.reminderLists()
        let list = try Self.pick(arguments["list"], "list", among: lists)
        let includeCompleted = try Self.bool(arguments["include_completed"], "include_completed") ?? false
        let limit = try Self.integer(arguments["limit"], "limit") ?? 50
        guard (1...200).contains(limit) else { throw ArgumentError(message: "limit must be from 1 to 200.") }
        let found = try await store.reminders(includeCompleted: includeCompleted, list: list)
            .filter { (includeCompleted || !$0.isCompleted) && (list == nil || $0.list == list) }
        let shown = found.prefix(limit).map { reminderJSON($0, dates) }
        var result: [String: Any] = ["time_zone": dates.timeZone.identifier, "count": shown.count, "reminders": Array(shown)]
        if found.count > limit { result["more"] = found.count - limit }
        return (Self.json(result), false)
    }

    private func reminderJSON(_ reminder: DeviceReminder, _ dates: DeviceDates) -> [String: Any] {
        var entry: [String: Any] = ["id": reminder.id, "title": reminder.title, "completed": reminder.isCompleted, "list": reminder.list]
        if let due = reminder.due { entry["due"] = dates.text(of: due) }
        if let notes = reminder.notes, !notes.isEmpty { entry["notes"] = Self.cut(notes, Self.notesLimit) }
        return entry
    }

    private func addReminder(_ arguments: [String: Any], caller: String?, agent: String?) async throws -> (text: String, isError: Bool) {
        let dates = dates
        guard let title = try Self.string(arguments["title"], "title")?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw ArgumentError(message: "title is required.")
        }
        var due: DeviceDue?, alarm: Date?
        if let text = try Self.string(arguments["due"], "due") {
            guard let parsed = dates.parse(text) else { throw ArgumentError(message: "due must be `YYYY-MM-DD` or `YYYY-MM-DDTHH:MM` in the Mac's time zone.") }
            due = dates.due(parsed)
            alarm = parsed.dateOnly ? nil : parsed.date
        }
        let lists = try await store.reminderLists()
        let list = try Self.pick(arguments["list"], "list", among: lists)
        let draft = DeviceReminderDraft(title: title, due: due, alarm: alarm, notes: try Self.string(arguments["notes"], "notes"), list: list)
        if let declined = await ask(DeviceToolNames.addReminderName, in: .reminders, title: "Add a reminder to Reminders on this Mac?", arguments: arguments, caller: caller, agent: agent) {
            return declined
        }
        let added = try await store.addReminder(draft)
        return (Self.json(["added": true, "reminder": reminderJSON(added, dates)]), false)
    }

    private func done(_ arguments: [String: Any], caller: String?, agent: String?) async throws -> (text: String, isError: Bool) {
        guard let id = try Self.string(arguments["id"], "id"), !id.isEmpty else { throw ArgumentError(message: "id is required. Take it from reminders_list.") }
        if let declined = await ask(DeviceToolNames.doneName, in: .reminders, title: "Mark a reminder done in Reminders on this Mac?", arguments: arguments, caller: caller, agent: agent) {
            return declined
        }
        let completed = try await store.completeReminder(id: id)
        return (Self.json(["completed": true, "reminder": reminderJSON(completed, dates)]), false)
    }

    // MARK: Approval

    static let declined = "The user declined, so nothing was changed."

    /// Asks unless the user chose Always allow for the tool. Returns the answer to give when the user declines, nil when it may run.
    private func ask(_ tool: String, in app: DeviceApp, title: String, arguments: [String: Any], caller: String?, agent: String?) async -> (text: String, isError: Bool)? {
        if state.isAllowed(tool, in: app) { return nil }
        let decision = await approver.ask(title: title, detail: Self.detail(tool, arguments), caller: caller, agent: agent, offerAlways: true)
        guard decision.allow else { return (Self.declined, false) }
        // The user may have disconnected the app while the question was open.
        guard state.isConnected(app) else { return ("\(app.title) was disconnected, so nothing was changed.", true) }
        if decision.always { state.allow(tool, in: app) }
        return nil
    }

    private static func detail(_ tool: String, _ arguments: [String: Any]) -> String {
        let shown = AppsService.text(arguments)
        let limit = 4000
        let body = shown.count > limit ? String(shown.prefix(limit)) + "\n... \(shown.count - limit) more characters not shown." : shown
        return "\(tool)\n\(arguments.isEmpty ? "No arguments." : body)"
    }

    // MARK: Argument helpers

    private static func string(_ value: Any?, _ name: String) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw ArgumentError(message: "\(name) must be text.") }
        return text
    }

    private static func bool(_ value: Any?, _ name: String) throws -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        guard let flag = value as? Bool else { throw ArgumentError(message: "\(name) must be true or false.") }
        return flag
    }

    private static func integer(_ value: Any?, _ name: String) throws -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? Int { return number }
        if let number = value as? Double, number == number.rounded() { return Int(number) }
        if let text = value as? String, let number = Int(text) { return number }
        throw ArgumentError(message: "\(name) must be a whole number.")
    }

    /// The name of an existing calendar or list, matched without regard to case. Nil when none is asked for.
    private static func pick(_ value: Any?, _ name: String, among names: [String]) throws -> String? {
        guard let text = try string(value, name), !text.isEmpty else { return nil }
        if let match = names.first(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) { return match }
        throw ArgumentError(message: "There is no \(name) named \"\(text)\". The names are: \(names.isEmpty ? "none" : names.joined(separator: ", ")).")
    }

    private static func cut(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "..." : text
    }

    private static func json(_ value: [String: Any]) -> String { AppsService.text(value) }
}
