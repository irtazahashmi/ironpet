import IronPetKit
import SwiftUI

/// The Chats list of the paired phone (mockup 01a): a new chat and the open chat of each Mac, then every session synced from the Macs,
/// newest first. Each device's open chat carries the device's icon and name. Tapping one opens it in the chat. The device that owns a
/// session is the only one that deletes it (decision 8 of sync step 4), so none is deleted here.
struct StandaloneHistoryView: View {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    var thisDevice = PhoneDeviceName().current
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ChatSessionSummary] = []
    @State private var labels: [String: PhoneSessionDevice] = [:]
    /// Where a chat can start on a Mac.
    @State private var macChoices: [StandaloneChatChoice] = []

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section { macChatRows }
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
                            .accessibilityIdentifier("session-\(session.id)")
                        }
                    } header: {
                        Text("Saved chats")
                    } footer: {
                        if sessions.isEmpty { Text("Chats of your computers show here once they sync.") }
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

    /// A new chat on each reachable Mac, and the chat that Mac has open.
    @ViewBuilder private var macChatRows: some View {
        ForEach(macChoices) { choice in
            let target = MacChatTarget(pairing: choice.mac, agentID: choice.option.target.agentID)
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

    private func loadMacChoices() async {
        var macs: [MacChats.Mac] = []
        for pairing in sync.pairings {
            let reachable = sync.isReachable(deviceID: pairing.deviceID)
            macs.append(MacChats.Mac(pairing: pairing, reachable: reachable, agents: reachable ? await sync.macChats.agents(of: pairing) : []))
        }
        guard !Task.isCancelled else { return }
        macChoices = MacChats.choices(macs: macs, macChatName: agent.pet.name)
    }

    private func reload() {
        // The phone runs no chat of its own any more, so a chat from before stays out of the list.
        sessions = agent.chats.sessions().filter { !$0.isLocal }
        labels = sync.sessionDevices(thisDevice: thisDevice).labels(current: agent.chats.currentSessions())
    }
}
