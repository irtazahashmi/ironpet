import EventKit
import Foundation
import IronPetCore

/// Every EventKit-to-value mapping and every value-to-EventKit field choice for `EventKitCalendar`'s `DeviceCalendarStore`, as pure
/// functions over plain values. Nothing here creates an `EKEventStore`, so tests cover it without touching the user's calendar.
enum EventKitMapping {
    /// `.writeOnly` cannot read, so it counts as not granted, as `MacPermissionProbe` does.
    static func status(_ raw: EKAuthorizationStatus) -> PermissionStatus {
        switch raw {
        case .fullAccess: .granted
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    // MARK: Events

    static func event(identifier: String, title: String?, start: Date, end: Date?, isAllDay: Bool, location: String?, notes: String?,
                      calendar: String?) -> DeviceEvent {
        DeviceEvent(id: identifier, title: title ?? "", start: start, end: end ?? start, isAllDay: isAllDay, location: nonEmpty(location),
                    notes: nonEmpty(notes), calendar: calendar ?? "")
    }

    /// The start and end to give EventKit. An all-day draft ends at the start of the day after its last day, and EventKit wants a moment on
    /// the last day, so one second is taken off.
    static func eventDates(_ draft: DeviceEventDraft) -> (start: Date, end: Date) {
        if draft.isAllDay { return (draft.start, max(draft.start, draft.end.addingTimeInterval(-1))) }
        return (draft.start, draft.end)
    }

    // MARK: Reminders

    static func due(_ components: DateComponents?) -> DeviceDue? {
        guard let components, let year = components.year, let month = components.month, let day = components.day else { return nil }
        let hasTime = components.hour != nil
        return DeviceDue(year: year, month: month, day: day, hour: components.hour, minute: hasTime ? components.minute ?? 0 : nil,
                         timeZone: hasTime ? components.timeZone?.identifier : nil)
    }

    /// A date-only due date has no hour and minute. A timed one carries its zone.
    static func dueComponents(_ due: DeviceDue) -> DateComponents {
        var components = DateComponents(year: due.year, month: due.month, day: due.day)
        if let hour = due.hour {
            components.hour = hour
            components.minute = due.minute ?? 0
            if let id = due.timeZone { components.timeZone = TimeZone(identifier: id) }
        }
        return components
    }

    static func reminder(identifier: String, title: String?, due: DateComponents?, isCompleted: Bool, list: String?, notes: String?) -> DeviceReminder {
        DeviceReminder(id: identifier, title: title ?? "", due: Self.due(due), isCompleted: isCompleted, list: list ?? "", notes: nonEmpty(notes))
    }

    /// The moment of the alarm a draft asks for: only a timed due date has one.
    static func alarmDate(_ draft: DeviceReminderDraft) -> Date? {
        guard draft.due?.hasTime == true else { return nil }
        return draft.alarm
    }

    // MARK: Names

    /// The index of the calendar or list to use: the named one, else the default, else the first that can be changed.
    static func choose(name: String?, among titles: [String], defaultTitle: String?) -> Int? {
        if let name { return titles.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame } }
        if let defaultTitle, let index = titles.firstIndex(of: defaultTitle) { return index }
        return titles.isEmpty ? nil : 0
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}
