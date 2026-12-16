import Foundation
import IronPetKit

/// The chats with Mac sessions that the standalone phone has open or still sends from (sync step 4d). A message waiting for a busy or
/// unreachable Mac is saved in its chat's outbox file. Leaving the session does not end the chat
/// while such a message waits: the chat keeps its event socket and its retries until every message went or failed, then stops. Opening
/// the session again finds the same chat, with the message still waiting in it.
@MainActor
final class SessionChats {
    private struct Entry {
        var model: ChatModel
        /// The pairing the chat was made with. A new token or address makes a new chat.
        var endpoint: ServerEndpoint
        var token: String
    }

    private var entries: [String: Entry] = [:]
    private var drains: [String: Task<Void, Never>] = [:]
    /// The Mac chats that already showed their saved page in this launch.
    private var restoredFromCache: Set<String> = []
    /// Called when a Mac answers 401 to one of these chats: it removed this phone, so the pairing goes as the sync loop's own revoke does.
    var onUnauthorized: (PairedDevice) -> Void = { _ in }
    /// How often a chat that was left checks whether its messages went.
    var drainInterval: Duration = .seconds(1)
    /// Makes the chat for a session. Tests pass their own.
    var makeModel: (_ session: String, _ pairing: PairedDevice, _ agentID: String?) -> ChatModel = { session, pairing, agentID in
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)
        let events = SharedEventSource(EventConnection(client: client))
        return ChatModel(client: client, events: events, agentId: agentID, session: session, onUnauthorized: {})
    }

    /// Makes the chat with a Mac's own chat or one of its agents, the one the Chats list opens with no session id. Tests pass their own.
    var makeDefaultModel: (_ pairing: PairedDevice, _ agentID: String?) -> ChatModel = { pairing, agentID in
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)
        let events = SharedEventSource(EventConnection(client: client))
        return ChatModel(client: client, events: events, agentId: agentID, onUnauthorized: {})
    }

    /// Where the waiting messages of one Mac chat are saved. The Mac's own chat (`scope` nil) keeps the file of the pairing, as the
    /// computer's tabs gave it to the main chat. Every other chat has a file of its own, so a message waits for the session or agent it
    /// was typed in. Tests pass memory stores.
    var makeOutbox: (_ pairing: PairedDevice, _ scope: String?) -> any OutboxStoring = { pairing, scope in
        FileOutboxStore.forToken(pairing.token, scope: scope, pruning: false)
    }

    /// The key a Mac's open chat is kept under. A session id never starts with "mac:".
    nonisolated static func key(pairing: PairedDevice, agentID: String?) -> String { "mac:\(pairing.deviceID):\(agentID ?? "")" }

    /// The chat for `session` on the Mac `pairing`: the one already open or still sending, or a new one.
    func model(session: String, pairing: PairedDevice, agentID: String?, device: RemoteDeviceLabel) -> ChatModel {
        kept(session, pairing: pairing, device: device, outboxScope: "session:\(session)") { makeModel(session, pairing, agentID) }
    }

    /// The chat with the Mac's own chat (or one of its agents when `agentID` is set), as the Chat tab of a phone that uses that Mac shows it.
    func model(pairing: PairedDevice, agentID: String?, device: RemoteDeviceLabel) -> ChatModel {
        kept(Self.key(pairing: pairing, agentID: agentID), pairing: pairing, device: device, savesPage: true, agentID: agentID,
             outboxScope: agentID.map { "agent:\($0)" }) { makeDefaultModel(pairing, agentID) }
    }

    /// `savesPage` is set for a Mac's own chat: the page saved for `agentID` shows in its first chat of the launch. `outboxScope` names the
    /// file that holds the chat's waiting messages (see `makeOutbox`).
    private func kept(_ key: String, pairing: PairedDevice, device: RemoteDeviceLabel, savesPage: Bool = false, agentID: String? = nil,
                      outboxScope: String?, make: () -> ChatModel) -> ChatModel {
        drains[key]?.cancel()
        drains[key] = nil
        if let entry = entries[key], entry.endpoint == pairing.endpoint, entry.token == pairing.token {
            entry.model.sessionDevice = device
            return entry.model
        }
        entries[key]?.model.stop()
        let model = make()
        // A message typed without the Mac waits in the chat's outbox file, and comes back as waiting after a relaunch. A resend carries the
        // same client id, so the Mac makes it once.
        model.useOutbox(makeOutbox(pairing, outboxScope))
        // The chat the phone saw last shows at once, in the first chat of a Mac's own chat per launch. A chat opened again later reads
        // the Mac, since the saved page is older than what the first one showed.
        if savesPage, restoredFromCache.insert(key).inserted {
            model.useCache(FileChatCache.forToken(pairing.token, agentId: agentID, pruning: false))
        }
        model.sessionDevice = device
        model.onUnauthorized = { [weak self] in self?.onUnauthorized(pairing) }
        entries[key] = Entry(model: model, endpoint: pairing.endpoint, token: pairing.token)
        return model
    }

    /// The session's screen went away. A chat with nothing left to send stops now; one with a waiting message stops once it went.
    func release(session: String) {
        guard let entry = entries[session], drains[session] == nil else { return }
        guard entry.model.hasUnsentMessages else { return end(session) }
        let interval = drainInterval
        drains[session] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                if self.entries[session]?.model.hasUnsentMessages != true {
                    self.drains[session] = nil
                    self.end(session)
                    return
                }
            }
        }
    }

    /// The scopes of the chats of a Mac that have a message waiting on disk. Tests pass a temp folder.
    var waitingScopes: (_ pairing: PairedDevice) -> [String] = { FileOutboxStore.waitingScopes(token: $0.token) }
    /// Deletes the outbox files of every Mac that is not in the list. Tests pass a temp folder.
    var pruneOutboxes: (_ pairings: [PairedDevice]) -> Void = { pairings in FileOutboxStore.prune(keepingTokens: pairings.map(\.token)) }

    /// Sends the messages that wait in the outbox files of the chats of these Macs, without the person opening the chat. Each such chat
    /// is made, starts and sends through the same keep-until-sent path as a chat that was left (`release`), and ends once nothing waits.
    /// The files of a Mac that is no longer paired are deleted. Called at launch and whenever a Mac answers again. The Mac's own chat is
    /// not here: it starts itself (`AppTabs.prepareMacChat`). A chat that is open or already sending is left alone.
    func sendWaiting(pairings: [PairedDevice], agentID: (String) -> String?, device: (PairedDevice) -> RemoteDeviceLabel) {
        pruneOutboxes(pairings)
        for pairing in pairings {
            for scope in waitingScopes(pairing) {
                let label = device(pairing)
                let key: String
                if scope.hasPrefix("session:") {
                    key = String(scope.dropFirst("session:".count))
                    guard !isKept(key) else { continue }
                    model(session: key, pairing: pairing, agentID: agentID(key), device: label).start()
                } else if scope.hasPrefix("agent:") {
                    let agent = String(scope.dropFirst("agent:".count))
                    key = Self.key(pairing: pairing, agentID: agent)
                    guard !isKept(key) else { continue }
                    model(pairing: pairing, agentID: agent, device: label).start()
                } else {
                    continue
                }
                release(session: key)
            }
        }
    }

    /// True while a chat for `session` is kept, open or still sending.
    func isKept(_ session: String) -> Bool { entries[session] != nil }

    private func end(_ session: String) {
        entries[session]?.model.stop()
        entries[session] = nil
    }
}
