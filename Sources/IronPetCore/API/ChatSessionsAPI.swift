import Foundation
import IronPetKit

/// The chat sessions of every device, as this Mac holds them (sync step 4): its own threads and those synced from paired devices, each
/// with the device that runs it, and the chat each device has open. The session lists of the Mac and of remote mode read it.
package final class ChatSessionsAPI: Sendable {
    package init() {}

    /// Every thread on this Mac, newest first, with `limit` the most to return. A thread saved before sync step 4 is this Mac's.
    package func list(limit: Int? = nil) -> [ChatSessionSummary] {
        let node = ThreadStore.localNode
        let threads = ThreadStore.all()
        return threads.prefix(limit ?? threads.count).map { thread in
            let owner = thread.owner ?? node ?? ""
            return ChatSessionSummary(id: thread.id, title: thread.title, owner: owner, isLocal: thread.isOwned(by: node),
                                      updated: thread.updatedAt)
        }
    }

    /// The chat each device has open, per agent, as the devices logged it, this Mac included. Empty without a change log.
    package func current() -> [CurrentChatSession] {
        guard let log = SyncFiles.shared else { return [] }
        return (try? log.database.read { try SyncLog.currentSessions($0) }) ?? []
    }
}
