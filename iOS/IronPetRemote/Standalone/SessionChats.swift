import Foundation
import IronPetKit

/// The chats with Mac sessions that the standalone phone has open or still sends from (sync step 4d). Nothing of them is stored, so a
/// message waiting for a busy or unreachable Mac lives only in its chat's outbox. Leaving the session therefore does not end the chat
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
        let model = ChatModel(client: client, events: events, agentId: agentID, onUnauthorized: {})
        // A message typed before this version, or without the Mac, waits in the outbox file of the pairing until the Mac answers.
        // The Mac's own chat has the file, as the computer's tabs gave it to the main chat.
        if agentID == nil { model.useOutbox(FileOutboxStore.forToken(pairing.token, pruning: false)) }
        return model
    }

    /// The key a Mac's open chat is kept under. A session id never starts with "mac:".
    nonisolated static func key(pairing: PairedDevice, agentID: String?) -> String { "mac:\(pairing.deviceID):\(agentID ?? "")" }

    /// The chat for `session` on the Mac `pairing`: the one already open or still sending, or a new one.
    func model(session: String, pairing: PairedDevice, agentID: String?, device: RemoteDeviceLabel) -> ChatModel {
        kept(session, pairing: pairing, device: device) { makeModel(session, pairing, agentID) }
    }

    /// The chat with the Mac's own chat (or one of its agents when `agentID` is set), as the Chat tab of a phone that uses that Mac shows it.
    func model(pairing: PairedDevice, agentID: String?, device: RemoteDeviceLabel) -> ChatModel {
        kept(Self.key(pairing: pairing, agentID: agentID), pairing: pairing, device: device, savesPage: true, agentID: agentID) { makeDefaultModel(pairing, agentID) }
    }

    /// `savesPage` is set for a Mac's own chat: the page saved for `agentID` shows in its first chat of the launch.
    private func kept(_ key: String, pairing: PairedDevice, device: RemoteDeviceLabel, savesPage: Bool = false, agentID: String? = nil,
                      make: () -> ChatModel) -> ChatModel {
        drains[key]?.cancel()
        drains[key] = nil
        if let entry = entries[key], entry.endpoint == pairing.endpoint, entry.token == pairing.token {
            entry.model.sessionDevice = device
            return entry.model
        }
        entries[key]?.model.stop()
        let model = make()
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

    /// True while a chat for `session` is kept, open or still sending.
    func isKept(_ session: String) -> Bool { entries[session] != nil }

    private func end(_ session: String) {
        entries[session]?.model.stop()
        entries[session] = nil
    }
}
