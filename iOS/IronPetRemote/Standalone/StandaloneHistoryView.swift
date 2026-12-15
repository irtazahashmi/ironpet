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
    /// Where a chat can start on a Mac, for a phone that is not in the computer's tabs (`macChat` nil).
    @State private var macChoices: [StandaloneChatChoice] = []

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section {
                        Button {
                            sync.macChats.close()
                            agent.newConversation()
                            dismiss()
                        } label: { Label(macChat == nil && macChoices.isEmpty ? "New chat" : "New chat on this phone", systemImage: SharedSymbols.newChat) }
                            .accessibilityIdentifier("standalone-new-chat")
                        if macChat == nil { macChatRows }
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
                                sync.macChats.close()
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
            .task(id: sync.revision) { await loadMacChoices() }
            .onChange(of: sync.revision) { reload() }
        }
        .accessibilityIdentifier("standalone-history")
    }

    /// A new chat on each reachable Mac, and the chat that Mac has open. The phone's own new chat is the row above them.
    @ViewBuilder private var macChatRows: some View {
        ForEach(macChoices.filter { $0.mac != nil }) { choice in
            if let pairing = choice.mac {
                let target = MacChatTarget(pairing: pairing, agentID: choice.option.target.agentID)
                Button { Task { if await sync.macChats.startNew(target) { dismiss() } } } label: {
                    Label(choice.option.target.agentID == nil ? "New chat on \(choice.option.deviceName)" : "New chat with \(choice.option.title)",
                          systemImage: "desktopcomputer")
                }
                .accessibilityIdentifier("standalone-new-mac-chat-\(choice.id)")
                Button { sync.macChats.show(target); dismiss() } label: {
                    Label(choice.option.target.agentID == nil ? "\(choice.option.deviceName)'s chat" : "\(choice.option.title)'s chat",
                          systemImage: SharedSymbols.sourceMac)
                }
                .accessibilityIdentifier("standalone-open-mac-chat-\(choice.id)")
            }
        }
    }

    private func loadMacChoices() async {
        var macs: [MacChats.Mac] = []
        for pairing in sync.pairings {
            let reachable = sync.isReachable(deviceID: pairing.deviceID)
            macs.append(MacChats.Mac(pairing: pairing, reachable: reachable, agents: reachable ? await sync.macChats.agents(of: pairing) : []))
        }
        guard !Task.isCancelled else { return }
        macChoices = MacChats.choices(macs: macs, phoneAgentOn: false, phoneName: thisDevice, macChatName: agent.pet.name)
    }

    private func reload() {
        sessions = agent.chats.sessions()
        labels = sync.sessionDevices(thisDevice: thisDevice).labels(current: agent.chats.currentSessions())
    }
}
