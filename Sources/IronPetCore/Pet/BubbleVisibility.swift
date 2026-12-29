import Foundation

/// The chat the ironpet window shows now: the pet that owns it and the approval cards it lists.
package struct OpenChat: Equatable, Sendable {
    package let agentID: String
    package let approvals: Set<UUID>

    package init(agentID: String, approvals: Set<UUID> = []) {
        self.agentID = agentID
        self.approvals = approvals
    }
}

/// Which bubbles stay hidden while a chat is on screen. A bubble is hidden only when it repeats what that chat already shows:
/// the "chat" and "say" bubbles of its pet and the approval bubbles of cards in its transcript. Everything else shows.
package enum BubbleVisibility {
    /// The ids of the bubbles to leave out. Nothing is hidden when no chat is on screen.
    package static func hidden(_ bubbles: [Bubble], openChat: OpenChat?) -> Set<String> {
        guard let openChat else { return [] }
        return Set(bubbles.filter { repeatsChat($0, openChat) }.map(\.id))
    }

    private static func repeatsChat(_ bubble: Bubble, _ chat: OpenChat) -> Bool {
        if bubble.id == "chat" || bubble.id == "say" {
            return (bubble.agentID ?? AgentOwner.defaultID) == chat.agentID
        }
        let prefix = "approval:"
        guard bubble.id.hasPrefix(prefix), let id = UUID(uuidString: String(bubble.id.dropFirst(prefix.count))) else { return false }
        return chat.approvals.contains(id)
    }
}
