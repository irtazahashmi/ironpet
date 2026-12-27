import Foundation

/// A built-in Mac app the user can connect for agents. Only the user connects one: no tool and no setting changes it.
package enum DeviceApp: String, CaseIterable, Codable, Sendable {
    case calendar, reminders

    package var title: String { self == .calendar ? "Calendar" : "Reminders" }

    /// The macOS permission the app's data sits behind.
    package var permission: SystemPermission { self == .calendar ? .calendars : .reminders }
}

/// One event as the Calendar app holds it. A plain value, so tests and clients need no framework.
package struct DeviceEvent: Equatable, Sendable {
    package var id: String
    package var title: String
    package var start: Date
    /// The end of the event. For an all-day event it is the start of the day after the last day, or any moment on the last day.
    package var end: Date
    package var isAllDay: Bool
    package var location: String?
    package var notes: String?
    package var calendar: String

    package init(id: String, title: String, start: Date, end: Date, isAllDay: Bool = false, location: String? = nil, notes: String? = nil,
                 calendar: String) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.location = location
        self.notes = notes
        self.calendar = calendar
    }
}

/// An event to add. `end` of an all-day event is the start of the day after its last day.
package struct DeviceEventDraft: Equatable, Sendable {
    package var title: String
    package var start: Date
    package var end: Date
    package var isAllDay: Bool
    package var location: String?
    package var notes: String?
    /// The calendar's name, or nil for the store's default calendar.
    package var calendar: String?

    package init(title: String, start: Date, end: Date, isAllDay: Bool = false, location: String? = nil, notes: String? = nil, calendar: String? = nil) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.location = location
        self.notes = notes
        self.calendar = calendar
    }
}

/// The day, and the time when there is one, a reminder is due. Hour and minute are nil for a date-only due date.
package struct DeviceDue: Equatable, Sendable {
    package var year: Int
    package var month: Int
    package var day: Int
    package var hour: Int?
    package var minute: Int?
    /// The zone the time is in. Nil means the Mac's own zone.
    package var timeZone: String?

    package init(year: Int, month: Int, day: Int, hour: Int? = nil, minute: Int? = nil, timeZone: String? = nil) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.timeZone = timeZone
    }

    package var hasTime: Bool { hour != nil }
}

package struct DeviceReminder: Equatable, Sendable {
    package var id: String
    package var title: String
    package var due: DeviceDue?
    package var isCompleted: Bool
    package var list: String
    package var notes: String?

    package init(id: String, title: String, due: DeviceDue? = nil, isCompleted: Bool = false, list: String, notes: String? = nil) {
        self.id = id
        self.title = title
        self.due = due
        self.isCompleted = isCompleted
        self.list = list
        self.notes = notes
    }
}

/// A reminder to add. `alarm` is set only when the due date has a time, and is that moment.
package struct DeviceReminderDraft: Equatable, Sendable {
    package var title: String
    package var due: DeviceDue?
    package var alarm: Date?
    package var notes: String?
    /// The list's name, or nil for the store's default list.
    package var list: String?

    package init(title: String, due: DeviceDue? = nil, alarm: Date? = nil, notes: String? = nil, list: String? = nil) {
        self.title = title
        self.due = due
        self.alarm = alarm
        self.notes = notes
        self.list = list
    }
}

/// A failure with text an agent can act on.
package struct DeviceStoreError: Error, LocalizedError, Equatable, Sendable {
    package var message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

/// The Mac's Calendar and Reminders data. The Mac adapter is `EventKitCalendar` in `Sources/IronPet`. An implementation checks macOS
/// access before every read and write, and asks for it only in `requestAccess(for:)`.
package protocol DeviceCalendarStore {
    /// What macOS says about the app's data. `.writeOnly` calendar access cannot read events, so it is not `.granted`.
    func access(for app: DeviceApp) -> PermissionStatus
    /// Asks macOS, which shows its prompt when it still can. True when access is granted.
    func requestAccess(for app: DeviceApp) async -> Bool
    /// Events that overlap the range, in any calendar.
    func events(from: Date, to: Date) async throws -> [DeviceEvent]
    func addEvent(_ draft: DeviceEventDraft) async throws -> DeviceEvent
    func reminders(includeCompleted: Bool, list: String?) async throws -> [DeviceReminder]
    func addReminder(_ draft: DeviceReminderDraft) async throws -> DeviceReminder
    func completeReminder(id: String) async throws -> DeviceReminder
    /// The names of the calendars events can be added to.
    func calendars() async throws -> [String]
    func reminderLists() async throws -> [String]
}
