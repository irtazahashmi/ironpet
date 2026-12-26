import Foundation

/// The texts in the Mac app that name a pet. Each takes the name, so a view passes the one it should show: the main pet's name
/// from `SettingsAPI.live.config.pet.name` for texts about the app, or `chatName` for a text about one chat.
enum PetCopy {
    /// The pet a chat is with: the agent's own name, else the main pet's.
    static func chatName(agentName: String?, mainName: String) -> String { agentName ?? mainName }

    static func memoryFolderTooltip(_ name: String) -> String { "Open the notes \(name) keeps about you and your projects" }
    static func projectPickerNote(_ name: String) -> String { "\(name) runs the agent in that folder" }
    static func timelineEmpty(_ name: String) -> String { "\(name) writes today's entry after your first hour of activity." }
    static func notificationsEmpty(_ name: String) -> String { "Every bubble \(name) shows is kept here with its full text and links." }
    static func memoryEmpty(_ name: String) -> String {
        "\(name) writes a page for each person, project and tool it learns about from your chats and meetings. Pages appear after the first learning pass."
    }
    static func memoryTypeEmpty(_ name: String) -> String { "Pages of this type appear once \(name) learns about one." }
    static func aboutYouHint(_ name: String) -> String { "\(name) learns your name from your mail accounts and chats. Leave it empty to clear it." }
    static func forgetValueHelp(_ value: String, _ name: String) -> String { "Remove \(value); \(name) will not learn it again" }
    static func callRecordingFooter(_ name: String) -> String {
        "When another app, such as WhatsApp, Zoom or a browser, uses your microphone for about 10 seconds, \(name) asks whether to record the call. Nothing is recorded until you click Record."
    }
    static func calendarNotesFooter(_ name: String) -> String {
        "Off by default. Turning it on asks macOS for access to your calendar. About 5 minutes before an event that has a location and no Zoom, Teams, Meet or other call link, \(name) asks whether to record it in the room, and names the meeting after the event. IronPet reads event titles, locations, links and notes on this Mac only, and changes nothing in your calendar. Nothing is recorded until you click Record in the room."
    }
}
