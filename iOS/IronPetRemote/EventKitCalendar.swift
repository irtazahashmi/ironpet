import EventKit
import Foundation
import IronPetKit

/// The phone's calendar and reminders through EventKit, for the tools the server calls. The permission prompt appears the first time a tool
/// needs the access, and a refusal is the tool's answer, so the server can tell the user where to turn it on.
// @unchecked Sendable: EKEventStore is documented as usable from any thread and the class holds nothing else.
final class EventKitCalendar: DeviceCalendarHost, @unchecked Sendable {
    private let store = EKEventStore()

    func events(from start: Date, to end: Date) async throws -> [CalendarEntry] {
        guard try await store.requestFullAccessToEvents() else { throw AgentError("Calendar access is off. Turn it on for IronPet in Settings, Privacy, Calendars.") }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).sorted { $0.startDate < $1.startDate }.prefix(40).map {
            CalendarEntry(title: $0.title ?? "Untitled", start: $0.startDate, end: $0.endDate, allDay: $0.isAllDay, location: $0.location)
        }
    }

    func addReminder(title: String, due: Date?) async throws {
        guard try await store.requestFullAccessToReminders() else { throw AgentError("Reminders access is off. Turn it on for IronPet in Settings, Privacy, Reminders.") }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = store.defaultCalendarForNewReminders()
        if let due { reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due) }
        try store.save(reminder, commit: true)
    }
}
