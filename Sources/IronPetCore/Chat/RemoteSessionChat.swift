import Foundation
import IronPetKit

/// Chatting in a session of another Mac from this Mac's window (sync step 4c). The other Mac runs every turn: a message goes there by
/// session id (`POST /v1/chat/threads/:id/messages`), which opens the session there, and that Mac stamps it with this Mac. While the
/// session is open here, this reads the other Mac's open chat for the session's agent and shows its messages as they stream, so the
/// reply and Stop work as in remote mode on the phone. Nothing is saved here: the session comes back through sync with its final text.
@MainActor
package final class RemoteSessionChat {
    package let threadID: String
    /// The agent that runs the session on its Mac. Nil is that Mac's agent 1.
    package let agentID: String?
    package let owner: String
    private var client: any RemoteSessionClient
    /// A client with the token this Mac holds for the other Mac now. That Mac swaps its token after the first sync of a pairing and
    /// when its address or pin changes, so a client made before then gets 401 or reaches nobody.
    private let reconnect: (@MainActor () -> (any RemoteSessionClient)?)?
    private var reconnected: Date?
    /// Numbers each `poll`, so a read that started before a newer one was applied does not put back what it saw.
    /// Set by `cancel`. A read still running then (one `stop` started) changes nothing.
    private var cancelled = false
    private var pollsStarted = 0
    private var pollApplied = 0
    /// Counts the clients taken by `renewClient`, so a send that failed on an old client knows a poll took a new one meanwhile.
    private var clientGeneration = 0
    package static let reconnectInterval: TimeInterval = 30
    private weak var session: ChatSession?
    /// Who this Mac is, for the message shown until the other Mac's copy arrives.
    private let sender: ChatSender
    private let deviceName: String
    private let busyInterval: Duration
    private let idleInterval: Duration
    private let retryInterval: Duration
    private var etag: String?
    private var running = false
    /// The other Mac's messages as last read, shown again when nothing changed there: a synced copy of the thread file may have
    /// replaced them meanwhile.
    private var shown: [ChatItem]?
    /// Messages not yet taken by the other Mac, by client id. A send keeps its client id, so a retry creates one message there.
    private var waiting: [(clientID: String, item: ChatItem)] = []
    private var poller: Task<Void, Never>?
    private var sending: Task<Void, Never>?

    package init(threadID: String, agentID: String?, owner: String, deviceName: String, sender: ChatSender, client: any RemoteSessionClient,
                 session: ChatSession, busyInterval: Duration = .milliseconds(700), idleInterval: Duration = .seconds(4),
                 retryInterval: Duration = .seconds(2), reconnect: (@MainActor () -> (any RemoteSessionClient)?)? = nil) {
        self.threadID = threadID
        self.agentID = agentID
        self.owner = owner
        self.deviceName = deviceName
        self.sender = sender
        self.client = client
        self.session = session
        self.busyInterval = busyInterval
        self.idleInterval = idleInterval
        self.retryInterval = retryInterval
        self.reconnect = reconnect
    }

    /// Starts reading the other Mac's chat. A read runs at once.
    package func start() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                let interval = self.running || !self.waiting.isEmpty ? self.busyInterval : self.idleInterval
                await self.sleep(interval)
            }
        }
    }

    /// Stops reading and sending. Messages the other Mac has not taken are dropped. With `reason`, as when the other Mac can no
    /// longer be reached while the session stays open, each of them gets an error that says so, so none looks delivered.
    package func cancel(reason: String? = nil) {
        cancelled = true
        poller?.cancel()
        poller = nil
        sending?.cancel()
        sending = nil
        if let reason {
            for _ in waiting {
                session?.mirror(appending: ChatItem(kind: .error("\(deviceName) did not take the message: \(reason)")), thread: threadID)
            }
        }
        waiting = []
    }

    /// Sends `text` into the session. It shows at once, stamped with this Mac, and goes to the other Mac; while a turn runs there
    /// (409), it waits and is sent again, as the phone's outbox does (decision 1).
    package func send(_ text: String) {
        let item = ChatItem(kind: .user(text), origin: ChatOrigin.macClient, sender: sender)
        waiting.append((UUID().uuidString, item))
        session?.mirror(appending: item, thread: threadID)
        sendWaiting()
    }

    /// Stops the turn on the other Mac.
    package func stop() async {
        do { try await client.stop(agentId: agentID) } catch {
            session?.mirror(appending: ChatItem(kind: .error("Could not stop the turn on \(deviceName): \(error.localizedDescription)")), thread: threadID)
        }
        await poll()
    }

    /// The other Mac's chat now. Its messages replace what shows when it has this session open; messages still waiting stay below them.
    package func poll() async {
        pollsStarted += 1
        let number = pollsStarted
        let read: ChatRead
        do { read = try await client.openChat(etag: etag, agentId: agentID) } catch {
            if !cancelled { _ = renewClient(after: error) }
            return
        }
        guard !cancelled, number > pollApplied else { return }
        pollApplied = number
        guard case .snapshot(let snapshot, let tag) = read else {
            if let shown { session?.mirror(shown + waiting.map(\.item), running: running, thread: threadID) }
            return
        }
        etag = tag
        guard snapshot.threadID == threadID else {
            running = false
            shown = nil
            session?.mirror(running: false, thread: threadID)
            return
        }
        running = snapshot.running
        let items = snapshot.items.map { Self.item($0, owner: owner, session: threadID) }
        shown = items
        session?.mirror(items + waiting.map(\.item), running: snapshot.running, thread: threadID)
    }

    private func sendWaiting() {
        guard sending == nil else { return }
        sending = Task { [weak self] in
            while let self, !Task.isCancelled, let next = self.waiting.first {
                let generation = self.clientGeneration
                do {
                    let text: String
                    if case .user(let typed) = next.item.kind { text = typed } else { text = "" }
                    _ = try await self.client.send(threadID: self.threadID, text: text, clientID: next.clientID)
                    self.waiting.removeAll { $0.clientID == next.clientID }
                    self.running = true
                    await self.poll()
                } catch ClientError.api(409, _, _) {
                    // A turn runs or a question waits on the other Mac. The message waits and goes again.
                    await self.sleep(self.retryInterval)
                } catch {
                    guard !Task.isCancelled else { return }
                    // The other Mac swapped its token or moved. A 401 means it refused the message, so the message goes again with the
                    // token this Mac holds now, which a poll may have taken meanwhile. After a transport failure the other Mac may have
                    // taken it already, and a new token would not match its record of the client id, so only the next message uses
                    // the new client.
                    let renewed = generation != self.clientGeneration || self.renewClient(after: error)
                    if renewed, error as? ClientError == .unauthorized { continue }
                    self.waiting.removeAll { $0.clientID == next.clientID }
                    self.session?.mirror(appending: ChatItem(kind: .error("\(self.deviceName) did not take the message: \(error.localizedDescription)")),
                                         thread: self.threadID)
                }
            }
            self?.sending = nil
        }
    }

    /// After `error`, takes a new client when the old one may hold a token or an address the other Mac no longer has. At most once per
    /// `reconnectInterval`, since each one reads the Keychain on the main actor and an unreachable Mac fails every poll.
    private func renewClient(after error: Error) -> Bool {
        guard let reconnect, let failure = error as? ClientError else { return false }
        switch failure {
        case .unauthorized, .transport, .timedOut, .certificateMismatch: break
        default: return false
        }
        let now = Date()
        if let reconnected, now.timeIntervalSince(reconnected) < Self.reconnectInterval { return false }
        reconnected = now
        guard let fresh = reconnect() else { return false }
        client = fresh
        clientGeneration += 1
        etag = nil
        return true
    }

    private func sleep(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }

    // MARK: Items

    /// A message of the other Mac's chat as this Mac's transcript draws it. An image stays on that Mac: the item names it as a
    /// `SyncedImage`, which the window fetches from there, as for a synced session.
    package nonisolated static func item(_ remote: RemoteChatItem, owner: String, session: String) -> ChatItem {
        let text = remote.text ?? ""
        let kind: ChatItem.Kind
        switch remote.kind {
        case "user": kind = .user(text)
        case "assistant": kind = .assistant(text)
        case "tool": kind = .tool(text, ok: remote.ok)
        case "error": kind = .error(text)
        case "screenshot": kind = .screenshot(SyncedImage(node: owner, session: session, item: remote.id).reference)
        case "form":
            let lines = (remote.lines ?? []).map { ElicitationLine(question: $0.question, answer: $0.answer) }
            kind = .form(ElicitationRecord(message: text, skipped: remote.skipped ?? false, lines: lines))
        default: kind = .notice(text)
        }
        var item = ChatItem(id: UUID(uuidString: remote.id) ?? UUID(), kind: kind, date: remote.date, origin: remote.origin,
                            sender: remote.sender.map { ChatSender(device: $0.deviceID, kind: $0.kind, name: $0.name) })
        item.order = remote.order
        item.run = remote.run
        if let reply = remote.reply, let id = UUID(uuidString: reply.itemID) {
            item.reply = ChatReply(itemID: id, sender: reply.sender, text: reply.text, selection: reply.selection,
                                   fromUser: reply.fromUser)
        }
        return item
    }
}
