import IronPetKit
import SwiftUI
import IronPetKit

/// One line of a conversation with the agent on this phone.
struct PhoneChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, tool, error }
    /// Kept with the stored line, so a reopened conversation logs each line once (`LocalChatStore`).
    var id = UUID()
    var role: Role
    var text: String
    /// For a tool line: the tool, the device and agent that asked for it and the device that ran it. Kept so a save writes it back.
    var run: ToolRun?
    /// Photos the user attached, kept in memory for the turn that sends them. A line read back from the store has none here and
    /// `photoCount` says how many the store holds.
    var photos: [AgentImage] = []
    var photoCount = 0

    /// `mac` is the Mac that runs the tool, for a tool of a Mac. The row names the tool and the Mac.
    static func toolLabel(_ name: String, mac: String? = nil) -> String {
        if let mac { return "\(name) on \(mac)" }
        switch name {
        case "inbox_add": return "Adding to the inbox"
        case "inbox_list": return "Reading the inbox"
        case "inbox_done", "inbox_remove": return "Updating the inbox"
        case "memory_search", "memory_read": return "Reading memory"
        case "calendar_events": return "Reading the calendar"
        case "reminder_add": return "Adding a reminder"
        case "web_fetch": return "Reading a web page"
        case "apps_search": return "Looking for an app action"
        case "apps_describe": return "Reading an app action"
        case "apps_call": return "Using your apps"
        case "memory_write": return "Saving to memory"
        case "load_skill": return "Loading a skill"
        default: return "Working"
        }
    }
}

struct PhoneAgentRow: View {
    let message: PhoneChatMessage
    /// "Ran on <device name>" for a tool line that ran on another device than the one that runs the session.
    var ranOn: String?

    var body: some View {
        switch message.role {
        case .user:
            Text(message.text).padding(10).background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12)).frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text((try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(message.text))
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            VStack(alignment: .leading, spacing: 2) {
                Label(message.text, systemImage: "wrench.and.screwdriver")
                if let ranOn {
                    Text(ranOn).padding(.leading, 22).foregroundStyle(.tertiary).accessibilityIdentifier("tool-ran-on")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        case .error:
            Text(message.text).font(.callout).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
