import EventKit
import Foundation
import IronPetCore

/// The Mac's Calendar and Reminders for agents. Every read and write checks the macOS status first, and only `requestAccess(for:)` asks.
/// Each operation uses its own `EKEventStore`, made after the access check, so a grant that arrives later is seen at once.
extension EventKitCalendar: DeviceCalendarStore {
    func access(for app: DeviceApp) -> PermissionStatus {
        EventKitMapping.status(EKEventStore.authorizationStatus(for: app == .calendar ? .event : .reminder))
    }

    func requestAccess(for app: DeviceApp) async -> Bool {
        app == .calendar ? await Self.requestAccess() : await Self.requestRemindersAccess()
    }

    private func require(_ app: DeviceApp) throws {
        guard access(for: app) == .granted else {
            throw DeviceStoreError("macOS does not allow IronPet to use \(app.title). Turn it on in System Settings → Privacy & Security → \(app.permission.title).")
        }
    }

    func events(from: Date, to: Date) async throws -> [DeviceEvent] {
        try require(.calendar)
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).map(Self.value)
    }

    func addEvent(_ draft: DeviceEventDraft) async throws -> DeviceEvent {
        try require(.calendar)
        let store = EKEventStore()
        let calendars = store.calendars(for: .event).filter(\.allowsContentModifications)
        guard let index = EventKitMapping.choose(name: draft.calendar, among: calendars.map(\.title), defaultTitle: store.defaultCalendarForNewEvents?.title) else {
            throw DeviceStoreError("There is no calendar to add the event to.")
        }
        let event = EKEvent(eventStore: store)
        let dates = EventKitMapping.eventDates(draft)
        event.title = draft.title
        event.startDate = dates.start
        event.endDate = dates.end
        event.isAllDay = draft.isAllDay
        event.location = draft.location
        event.notes = draft.notes
        event.calendar = calendars[index]
        do { try store.save(event, span: .thisEvent) } catch { throw DeviceStoreError("Calendar did not save the event: \(error.localizedDescription)") }
        return Self.value(event)
    }

    func calendars() async throws -> [String] {
        try require(.calendar)
        return EKEventStore().calendars(for: .event).filter(\.allowsContentModifications).map(\.title)
    }

    func reminderLists() async throws -> [String] {
        try require(.reminders)
        return EKEventStore().calendars(for: .reminder).filter(\.allowsContentModifications).map(\.title)
    }

    func reminders(includeCompleted: Bool, list: String?) async throws -> [DeviceReminder] {
        try require(.reminders)
        let store = EKEventStore()
        let lists = list.map { name in store.calendars(for: .reminder).filter { $0.title.caseInsensitiveCompare(name) == .orderedSame } }
        let predicate = includeCompleted
            ? store.predicateForReminders(in: lists)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists)
        return await withCheckedContinuation { continuation in
            // `EKReminder` is not Sendable, so the values are made inside the completion handler.
            store.fetchReminders(matching: predicate) { found in
                continuation.resume(returning: (found ?? []).map(Self.value))
            }
        }
    }

    func addReminder(_ draft: DeviceReminderDraft) async throws -> DeviceReminder {
        try require(.reminders)
        let store = EKEventStore()
        let lists = store.calendars(for: .reminder).filter(\.allowsContentModifications)
        guard let index = EventKitMapping.choose(name: draft.list, among: lists.map(\.title), defaultTitle: store.defaultCalendarForNewReminders()?.title) else {
            throw DeviceStoreError("There is no list to add the reminder to.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = draft.title
        reminder.notes = draft.notes
        reminder.calendar = lists[index]
        if let due = draft.due { reminder.dueDateComponents = EventKitMapping.dueComponents(due) }
        if let alarm = EventKitMapping.alarmDate(draft) { reminder.addAlarm(EKAlarm(absoluteDate: alarm)) }
        do { try store.save(reminder, commit: true) } catch { throw DeviceStoreError("Reminders did not save the reminder: \(error.localizedDescription)") }
        return Self.value(reminder)
    }

    func completeReminder(id: String) async throws -> DeviceReminder {
        try require(.reminders)
        let store = EKEventStore()
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
            throw DeviceStoreError("There is no reminder with that id. Take the id from reminders_list.")
        }
        reminder.isCompleted = true
        do { try store.save(reminder, commit: true) } catch { throw DeviceStoreError("Reminders did not save the change: \(error.localizedDescription)") }
        return Self.value(reminder)
    }

    private static func value(_ event: EKEvent) -> DeviceEvent {
        EventKitMapping.event(identifier: event.eventIdentifier ?? event.calendarItemIdentifier, title: event.title, start: event.startDate,
                              end: event.endDate, isAllDay: event.isAllDay, location: event.location, notes: event.notes, calendar: event.calendar?.title)
    }

    private static func value(_ reminder: EKReminder) -> DeviceReminder {
        EventKitMapping.reminder(identifier: reminder.calendarItemIdentifier, title: reminder.title, due: reminder.dueDateComponents,
                                 isCompleted: reminder.isCompleted, list: reminder.calendar?.title, notes: reminder.notes)
    }
}
