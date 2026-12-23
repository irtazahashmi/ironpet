import Foundation
import IronPetKit

/// Chat sessions of other devices on the Mac (sync step 4). An apply marks every `chat_thread` record it touched in
/// `sync_files_pending` (`SyncFiles.mark`), and `applySynced` writes the merged session into its thread file here, marked with its
/// owner. The Mac never runs a turn in a thread of another device (`ChatSession.isLocalThread`), and saving one logs nothing
/// (`SyncFiles.thread`), so a synced session never comes back from this Mac as its own change.
extension ThreadStore {
    /// Writes each thread another node changed into its file, from the log, and returns the ids it wrote or removed. A thread of this
    /// Mac is left as it is: its file is what this Mac logged, and no other device changes it in step 4. A deleted thread's file is
    /// removed. Only the thread's owner deletes it: the merge drops a delete from any other node (`SyncMerge`). Runs on the caller's
    /// thread; the app calls `scheduleSynced`.
    ///
    /// Each thread's mark is dropped before the thread is read from the log, so a merge that lands while the pass runs marks it again
    /// and the next pass writes it. Dropping the marks after the pass would also drop that merge's mark, and the file would keep the
    /// older messages until the thread changed again.
    @discardableResult
    package static func applySynced(log: SyncFiles? = SyncFiles.shared) -> [String] {
        guard let log else { return [] }
        let node = log.nodeID
        var changed: [String] = []
        for id in log.pendingIDs(SyncLog.chatThread) {
            log.applied(SyncLog.chatThread, [id])
            guard let chat = log.chat(id) else { continue }
            let url = file(id)
            if chat.deleted {
                let exists: Bool
                if ThreadStore.database != nil {
                    exists = header(id) != nil
                } else {
                    exists = FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: legacyFile(id).path)
                }
                guard exists else { continue }
                delete(id)
                // The log has the delete already; this drops the file's stamp.
                logRemoval(id, in: log)
                changed.append(id)
                continue
            }
            guard let owner = chat.owner else { continue }
            if owner == node {
                // Only an agent merge changes a thread of this Mac from outside: the thread moves to the agent that survived.
                guard let agent = chat.text("agent_id"), var thread = load(id), AgentOwner.id(thread.agentId) != agent else { continue }
                thread.agentId = agent
                save(thread)
                changed.append(id)
                continue
            }
            save(thread(chat, owner: owner))
            changed.append(id)
        }
        return changed
    }

    /// `applySynced` on the log's queue, so the first sync of a year of history does not write thousands of files on the main actor.
    /// `done` runs on the main actor afterwards with the ids that changed, when any did. Calls made while one waits are dropped.
    package static func scheduleSynced(log: SyncFiles? = SyncFiles.shared, done: @escaping @MainActor ([String]) -> Void) {
        log?.scheduleThreads {
            let changed = applySynced(log: log)
            guard !changed.isEmpty else { return }
            Task { @MainActor in done(changed) }
        }
    }

    private static let itemDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// A synced session as a thread of `owner`. A message that does not decode as a chat item is left out. An image stays on the
    /// device that made it: the item holds a `SyncedImage` reference instead of that device's path.
    static func thread(_ chat: SyncedChat, owner: String) -> ChatThread {
        let items = chat.items.compactMap { entry, value -> ChatSession.Item? in
            guard var item = try? itemDecoder.decode(ChatSession.Item.self, from: Data(value.utf8)) else { return nil }
            if case .screenshot = item.kind {
                item.kind = .screenshot(SyncedImage(node: owner, session: chat.id, item: entry).reference)
            }
            return item
        }
        let voice = chat.fields["voice"].map(SyncLog.value)
        return ChatThread(id: chat.id, title: chat.text("title") ?? "Chat", workspace: chat.text("workspace") ?? "", updatedAt: chat.updated,
                          items: items, agent: chat.text("agent") ?? "", automation: chat.text("automation"),
                          automationName: chat.text("automation_name"), job: chat.text("job"),
                          voice: (voice as? Int64).map { $0 != 0 }, agentId: chat.text("agent_id"), owner: owner)
    }
}
