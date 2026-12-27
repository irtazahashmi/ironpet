import Foundation

/// The names of the Mac Calendar and Reminders tools, which the approval rules and the MCP endpoint need without the tools themselves.
package enum DeviceToolNames {
    package static let eventsName = "calendar_events"
    package static let addEventName = "calendar_add"
    package static let remindersName = "reminders_list"
    package static let addReminderName = "reminder_add"
    package static let doneName = "reminder_done"

    package static let calendarNames: [String] = [eventsName, addEventName]
    package static let reminderNames: [String] = [remindersName, addReminderName, doneName]
    package static let names: Set<String> = Set(calendarNames + reminderNames)
    /// The tools that change the app's data, which ask first unless the user chose Always allow.
    package static let writeNames: Set<String> = [addEventName, addReminderName, doneName]

    package static func app(for tool: String) -> DeviceApp? {
        if calendarNames.contains(tool) { return .calendar }
        return reminderNames.contains(tool) ? .reminders : nil
    }

}
