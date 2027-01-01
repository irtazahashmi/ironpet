import IronPetKit
import SwiftUI

/// One line of a synced session, as `SyncedLineRow` draws it.
struct PhoneChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, tool, error }
    /// Kept with the stored line, so a reopened conversation logs each line once (`CachedChatStore`).
    var id = UUID()
    var role: Role
    var text: String
    /// For a tool line: the tool, the device and agent that asked for it and the device that ran it. Kept so a save writes it back.
    var run: ToolRun?
}

struct SyncedLineRow: View {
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
