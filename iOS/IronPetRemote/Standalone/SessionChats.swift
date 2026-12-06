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
    /// How often a chat that was left checks whether its messages went.
    var drainInterval: Duration = .seconds(1)
    /// Makes the chat for a session. Tests pass their own.
    var makeModel: (_ session: String, _ pairing: PairedDevice, _ agentID: String?) -> ChatModel = { session, pairing, agentID in
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)
        let events = SharedEventSource(EventConnection(client: client))
        return ChatModel(client: client, events: events, agentId: agentID, session: session, onUnauthorized: {})
    }

    /// The chat for `session` on the Mac `pairing`: the one already open or still sending, or a new one.
    func model(session: String, pairing: PairedDevice, agentID: String?, device: RemoteDeviceLabel) -> ChatModel {
        drains[session]?.cancel()
        drains[session] = nil
        if let entry = entries[session], entry.endpoint == pairing.endpoint, entry.token == pairing.token {
            entry.model.sessionDevice = device
            return entry.model
        }
        entries[session]?.model.stop()
        let model = makeModel(session, pairing, agentID)
        model.sessionDevice = device
        entries[session] = Entry(model: model, endpoint: pairing.endpoint, token: pairing.token)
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
