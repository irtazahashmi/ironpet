import IronPetKit
import SwiftUI

/// The Chats list of the standalone phone (mockup 01a): New chat, then every session the phone has, its own and those synced from the
/// Macs, newest first. Each device's open chat carries the device's icon and name. Tapping one opens it in the chat. Only the phone's own
/// sessions can be deleted: the device that owns a session is the only one that deletes it (decision 8 of sync step 4).
/// How the phone's Chats list reaches the computer's chat of a paired phone: back to it, or a new chat on it.
struct PhoneMacChatLink {
    var open: () -> Void
    var newChat: () async -> Void
}

struct StandaloneHistoryView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    var macChat: PhoneMacChatLink?
    var thisDevice = PhoneDeviceName().current
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ChatSessionSummary] = []
    @State private var labels: [String: PhoneSessionDevice] = [:]

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section {
                        Button {
                            agent.newConversation()
                            dismiss()
                        } label: { Label(macChat == nil ? "New chat" : "New chat on this phone", systemImage: SharedSymbols.newChat) }
                            .accessibilityIdentifier("standalone-new-chat")
                        if let macChat {
                            Button { Task { dismiss(); await macChat.newChat() } } label: { Label("New chat on your Mac", systemImage: "desktopcomputer") }
                                .accessibilityIdentifier("standalone-new-mac-chat")
                            Button { dismiss(); macChat.open() } label: { Label("Back to your Mac's chat", systemImage: SharedSymbols.sourceMac) }
                                .accessibilityIdentifier("standalone-back-to-mac")
                        }
                    }
                    Section {
                        ForEach(sessions) { session in
                            Button {
                                agent.open(sessionID: session.id)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(session.title).lineLimit(2)
                                    SessionCaption(device: labels[session.id]?.label,
                                                   parts: [session.updated.formatted(date: .abbreviated, time: .shortened)])
                                }
                            }
                            .foregroundStyle(.primary)
                            .deleteDisabled(!session.isLocal)
                            .accessibilityIdentifier("session-\(session.id)")
                        }
                        .onDelete { offsets in
                            for index in offsets where sessions[index].isLocal { agent.chats.delete(id: sessions[index].id) }
                            reload()
                        }
                    } header: {
                        Text("Saved chats")
                    } footer: {
                        if sessions.isEmpty { Text("A conversation is saved as you talk, and starting a new one keeps the old one here.") }
                    }
                }
                .listRowBackground(SharedTheme.card)
            }
            .navigationTitle("Chats")
            .themedScreen()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear(perform: reload)
            .onChange(of: sync.revision) { reload() }
        }
        .accessibilityIdentifier("standalone-history")
    }

    private func reload() {
        sessions = agent.chats.sessions()
        labels = sync.sessionDevices(thisDevice: thisDevice).labels(current: agent.chats.currentSessions())
    }
}
