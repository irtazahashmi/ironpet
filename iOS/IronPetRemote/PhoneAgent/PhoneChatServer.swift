import Foundation
import IronPetKit
import Observation

/// One answer of the phone's own chat route.
struct PhoneChatResponse {
    var status = 200
    var body: Data
    var contentType = "application/json"
}

/// The event socket of the phone's own chat. It opens at once and carries what the server publishes, as the Mac's socket does.
// @unchecked Sendable: every access to the mutable state below holds `lock`.
final class PhoneChatEvents: EventSignalSource, @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<EventSignal>.Continuation] = [:]
    private var seq = 0

    func signals() -> AsyncStream<EventSignal> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock(); subscribers[id] = continuation; lock.unlock()
            continuation.yield(.connected)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.subscribers[id] = nil; self.lock.unlock()
            }
        }
    }

    func publish(_ kind: String, id: String? = nil, item: RemoteChatItem? = nil) {
        lock.lock()
        seq += 1
        let event = RemoteEvent(seq: seq, kind: kind, at: Date(), id: id, item: item)
        let targets = Array(subscribers.values)
        lock.unlock()
        for target in targets { target.yield(.event(event)) }
    }

    func finish() {
        lock.lock()
        let open = subscribers
        subscribers = [:]
        lock.unlock()
        open.values.forEach { $0.finish() }
    }
}

/// The phone's agent, answering as the Mac's chat does. The shared chat screen reads `GET /v1/chat/current`, sends to
/// `POST /v1/chat/current/messages` and follows `chat.item` and `chat.state` events. This class serves those routes from
/// `StandaloneAgentModel` and publishes those events when the agent's messages change, so a phone session and a computer session run
/// the same `ChatModel` and the same `ChatView`. Nothing here leaves the phone: `PhoneChatURLProtocol` is the only protocol of the client.
@MainActor
final class PhoneChatServer {
    /// `.invalid` is reserved and never resolves. Each server gets its own host, which `PhoneChatURLProtocol` uses to find it.
    let host = "phone-chat-\(UUID().uuidString.lowercased()).ironpet.invalid"
    static let token = "phone"
    static let threadID = "phone-session"
    let events = PhoneChatEvents()

    private let agent: StandaloneAgentModel
    private let deviceName: () -> String
    private let now: () -> Date
    private let encoder = WireJSON.makeEncoder()
    /// When each line first showed. A line read from the store has no time of its own, so it takes the time its conversation was saved.
    private var firstSeen: [String: Date] = [:]
    private var lastConversation = ""
    private var lastItems: [RemoteChatItem] = []
    private var runStarted: Date?
    private var lastPending: UUID?
    private var observing = true
    /// Photos uploaded and not sent yet, by upload id. A send takes the ones it names, and a new conversation drops the rest.
    private var uploads: [String: AgentImage] = [:]
    /// What the user is told when a photo is no longer waiting, which happens after the app restarted between the upload and the send.
    static let uploadGone = "That photo is no longer on the phone. Attach it again."
#if DEBUG
    /// For UI tests of the sending states (`SessionsPreview`): how long a message waits before the server answers it, and how many
    /// sends fail with a 500 before one goes through.
    var sendDelay: Duration = .zero
    var failSends = 0
#endif

    init(agent: StandaloneAgentModel, deviceName: @escaping () -> String = { PhoneDeviceName().current }, now: @escaping () -> Date = Date.init) {
        self.agent = agent
        self.deviceName = deviceName
        self.now = now
        PhoneChatURLProtocol.register(self)
        observe()
    }

    var baseURL: URL { URL(string: "https://\(host)")! }

    /// A client whose every request this server answers.
    func makeClient() -> IronPetClient {
        IronPetClient(endpoint: ServerEndpoint(baseURL: baseURL), token: Self.token, protocolClasses: [PhoneChatURLProtocol.self])
    }

    func shutdown() {
        observing = false
        PhoneChatURLProtocol.unregister(self)
        events.finish()
    }

    // MARK: Changes

    /// Publishes a change whenever the agent's lines or its running state change. A streamed reply changes the last line many times, and
    /// each change carries that line, so the chat does not read the whole transcript again for every piece.
    private func observe() {
        guard observing else { return }
        let before = lastItems
        withObservationTracking {
            _ = agent.messages
            _ = agent.isRunning
            _ = agent.approvals.pending
            _ = agent.conversationID
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.publishChanges(since: before)
                self.observe()
            }
        }
    }

    private func publishChanges(since before: [RemoteChatItem]) {
        let now = items()
        let wasRunning = runStarted != nil
        if agent.isRunning, runStarted == nil { runStarted = self.now() }
        if !agent.isRunning { runStarted = nil }
        let known = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        // A different conversation, or a line that went away, is a new transcript: read it all.
        let sameThread = Set(now.map(\.id)).isSuperset(of: Set(before.map(\.id)))
        if sameThread {
            for item in now where known[item.id] != item { events.publish(RemoteEvent.chatItem, id: item.id, item: item) }
        } else {
            events.publish(RemoteEvent.chatItem)
        }
        // A card that appears or goes away changes the state, so the chat reads the approvals again when the user answers one mid-run.
        let pending = agent.approvals.pending?.id
        if wasRunning != agent.isRunning || !sameThread || pending != lastPending { events.publish(RemoteEvent.chatState) }
        lastPending = pending
        lastItems = now
    }

    // MARK: Lines

    /// The agent's lines as the Mac's chat items. A reply that has not started yet (an empty assistant line) is not an item.
    func items() -> [RemoteChatItem] {
        if agent.conversationID != lastConversation {
            lastConversation = agent.conversationID
            firstSeen = [:]
        }
        let saved = agent.chats.conversation(id: agent.conversationID)?.updated
        let sender = RemoteChatSender(deviceID: "phone", kind: "phone", name: deviceName())
        return agent.messages.flatMap { message -> [RemoteChatItem] in
            let id = message.id.uuidString.lowercased()
            if message.role == .assistant, message.text.isEmpty { return [] }
            let date = firstSeen[id] ?? saved ?? now()
            firstSeen[id] = date
            switch message.role {
            case .user:
                // The Mac lists a message's attachments before its text, and the chat shows them in that order.
                let shots = (0..<message.photoCount).map { index in
                    RemoteChatItem(id: Self.photoID(message: id, index: index), kind: "screenshot", date: date, origin: "ios",
                                   fileName: "photo-\(index + 1).jpg", isImage: true, sender: sender)
                }
                return shots + [RemoteChatItem(id: id, kind: "user", date: date, origin: "ios", text: message.text, sender: sender)]
            case .assistant: return [RemoteChatItem(id: id, kind: "assistant", date: date, text: message.text)]
            case .tool: return [RemoteChatItem(id: id, kind: "tool", date: date, text: message.text, ok: true, run: message.run)]
            case .error: return [RemoteChatItem(id: id, kind: "error", date: date, text: message.text)]
            }
        }
    }

    /// The id of photo `index` of the line `message`, which the chat asks `/v1/chat/messages/<id>/file` for.
    static func photoID(message: String, index: Int) -> String { "\(message)-photo-\(index)" }

    /// The photo a `screenshot` item names, for `GET /v1/chat/messages/<id>/file`.
    private func photo(forItem id: String) -> AgentImage? {
        guard let range = id.range(of: "-photo-", options: .backwards), let index = Int(id[range.upperBound...]) else { return nil }
        return agent.photo(ofMessage: String(id[..<range.lowerBound]), at: index)
    }

    /// The chat as the Mac pages it: the `limit` lines before `before`, with `has_more`. Without `limit`, every line.
    func snapshot(limit: Int?, before: String?) -> RemoteChatSnapshot {
        let all = items()
        var page = RemoteChatSnapshot(
            threadID: Self.threadID, title: title(of: all), state: agent.isRunning ? "running" : "idle", running: agent.isRunning,
            activity: agent.isRunning ? "Working" : nil, folderLabel: deviceName(), agent: RemoteChatAgent(id: "phone", name: "Phone agent"),
            runStarted: agent.isRunning ? runStarted : nil, items: all,
            approvals: agent.approvals.pending.map { [RemoteApproval(id: $0.id.uuidString.lowercased(), title: $0.title, detail: $0.detail, runsOn: $0.runsOn, canAlwaysAllow: $0.always.isEmpty ? nil : true)] } ?? [])
        if !agent.canChat { page.notice = "This phone's agent needs an API key and a model. Add them in Settings." }
        guard let limit else { return page }
        let end = before.map { id in all.firstIndex { $0.id == id } ?? 0 } ?? all.count
        page.items = Array(all[max(0, end - limit)..<end])
        page.hasMore = end - limit > 0
        return page
    }

    private func title(of items: [RemoteChatItem]) -> String {
        let first = items.first { $0.kind == "user" }?.text ?? "New chat"
        return first.count > 60 ? String(first.prefix(60)) + "…" : first
    }

    // MARK: Requests

    func respond(method: String, url: URL, body: Data, headers: [String: String] = [:]) -> PhoneChatResponse {
        let parts = url.path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        if method == "POST", parts == ["v1", "uploads"] { return receive(photo: body, contentType: headers["content-type"] ?? "", fileName: headers["x-file-name"]) }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        if method == "GET", parts.count == 5, parts[..<3] == ["v1", "chat", "messages"], parts[4] == "file" {
            guard let image = photo(forItem: parts[3]) else { return fail(404, "not_found", "That photo is gone.") }
            return PhoneChatResponse(body: image.data, contentType: image.mediaType)
        }
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "chat" else { return fail(404, "not_found", "The phone chat has no such page.") }
        let id = parts.count > 3 ? parts[3] : nil
        switch (method, parts.count, parts[2]) {
        case ("GET", 3, "current"): return ok(snapshot(limit: value("limit").flatMap(Int.init), before: value("before")))
        case ("GET", 4, "messages"):
            guard let item = items().first(where: { $0.id == id }) else { return fail(404, "not_found", "That message is gone.") }
            return ok(item)
        case ("GET", 3, "threads"): return ok(ChatThreadListResponse(threads: []))
        case ("POST", 4, "current") where id == "messages":
            var text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ids = json["upload_ids"] as? [String] ?? []
            let photos = ids.compactMap { uploads[$0] }
            guard photos.count == ids.count else { return fail(400, "invalid", Self.uploadGone) }
            if text.isEmpty, !photos.isEmpty { text = "Help me with the attached photo." }
            guard !text.isEmpty else { return fail(400, "invalid", "The message is empty.") }
            guard !agent.isRunning else { return fail(409, "busy", "Wait for the reply to finish, then send again.") }
#if DEBUG
            if failSends > 0 { failSends -= 1; return fail(500, "failed", "The phone chat is set to fail this send.") }
#endif
            ids.forEach { uploads[$0] = nil }
            agent.send(text, photos: photos, spoken: json["voice_input"] as? Bool == true || json["spoken"] as? Bool == true)
            return ok(RemoteSendResult(outcome: "sent", threadID: Self.threadID))
        case ("POST", 4, "current") where id == "stop":
            agent.cancelRun()
            return ok(#"{"stopped":true}"#)
        case ("POST", 3, "new"):
            uploads = [:]
            agent.newConversation()
            return ok()
        case ("POST", 5, "approvals") where parts[4] == "answer", ("POST", 4, "approvals"):
            guard agent.approvals.pending != nil else { return fail(404, "not_found", "That approval is no longer waiting.") }
            let allow = json["allow"] as? Bool ?? false
            agent.approvals.answer(allow, always: json["always"] as? Bool ?? false)
            return ok(#"{"allowed":\#(allow)}"#)
        case ("PATCH", 3, "options"): return fail(400, "invalid", "The agent on this phone has no chat settings.")
        default: return fail(404, "not_found", "The phone chat has no such page.")
        }
    }

    /// Keeps a photo the composer uploads until its message is sent. The composer shrinks photos before it uploads them, so a photo
    /// that is still too large or not a JPEG or PNG goes through the same conversion here, because the providers refuse such images.
    private func receive(photo data: Data, contentType: String, fileName: String?) -> PhoneChatResponse {
        guard contentType.lowercased().hasPrefix("image/") else { return fail(415, "unsupported", "The agent on this phone reads photos only.") }
        var image = AgentImage(mediaType: contentType.lowercased(), data: data)
        if !Self.providerTypes.contains(image.mediaType) || data.count > PastedImage.maxBytes {
            guard let normalized = PastedImage.normalize(data: data) else { return fail(400, "invalid", "That image could not be read.") }
            image = AgentImage(mediaType: normalized.contentType, data: normalized.data)
        }
        let id = UUID().uuidString.lowercased()
        uploads[id] = image
        let name = (fileName?.removingPercentEncoding).flatMap { $0.isEmpty ? nil : $0 } ?? "photo"
        return ok(RemoteUpload(id: id, fileName: name, storedName: id, bytes: image.data.count))
    }

    private static let providerTypes: Set<String> = ["image/jpeg", "image/png"]

    private func ok<T: Encodable>(_ value: T, status: Int = 200) -> PhoneChatResponse { PhoneChatResponse(status: status, body: (try? encoder.encode(value)) ?? Data("{}".utf8)) }
    private func ok(_ raw: String = "{}") -> PhoneChatResponse { PhoneChatResponse(body: Data(raw.utf8)) }
    private func fail(_ status: Int, _ code: String, _ message: String) -> PhoneChatResponse { ok(APIErrorBody(error: .init(code: code, message: message)), status: status) }
}

/// Answers every request of the phone chat's client from its `PhoneChatServer`. Like the demo's protocol, it is the only protocol of that
/// session, so a request it does not know gets a 404 and never reaches the network.
final class PhoneChatURLProtocol: URLProtocol {
    private struct WeakServer: @unchecked Sendable { weak var server: PhoneChatServer? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: WeakServer] = [:] // Every access holds `lock`.

    @MainActor static func register(_ server: PhoneChatServer) { lock.lock(); servers[server.host] = WeakServer(server: server); lock.unlock() }
    @MainActor static func unregister(_ server: PhoneChatServer) { lock.lock(); servers[server.host] = nil; lock.unlock() }
    private static func server(for host: String?) -> WeakServer? { lock.lock(); defer { lock.unlock() }; return host.flatMap { servers[$0] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        let method = request.httpMethod ?? "GET"
        let body = request.httpBody ?? Self.read(request.httpBodyStream)
        let headers = Dictionary((request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let target = Self.server(for: url.host)
        Task { @MainActor [weak self] in
#if DEBUG
            if method == "POST", url.path.hasSuffix("/messages"), let delay = target?.server?.sendDelay, delay > .zero { try? await Task.sleep(for: delay) }
#endif
            let answer = target?.server?.respond(method: method, url: url, body: body, headers: headers)
                ?? PhoneChatResponse(status: 404, body: Data(#"{"error":{"code":"not_found","message":"The phone chat has ended."}}"#.utf8))
            guard let self, let client = self.client else { return }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": answer.contentType, "Content-Length": String(answer.body.count)])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: answer.body)
            client.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    /// URLSession moves a body into a stream before it reaches a protocol, so read it from there.
    private static func read(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
