import Foundation
@testable import IronPetCore

/// A Calendar and Reminders store held in memory. It counts every read and write, so a test can say "nothing was read".
final class FakeDeviceStore: DeviceCalendarStore {
    var calendarAccess = PermissionStatus.granted
    var remindersAccess = PermissionStatus.granted
    var grantsOnRequest = true
    var events: [DeviceEvent] = []
    var reminderList: [DeviceReminder] = []
    var calendarNames = ["Work", "Home"]
    var listNames = ["Reminders", "Errands"]
    private(set) var reads = 0
    private(set) var requests: [DeviceApp] = []
    private(set) var addedEvents: [DeviceEventDraft] = []
    private(set) var addedReminders: [DeviceReminderDraft] = []
    private(set) var completed: [String] = []

    func access(for app: DeviceApp) -> PermissionStatus { app == .calendar ? calendarAccess : remindersAccess }

    func requestAccess(for app: DeviceApp) async -> Bool {
        requests.append(app)
        if grantsOnRequest { if app == .calendar { calendarAccess = .granted } else { remindersAccess = .granted } }
        return grantsOnRequest
    }

    func events(from: Date, to: Date) async throws -> [DeviceEvent] { reads += 1; return events }

    func addEvent(_ draft: DeviceEventDraft) async throws -> DeviceEvent {
        addedEvents.append(draft)
        return DeviceEvent(id: "new", title: draft.title, start: draft.start, end: draft.end, isAllDay: draft.isAllDay, location: draft.location,
                           notes: draft.notes, calendar: draft.calendar ?? calendarNames[0])
    }

    func reminders(includeCompleted: Bool, list: String?) async throws -> [DeviceReminder] { reads += 1; return reminderList }

    func addReminder(_ draft: DeviceReminderDraft) async throws -> DeviceReminder {
        addedReminders.append(draft)
        return DeviceReminder(id: "r-new", title: draft.title, due: draft.due, list: draft.list ?? listNames[0], notes: draft.notes)
    }

    func completeReminder(id: String) async throws -> DeviceReminder {
        completed.append(id)
        return DeviceReminder(id: id, title: "Done one", isCompleted: true, list: listNames[0])
    }

    func calendars() async throws -> [String] { calendarNames }
    func reminderLists() async throws -> [String] { listNames }
}

@MainActor
final class FakeDeviceApprover: AppsApprover {
    struct Question { var title: String; var detail: String; var offerAlways: Bool }
    var asked: [Question] = []
    var answer = AppsDecision(allow: true)
    func ask(title: String, detail: String, caller: String?, agent: String?, offerAlways: Bool) async -> AppsDecision {
        asked.append(Question(title: title, detail: detail, offerAlways: offerAlways))
        return answer
    }
}

enum DeviceAppsFixtures {
    static let berlin = TimeZone(identifier: "Europe/Berlin")!

    /// 2026-12-27 10:00 in Berlin.
    static var now: Date { DeviceDates(timeZone: berlin).parse("2026-12-27T10:00")!.date }

    static func date(_ text: String) -> Date { DeviceDates(timeZone: berlin).parse(text)!.date }
}
