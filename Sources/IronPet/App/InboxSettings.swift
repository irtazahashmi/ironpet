import IronPetCore
import SwiftUI

/// Settings → Inbox: the switches for what the scan reads (chats, meetings and the screen), and the review that checks open items at their source.
struct InboxSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live

    var body: some View {
        let tasks = store.config.tasks
        Form {
            Section {
                Toggle("Add from chats", isOn: Binding(
                    get: { tasks.inboxScan }, set: { on in store.update { $0.tasks.inboxScan = on } }))
                    .help("Sends the chat messages that are new to the agent of that chat.")
                Toggle("Add from meetings", isOn: Binding(
                    get: { tasks.meetingSuggestions }, set: { on in store.update { $0.tasks.meetingSuggestions = on } }))
                    .help("When a meeting summary is written, sends the action items it marks as yours to the summary agent.")
                Stepper {
                    Text("Scan every \(Self.interval(tasks.inboxScanMinutes))")
                } onIncrement: {
                    let m = tasks.inboxScanMinutes
                    store.update { $0.tasks.inboxScanMinutes = min(Config.Tasks.inboxScanMinutesRange.upperBound, m < 60 ? m + 15 : m + 60) }
                } onDecrement: {
                    let m = tasks.inboxScanMinutes
                    store.update { $0.tasks.inboxScanMinutes = max(Config.Tasks.inboxScanMinutesRange.lowerBound, m > 60 ? m - 60 : m - 15) }
                }
                .disabled(!tasks.inboxScan && !tasks.inboxScanScreen)
                .help("Chats and the screen are read on this schedule. A meeting is read when its summary is written.")
                Toggle("Add from the screen", isOn: Binding(
                    get: { tasks.inboxScanScreen }, set: { on in store.update { $0.tasks.inboxScanScreen = on } }))
                    .disabled(!store.config.screenCapture.enabled && !tasks.inboxScanScreen)
                    .help("Also reads the text of the screen captures that screen capture saves. Needs screen capture to be on.")
                Toggle("Show bubbles", isOn: Binding(
                    get: { tasks.inboxScanBubbles }, set: { on in store.update { $0.tasks.inboxScanBubbles = on } }))
                    .disabled(!tasks.inboxScan && !tasks.inboxScanScreen)
            } footer: {
                Text("Chats and the screen are off by default, since each scan sends text to an agent. The chat goes to its own agent, the screen text to the agent of the current chat and a meeting's action items to the summary agent. The agent only answers: it can add an item or add information to one, and never marks anything done. An item already in the Inbox is not added again, and one you removed does not come back. Apps on the screen capture skip list and secure fields are never read.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Check open items at their source", isOn: Binding(
                    get: { tasks.inboxReview }, set: { on in store.update { $0.tasks.inboxReview = on } }))
                Stepper {
                    Text("Review every \(Self.interval(tasks.inboxReviewMinutes))")
                } onIncrement: {
                    let m = tasks.inboxReviewMinutes
                    store.update { $0.tasks.inboxReviewMinutes = min(Config.Tasks.inboxReviewMinutesRange.upperBound, m < 60 ? m + 15 : m + 60) }
                } onDecrement: {
                    let m = tasks.inboxReviewMinutes
                    store.update { $0.tasks.inboxReviewMinutes = max(Config.Tasks.inboxReviewMinutesRange.lowerBound, m > 60 ? m - 60 : m - 15) }
                }
                .disabled(!tasks.inboxReview)
                Button("Review all now") { model.reviewInboxNow() }
                    .help("Checks every open item now, except items added in the last hour and items labelled keep.")
            } footer: {
                Text("An agent looks at each item's pull request, ticket, mail thread or calendar event with the same tools as the chat: your MCP servers and command-line tools such as gh, acli, gws and hc. It runs in the permission mode you picked for the agent in the chat, and a request that mode still asks about is refused. It resolves an item only with evidence it read, adds a dated note with the current state, and merges items about the same thing. The prompt tells it to only read, never to comment, reply, merge or change anything outside ironpet. Items added in the last hour and items labelled keep are skipped. Each run sends item titles and notes to your chat's agent. Off by default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    static func interval(_ minutes: Int) -> String {
        guard minutes >= 60, minutes % 60 == 0 else { return "\(minutes) min" }
        return minutes == 60 ? "hour" : "\(minutes / 60) hours"
    }
}
