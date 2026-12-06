import Foundation

/// A saved quick-chat thread. `id` is the agent's ACP session id and `workspace` its cwd, so a thread reopens with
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
        owner: String? = nil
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
    /// (and any thread that never rolled over) stores it. `id` itself never changes, so memory search hits stay valid.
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

    private enum CodingKeys: String, CodingKey {
        case id, title, workspace, updatedAt, items, agent, automation, automationName, runs, job, voice, session, previousSessions, handoff,
             agentId, owner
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
    package var activeSession: String? { session ?? (handoff == nil ? id : nil) }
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
    /// A variable so tests can point it at a temp folder.
    package nonisolated(unsafe) static var directory = Paths.root.appendingPathComponent("threads")
    /// Called after each save, for the memory index. Set once at launch on the main thread, before any thread is saved.
    package nonisolated(unsafe) static var didSave: ((ChatThread) -> Void)?

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    package static func save(_ thread: ChatThread) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(thread).write(to: file(thread.id), options: .atomic)
            // After the file: when the log write fails, the next launch's catch-up logs the file.
            SyncFiles.shared?.thread(thread, file: file(thread.id))
            didSave?(thread)
        } catch {
            NSLog("ironpet: could not save thread \(thread.id): \(error)")
        }
    }

    /// How many files `load` and `all` decoded. Tests read it to check that a save does not decode a thread.
    package nonisolated(unsafe) static var decodeCount = 0

    package static func load(_ id: String) -> ChatThread? {
        decodeCount += 1
        return (try? Data(contentsOf: file(id))).flatMap(decode)
    }

    /// A thread file's contents as a thread. Nil for a file that is not one, such as a thread saved before ACP.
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
                               synced: Bool = false) -> [ChatThread] {
        var automations = 0
        let node = localNode
        let wanted = agent.map(AgentOwner.id)
        return all()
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

    /// Every thread, newest first. With `agent`, only the threads that agent owns.
    package static func all(agent: String? = nil) -> [ChatThread] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? decoder.decode(ChatThread.self, from: $0) } }
            .filter { thread in agent.map { thread.ownerAgentID == AgentOwner.id($0) } ?? true }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// This Mac's node id, for telling its own threads from synced ones. Nil without a change log, where every thread is this Mac's.
    package static var localNode: String? { SyncFiles.shared?.nodeID }

    /// Whether this Mac runs `thread`: true for its own, false for a thread synced from another device.
    package static func isLocal(_ thread: ChatThread) -> Bool { thread.isOwned(by: localNode) }

    /// Deletes this automation's oldest threads beyond the newest `keep`. Threads synced from another device are that device's.
    package static func prune(automation id: String, keep: Int) {
        for thread in all().filter({ $0.automation == id && isLocal($0) }).dropFirst(keep) {
            try? FileManager.default.removeItem(at: file(thread.id))
            SyncFiles.shared?.removed(file(thread.id), agent: AgentID(thread.ownerAgentID))
        }
    }

    /// The newest thread of this Mac that holds runs of this automation. Another device's runs of a synced automation are not
    /// continued here.
    package static func latest(automation id: String) -> ChatThread? {
        all().first { $0.automation == id && isLocal($0) }
    }

    package static func file(_ id: String) -> URL {
        directory.appendingPathComponent("\(id.replacingOccurrences(of: "/", with: "_")).json")
    }
}
