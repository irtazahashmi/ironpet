import Foundation

/// A saved quick-chat thread. `id` is the agent's first ACP session id (or a minted UUID when the agent never started one) and `workspace` its cwd, so a thread reopens with
/// `session/load`. Threads saved before ACP have no `agent` and are skipped.
package struct ChatThread: Codable, Identifiable {
    package init(
        id: String,
        title: String,
        workspace: String,
        updatedAt: Date,
        items: [ChatSession.Item],
        agent: String,
        automation: String? = nil,
        automationName: String? = nil,
        runs: Int? = nil,
        job: String? = nil,
        voice: Bool? = nil,
        session: String? = nil,
        previousSessions: [String]? = nil,
        handoff: String? = nil,
        agentId: String? = nil,
        owner: String? = nil,
        storedCount: Int? = nil,
        windowStart: Int = 0
    ) {
        self.id = id
        self.title = title
        self.workspace = workspace
        self.updatedAt = updatedAt
        self.items = items
        self.agent = agent
        self.automation = automation
        self.automationName = automationName
        self.runs = runs
        self.job = job
        self.voice = voice
        self.session = session
        self.previousSessions = previousSessions
        self.handoff = handoff
        self.agentId = agentId
        self.owner = owner
        self.storedCount = storedCount
        self.windowStart = windowStart
    }

    package let id: String
    package var title: String
    package var workspace: String
    package var updatedAt: Date
    package var items: [ChatSession.Item]
    /// The catalog id of the agent that owns the session.
    package var agent: String
    /// The id of the automation whose run this thread holds. Nil for a thread the user started.
    package var automation: String? = nil
    /// The automation's name when the run was recorded, shown in the thread list.
    package var automationName: String? = nil
    /// How many automation runs this thread holds. An `own` session starts a fresh thread after a limit.
    package var runs: Int? = nil
    /// The id of the background job whose transcript this thread holds (`JobService`).
    package var job: String? = nil
    /// True for a conversation saved by the former voice mode. New spoken messages go into ordinary threads.
    package var voice: Bool? = nil

    /// The agent session the thread runs on now. Nil means `id`, which is how a thread saved before rollover existed
    /// (and any thread that never rolled over) stores it. `id` itself never changes, so memory search hits stay valid. An empty
    /// string means the agent has not started a session yet: the thread's `id` was minted when its first message was sent.
    package var session: String? = nil
    /// Agent sessions the thread left at a rollover, oldest first. Their transcripts are deleted after the retention period.
    package var previousSessions: [String]? = nil
    /// Set between a rollover and the first turn of the new agent session: the context that turn carries. While it is
    /// set and `session` is nil, the thread has no agent session yet.
    package var handoff: String? = nil

    /// The id of the agent that owns the thread. Nil in a file saved before agents owned threads, which is agent 1's.
    package var agentId: String? = nil

    /// The node id of the device that runs the thread (sync step 4). Nil is this Mac: every thread saved before step 4, and every
    /// thread this Mac starts. A thread of another device is written here by sync, and this Mac never runs a turn in it.
    package var owner: String? = nil

    /// The id of the assistant item whose reply is still streaming when the thread is saved during a turn. It is not written to the
    /// file: it tells the change log to wait for the final text of that item (decision 5 of sync step 4).
    package var streaming: UUID? = nil

    /// How many items the thread holds in the store. Nil in a file written before paging (format 1), which holds every item inline in
    /// `items`. A file with a count holds its items in chunk files (`ThreadStore`), and `items` in the header file is empty.
    package var storedCount: Int? = nil

    /// For a save: the index in the stored thread of `items[0]`. `items` is then the newest items of the thread, and the saved
    /// ones before it stay as they are. Not written to the file.
    package var windowStart = 0

    private enum CodingKeys: String, CodingKey {
        case id, title, workspace, updatedAt, items, agent, automation, automationName, runs, job, voice, session, previousSessions, handoff,
             agentId, owner
        case storedCount = "count"
    }

    /// The owning agent's id, with a missing one read as agent 1.
    package var ownerAgentID: String { AgentOwner.id(agentId) }

    /// Whether the device `node` runs this thread. A thread with no owner is the local Mac's; without a node id every thread is.
    package func isOwned(by node: String?) -> Bool {
        guard let owner, let node else { return true }
        return owner == node
    }

    package var isAutomationRun: Bool { automation != nil }

    /// The agent session id this thread resumes, or nil when a rollover left it waiting for a fresh session.
    package var activeSession: String? {
        if let session { return session.isEmpty ? nil : session }
        return handoff == nil ? id : nil
    }
}

extension ChatThread {
    /// A thread reopened after the app quit: steps that were still running when it quit can't finish
    /// any more, so they show as failed instead of spinning forever.
    package func restoredAfterQuit() -> ChatThread {
        var thread = self
        thread.items = items.map { item in
            guard case .tool(let summary, ok: nil) = item.kind else { return item }
            var item = item
            item.kind = .tool(summary, ok: false)
            return item
        }
        return thread
    }
}

/// Persists threads as JSON files in `~/.ironpet/threads/`.
package enum ThreadStore {
    nonisolated(unsafe) private static var storedDirectory = Paths.root.appendingPathComponent("threads") // guarded by directoryLock
    private static let directoryLock = NSLock()
    /// The folder the threads live in. Tests point it at a temp folder. Setting it first writes the shared saver's pending
    /// saves to the old folder, so a background write never reads it while it changes.
    package static var directory: URL {
        get {
            directoryLock.lock()
            defer { directoryLock.unlock() }
            return storedDirectory
        }
        set {
            ThreadSaver.shared.flush {
                directoryLock.lock()
                storedDirectory = newValue
                directoryLock.unlock()
            }
        }
    }
    /// Called after each save, for the memory index, with the thread's header and only the items that were added or changed, and the
    /// ids of the items that are gone. Set once at launch on the main thread, before any thread is saved.
    package nonisolated(unsafe) static var didSave: ((_ thread: ChatThread, _ removed: [UUID]) -> Void)?

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// A thread file's contents as a thread. Nil for a file that is not one, such as a thread saved before ACP. A thread saved with
    /// paging has no items here (`ChatThread.storedCount`); `hydrate` reads them.
    package static func decode(_ data: Data) -> ChatThread? {
        try? decoder.decode(ChatThread.self, from: data)
    }

    /// `list` (a `recent` result) with `thread` in it, without reading any file. `thread` can carry no items: the list
    /// shows titles only, and `open` reads the file for the items.
    package static func recent(merging thread: ChatThread, into list: [ChatThread], limit: Int = 15, automationLimit: Int = 5) -> [ChatThread] {
        var automations = 0
        return ([thread] + list.filter { $0.id != thread.id })
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { entry in
                guard entry.isAutomationRun else { return true }
                automations += 1
                return automations <= automationLimit
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Most recent first. Automation runs are capped at `automationLimit`, so an hourly job does not push the user's own
    /// threads out of the list. `localOnly` leaves out the threads of other devices, for the scans that learn from this Mac's chats:
    /// each device learns from its own, so a fact or task is not filed once per device.
    /// `synced` adds the threads of other devices to an `agent`'s, whatever agent runs them there: agent 1's chat lists them (sync
    /// step 4c), since no agent of this Mac owns them.
    package static func recent(limit: Int = 15, automationLimit: Int = 5, agent: String? = nil, localOnly: Bool = false,
                               synced: Bool = false, items withItems: Bool = false) -> [ChatThread] {
        var automations = 0
        let node = localNode
        let wanted = agent.map(AgentOwner.id)
        return all(items: withItems)
            .filter { thread in
                let local = thread.isOwned(by: node)
                if localOnly && !local { return false }
                if synced && !local { return true }
                return wanted.map { thread.ownerAgentID == $0 } ?? true
            }
            .filter { thread in
                guard thread.isAutomationRun else { return true }
                automations += 1
                return automations <= automationLimit
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Voice-mode conversations, most recent first.
    package static func voice(limit: Int = 20) -> [ChatThread] {
        Array(all().filter { $0.voice == true }.prefix(limit))
    }

    /// Every thread, newest first. With `agent`, only the threads that agent owns. A thread has no items unless `items` is true: a list
    /// of threads reads each header only, and a scan that reads the text asks for them.
    package static func all(agent: String? = nil, items withItems: Bool = false) -> [ChatThread] {
        if let database { return dbAll(agent: agent, items: withItems, in: database) }
        return headerFiles()
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? decoder.decode(ChatThread.self, from: $0) } }
            .filter { thread in agent.map { thread.ownerAgentID == AgentOwner.id($0) } ?? true }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { withItems ? hydrate($0) : headerOnly($0) }
    }

    /// A thread as a list holds it: its fields and its count, no items. A thread in the old format has its items inline, so they are
    /// dropped here and the chat that opens it reads its newest page, which splits the file.
    private static func headerOnly(_ thread: ChatThread) -> ChatThread {
        guard thread.storedCount == nil else { return thread }
        var header = thread
        header.storedCount = thread.items.count
        header.items = []
        return header
    }

    /// This Mac's node id, for telling its own threads from synced ones. Nil without a change log, where every thread is this Mac's.
    package static var localNode: String? { SyncFiles.shared?.nodeID }

    /// Whether this Mac runs `thread`: true for its own, false for a thread synced from another device.
    package static func isLocal(_ thread: ChatThread) -> Bool { thread.isOwned(by: localNode) }

    /// Deletes this automation's oldest threads beyond the newest `keep`. Threads synced from another device are that device's.
    package static func prune(automation id: String, keep: Int) {
        for thread in all().filter({ $0.automation == id && isLocal($0) }).dropFirst(keep) {
            delete(thread.id)
            logRemoval(thread.id, agent: AgentID(thread.ownerAgentID))
        }
    }

    /// The newest thread of this Mac that holds runs of this automation. Another device's runs of a synced automation are not
    /// continued here.
    package static func latest(automation id: String) -> ChatThread? {
        all().first { $0.automation == id && isLocal($0) }.map(hydrate)
    }

    /// The header file of a thread, inside its folder. The change log keeps a thread under this path.
    package static func file(_ id: String) -> URL {
        folder(id).appendingPathComponent("header.json")
    }

    /// Where the release before paging kept a thread, every item inline. A build from before the change lists only these files, so a
    /// thread saved with paging leaves none: that build never sees it, and cannot delete or overwrite it.
    package static func legacyFile(_ id: String) -> URL {
        directory.appendingPathComponent("\(name(id)).json")
    }

    /// Logs the delete of a thread whose files `delete` removed. The log holds a thread by the path it was logged from: the single file of
    /// the old format until the thread is split, then its header.
    package static func logRemoval(_ id: String, in log: SyncFiles? = SyncFiles.shared, agent: AgentID = .default) {
        if database != nil {
            log?.removedThread(id, agent: agent)
        }
        log?.removed(legacyFile(id), agent: agent)
        log?.removed(file(id), agent: agent)
    }

    /// The folder that holds a thread's header and chunk files.
    static func folder(_ id: String) -> URL {
        directory.appendingPathComponent("\(name(id)).d", isDirectory: true)
    }

    private static func name(_ id: String) -> String { id.replacingOccurrences(of: "/", with: "_") }

    /// The file that holds each thread's fields: the header inside its folder, or the old single file for a thread not split yet. A
    /// thread that has both is read from its header; the single file is a leftover of a build from before the change.
    static func headerFiles(in directory: URL = directory) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var byName: [String: URL] = [:]
        for url in entries where url.pathExtension == "json" { byName[url.deletingPathExtension().lastPathComponent] = url }
        for url in entries where url.pathExtension == "d" {
            let header = url.appendingPathComponent("header.json")
            let name = url.deletingPathExtension().lastPathComponent
            guard FileManager.default.fileExists(atPath: header.path) else { continue }
            if let single = byName[name] { absorb(single: single, header: header) }
            byName[name] = header
        }
        return Array(byName.values)
    }
}
