import IronPetKit
import SwiftUI

/// The conversations kept on this phone. Tapping one opens it in the chat.
struct StandaloneHistoryView: View {
    let agent: StandaloneAgentModel
    @Environment(\.dismiss) private var dismiss
    @State private var conversations: [StoredConversation] = []

    var body: some View {
        NavigationStack {
            Group {
                if conversations.isEmpty {
                    ContentUnavailableView("No earlier conversations", systemImage: SharedSymbols.chat,
                                           description: Text("A conversation is saved as you talk, and starting a new one keeps the old one here."))
                } else {
                    List {
                        ForEach(conversations) { conversation in
                            Button {
                                agent.open(conversation)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(conversation.title).lineLimit(2)
                                    Text(conversation.updated.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .foregroundStyle(.primary)
                        }
                        .onDelete { offsets in
                            for index in offsets { agent.chats.delete(id: conversations[index].id) }
                            reload()
                        }
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear(perform: reload)
        }
        .accessibilityIdentifier("standalone-history")
    }

    private func reload() { conversations = agent.chats.conversations().reversed() }
}
