import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where the Mac is and, for a self-signed `https` address, the certificate fingerprint to pin.
public struct ServerEndpoint: Codable, Equatable, Sendable {
    public var baseURL: URL
    public var pin: String?

    public init(baseURL: URL, pin: String? = nil) { self.baseURL = baseURL; self.pin = pin }

    var pinsCertificate: Bool { pin != nil && baseURL.scheme?.lowercased() == "https" }
}

public enum ClientError: Error, Equatable, LocalizedError {
    /// A request with the device token got 401. The token is gone or revoked.
    case unauthorized
    case api(status: Int, code: String, message: String)
    case pairingDenied
    case pairingExpired
    case invalidResponse
    case transport(String)
    /// The Mac did not answer within the request timeout. It is a transport failure that a client may choose not to retry, because
    /// a read that timed out once makes the Mac build the same answer again.
    case timedOut
    /// The Mac answered, but its certificate is not the one the pairing link named. The code was made for another certificate than the
    /// one the Mac serves, so a new code is the fix. It is not a network failure.
    case certificateMismatch

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "This device is no longer paired with the Mac."
        case .api(_, _, let message): return message
        case .pairingDenied: return "The Mac denied this device."
        case .pairingExpired: return "The pairing code expired. Make a new one on the Mac."
        case .invalidResponse: return "The Mac sent an answer this app does not understand."
        case .certificateMismatch: return "This code doesn't match your Mac. Make a new code on the Mac and scan it again."
        // URLSession's own wording ("The request timed out.") is for the log, never for the person.
        case .transport, .timedOut: return "Can't reach your Mac."
        }
    }
}

/// The REST side of the remote API. One instance talks to one Mac with one token (none while pairing).
public final class IronPetClient: @unchecked Sendable {
    public let endpoint: ServerEndpoint
    public let token: String?
    /// This device's node id, sent on the sync routes (`X-IronPet-Node`) so the Mac knows which node calls. Nil outside sync.
    public let node: String?
    let session: URLSession
    /// Set when the session pins the certificate, to tell a rejected pin from a cancelled request.
#if canImport(Security)
    private var pinDelegate: PinnedSessionDelegate?
#endif
    let decoder = WireJSON.makeDecoder()
    private let encoder = WireJSON.makeEncoder()

    /// `protocolClasses`, when given, replaces the session's protocols, so those classes answer every request and nothing reaches the
    /// network. The phone's demo mode passes its sample Mac this way. Sockets do not go through them.
    public init(endpoint: ServerEndpoint, token: String? = nil, node: String? = nil, protocolClasses: [AnyClass] = [], capture: SeenCertificate? = nil) {
        self.endpoint = endpoint
        self.token = token
        self.node = node
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
#if canImport(Darwin)
        configuration.waitsForConnectivity = false
#endif
        // Nothing the Mac answers is kept, not even in memory: screen text must not sit in a cache.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
#if canImport(Security)
        if let capture {
            session = URLSession(configuration: configuration, delegate: CapturingSessionDelegate(seen: capture), delegateQueue: nil)
        } else if endpoint.pinsCertificate, let pin = endpoint.pin {
            let delegate = PinnedSessionDelegate(pin: pin)
            pinDelegate = delegate
            session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        } else {
            session = URLSession(configuration: configuration)
        }
#else
        session = URLSession(configuration: configuration)
#endif
    }

    deinit { session.finishTasksAndInvalidate() }

    func url(_ path: String, query: [URLQueryItem] = [], encodedQuery: String? = nil) -> URL {
        var parts = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = base + path
        parts.queryItems = query.isEmpty ? nil : query
        if let encodedQuery { parts.percentEncodedQuery = encodedQuery }
        return parts.url ?? endpoint.baseURL
    }

    func request(_ method: String, _ path: String, query: [URLQueryItem] = [], encodedQuery: String? = nil, body: Data? = nil, headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: url(path, query: query, encodedQuery: encodedQuery))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func perform(_ request: URLRequest) async throws -> Data { try await performWithResponse(request).data }

    func performWithResponse(_ request: URLRequest, acceptNotModified: Bool = false) async throws -> (data: Data, response: HTTPURLResponse) {
        let data: Data, response: URLResponse
#if canImport(Security)
        pinDelegate?.clearRejection()
#endif
        do { (data, response) = try await session.data(for: request) } catch {
            // A request the app cancelled is not a transport failure. Only the calling task's own cancellation counts: URLSession also
            // reports a rejected certificate pin as `.cancelled`, and that must stay a visible transport error.
            if error is CancellationError || ((error as? URLError)?.code == .cancelled && Task.isCancelled) { throw CancellationError() }
            if (error as? URLError)?.code == .timedOut { throw ClientError.timedOut }
#if canImport(Security)
            if (error as? URLError)?.code == .cancelled, pinDelegate?.lastChallengeWasRejected == true { throw ClientError.certificateMismatch }
#endif
            throw ClientError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        // 304 is an answer, not a failure, for a read that sent the ETag it saved.
        guard (200..<300).contains(http.statusCode) || (acceptNotModified && http.statusCode == 304) else {
            if http.statusCode == 401, token != nil { throw ClientError.unauthorized }
            let detail = (try? decoder.decode(APIErrorBody.self, from: data))?.error
            throw ClientError.api(status: http.statusCode, code: detail?.code ?? "failed", message: detail?.message ?? "The Mac answered \(http.statusCode).")
        }
        return (data, http)
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try decoder.decode(type, from: data) } catch { throw ClientError.invalidResponse }
    }

    func get<T: Decodable>(_ type: T.Type, _ path: String, query: [URLQueryItem] = []) async throws -> T {
        try decode(type, from: try await perform(request("GET", path, query: query)))
    }

    // MARK: Pairing

    public func pair(_ body: PairRequest) async throws -> PairAccepted {
        let data = try encoder.encode(body)
        return try decode(PairAccepted.self, from: try await perform(request("POST", APIPath.pair, body: data)))
    }

    public func pollPairing(id: String, secret: String) async throws -> PairPoll {
        try decode(PairPoll.self, from: try await perform(request("GET", APIPath.pairStatus(id), headers: ["X-Pairing-Secret": secret])))
    }

    // MARK: Device

    public func device() async throws -> RemoteDevice { try await get(RemoteDevice.self, APIPath.deviceMe) }

    /// Unpairs this device on the Mac.
    public func revokeSelf() async throws { _ = try await perform(request("DELETE", APIPath.deviceMe)) }

    /// Requests a separate device token for an Apple Watch from the paired Mac.
    public func issueWatchDevice(deviceName: String = "Apple Watch") async throws -> WatchDeviceIssued {
        let data = try encoder.encode(WatchDeviceRequest(deviceName: deviceName))
        return try decode(WatchDeviceIssued.self, from: try await perform(request("POST", APIPath.devicesWatch, body: data)))
    }

    /// Gives the Mac this client is paired to a token for this Mac, so it can call this one too (sync step 4, decision 4). Only a Mac
    /// may send it. A Mac before step 4 answers 404.
    public func offerPeerToken(_ offer: PeerTokenOffer) async throws {
        _ = try await perform(request("PUT", APIPath.syncPeerToken, body: try encoder.encode(offer)))
    }

    // MARK: Inbox

    /// The inbox. A Mac older than this build answers its own list, and one that has no such route answers 404, which the caller shows as empty.
    public func suggestions() async throws -> [RemoteSuggestion] { try await get(SuggestionListResponse.self, APIPath.suggestions).suggestions }

    /// Marks the item done. The Mac answers with the item's id, or with the task an older Mac made of it. Neither is read.
    public func acceptSuggestion(id: String) async throws {
        _ = try await perform(request("POST", APIPath.acceptSuggestion(id), body: Data("{}".utf8)))
    }

    /// Puts an item this Mac marked done in this run back in the list. It comes back under a new id. A Mac from before reopen answers
    /// 404, and one that no longer remembers the item answers 409.
    public func reopenSuggestion(id: String) async throws -> RemoteSuggestion {
        try await post(RemoteSuggestion.self, APIPath.reopenSuggestion(id), json: [:])
    }

    /// The items marked done today, newest first.
    public func resolvedSuggestions() async throws -> [InboxResolvedEntry] {
        struct Row: Decodable { var id: String; var title: String; var resolved: Date }
        struct Answer: Decodable { var resolved: [Row] }
        return try await get(Answer.self, APIPath.resolvedSuggestions).resolved.map { InboxResolvedEntry(id: $0.id, title: $0.title, resolved: $0.resolved) }
    }

    /// Removes the item.
    public func rejectSuggestion(id: String) async throws {
        _ = try await perform(request("POST", APIPath.rejectSuggestion(id), body: Data("{}".utf8)))
    }

    /// Adds an item the user typed in the Inbox form. `due` is `yyyy-MM-dd`. The Mac answers the item as the list shows it. A Mac from
    /// before labels answers 404, and the caller says the Mac needs an update.
    /// `id` is a stable `inbox_` id the phone made when it queued the item. The Mac answers the item it already made for that id, so a
    /// delivery that is sent twice adds one item. A Mac from before client ids ignores it and adds the item under its own id.
    public func addSuggestion(title: String, notes: String, due: String?, labels: [String], id: String? = nil) async throws -> RemoteSuggestion {
        var json = Self.formJSON(title: title, notes: notes, due: due, labels: labels)
        if let id { json["id"] = id }
        return try await post(RemoteSuggestion.self, APIPath.manualSuggestion, json: json)
    }

    /// Changes only the fields that are not nil. `due` is `.some(nil)` to clear the date and nil to keep it. A Mac from before partial
    /// edits answers 400 when `title` is missing, so a caller that talks to an older Mac sends the title too.
    public func changeSuggestion(id: String, title: String? = nil, notes: String? = nil, due: String?? = nil, labels: [String]? = nil) async throws -> RemoteSuggestion {
        var json: [String: Any] = [:]
        if let title { json["title"] = title }
        if let notes { json["notes"] = notes }
        if let due { json["due"] = due ?? "" }
        if let labels { json["labels"] = labels }
        return try await post(RemoteSuggestion.self, APIPath.editSuggestion(id), json: json)
    }

    /// Replaces an open item's title, description, due date and labels. A nil `due` clears the date.
    public func editSuggestion(id: String, title: String, notes: String, due: String?, labels: [String]) async throws -> RemoteSuggestion {
        try await post(RemoteSuggestion.self, APIPath.editSuggestion(id), json: Self.formJSON(title: title, notes: notes, due: due, labels: labels))
    }

    private static func formJSON(title: String, notes: String, due: String?, labels: [String]) -> [String: Any] {
        ["title": title, "notes": notes, "due": due ?? "", "labels": labels]
    }

    // MARK: Pet, bubbles, agents, alerts, today

    public func pet() async throws -> RemotePet { try await get(RemotePet.self, APIPath.pet) }

    public func perform(trick: String) async throws { _ = try await perform(request("POST", APIPath.trick(trick), body: Data("{}".utf8))) }

    public func bubbles() async throws -> [RemoteBubble] { try await get(BubbleListResponse.self, APIPath.bubbles).bubbles }

    public func press(bubble: String, action: String) async throws {
        _ = try await perform(request("POST", APIPath.bubbleAction(bubble, action), body: Data("{}".utf8)))
    }

    public func agents() async throws -> [RemoteAgent] { try await get(AgentListResponse.self, APIPath.agents).agents }

    public func agent(id: String) async throws -> RemoteAgent { try await get(RemoteAgent.self, APIPath.agent(id)) }

    public func acknowledgeAgent(id: String) async throws { _ = try await perform(request("POST", APIPath.acknowledgeAgent(id), body: Data("{}".utf8))) }

    public func askAboutAgent(id: String) async throws { _ = try await perform(request("POST", APIPath.askAboutAgent(id), body: Data("{}".utf8))) }

    public func alerts() async throws -> [RemoteAlert] { try await get(AlertListResponse.self, APIPath.alerts).alerts }

    /// The record a public id in chat names, with its fields when the Mac can read its kind.
    public func record(_ id: String) async throws -> RecordDetails {
        let data = try await perform(request("GET", APIPath.record(id)))
        do { return try RecordDetails(json: data) } catch { throw ClientError.invalidResponse }
    }

    public func dismissAlert(id: String) async throws { _ = try await perform(request("POST", APIPath.dismissAlert(id), body: Data("{}".utf8))) }

    public func dismissAllAlerts() async throws { _ = try await perform(request("POST", APIPath.dismissAllAlerts, body: Data("{}".utf8))) }

    public func askAboutAlert(id: String) async throws { _ = try await perform(request("POST", APIPath.askAboutAlert(id), body: Data("{}".utf8))) }

    public func today(kind: String) async throws -> RemoteToday {
        try await get(RemoteToday.self, APIPath.today, query: [URLQueryItem(name: "kind", value: kind)])
    }

    // MARK: Assets

    public func assetManifest() async throws -> [RemoteAsset] { try await get(AssetManifestResponse.self, APIPath.assetManifest).assets }

    public func downloadAsset(sha256: String) async throws -> Data { try await perform(request("GET", APIPath.asset(sha256))) }

    /// The image behind a `screenshot` message of the open chat. It throws the Mac's reason, such as "the file is no longer on the Mac".
    public func downloadChatImage(messageID: String, agentId: String? = nil) async throws -> Data {
        try await perform(request("GET", APIPath.chatMessageFile(messageID), query: Self.agentQuery(agentId)))
    }

    /// A file a reply named, anywhere the Mac user can read: the start of a text file, an image or a PDF. It throws the Mac's reason,
    /// such as "the Mac does not send keys or .env files to the phone".
    /// `thread` names the thread the phone reads the path in. The Mac ignores it.
    /// `bytes` asks for part of a file with a `Range` header. The Mac honours it for a video only, and answers 206 with the part and the
    /// file's size in `totalBytes`. A video asked for without a range comes back as its first part.
    public func filePreview(path: String, thread: String? = nil, agentId: String? = nil, bytes: Range<Int>? = nil) async throws -> RemoteFilePreview {
        // Every character but the unreserved ones is escaped, so a `+` or `&` in a file name reaches the Mac as it is.
        let value = path.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")) ?? path
        var headers: [String: String] = [:]
        if let bytes, !bytes.isEmpty { headers["Range"] = "bytes=\(bytes.lowerBound)-\(bytes.upperBound - 1)" }
        let (data, response) = try await performWithResponse(request("GET", APIPath.filePreview, encodedQuery: "path=" + value + Self.encodedQuery(thread: thread, agentId: agentId), headers: headers))
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        // `Content-Range: bytes 0-1023/52428800` ends with the file's size.
        let total = response.statusCode == 206 ? response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) } : nil
        return RemoteFilePreview(path: path, contentType: type, data: data, truncated: response.value(forHTTPHeaderField: "X-Ironpet-Truncated") == "1", totalBytes: total)
    }

    /// The entries of a folder a reply named, under the access rules of `filePreview`. A Mac that predates the route answers with an error that
    /// says so, and the Mac's refusal reaches the caller as it does for a file.
    public func folderListing(path: String, thread: String? = nil, agentId: String? = nil) async throws -> RemoteFolderListing {
        let value = path.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")) ?? path
        let data = try await perform(request("GET", APIPath.fileList, encodedQuery: "path=" + value + Self.encodedQuery(thread: thread, agentId: agentId)))
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let folder = object["path"] as? String else { throw ClientError.invalidResponse }
        let entries = (object["entries"] as? [[String: Any]] ?? []).compactMap { item -> RemoteFolderEntry? in
            guard let name = item["name"] as? String else { return nil }
            return RemoteFolderEntry(name: name, isFolder: item["kind"] as? String == "folder", size: item["size"] as? Int,
                                     modified: (item["modified"] as? Double).map { Date(timeIntervalSince1970: $0) })
        }
        return RemoteFolderListing(path: folder, entries: entries)
    }

    // MARK: Chat

    func post<T: Decodable>(_ type: T.Type, _ path: String, query: [URLQueryItem] = [], json: [String: Any] = [:]) async throws -> T {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try decode(type, from: try await perform(request("POST", path, query: query, body: data)))
    }

    func post(_ path: String, query: [URLQueryItem] = [], json: [String: Any] = [:]) async throws {
        _ = try await perform(request("POST", path, query: query, body: try JSONSerialization.data(withJSONObject: json)))
    }

    /// The `thread` and `agentId` parameters of a file preview, already percent-encoded and each starting with `&`. Nil and empty values add nothing.
    private static func encodedQuery(thread: String?, agentId: String?) -> String {
        var extra = ""
        for (name, value) in [("thread", thread), ("agentId", agentId)] {
            guard let value, !value.isEmpty, let escaped = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) else { continue }
            extra += "&\(name)=" + escaped
        }
        return extra
    }

    /// The `agentId` query item of a chat call. Nil, and the empty id, add nothing, so the call is agent 1's and an older Mac sees the
    /// request it always saw.
    static func agentQuery(_ agentId: String?) -> [URLQueryItem] {
        guard let agentId, !agentId.isEmpty else { return [] }
        return [URLQueryItem(name: "agentId", value: agentId)]
    }

    /// The chat. With `limit`, the newest `limit` messages, or the ones before `before`; `hasMore` says whether older ones exist. A Mac
    /// older than paging ignores the query and sends the whole thread, with `hasMore` nil.
    /// The chat, unless it is still the one the phone saved. `etag` is the ETag of that saved chat. The answer is `.notModified` when the
    /// Mac says nothing changed, or the chat with the ETag to save next time.
    public func chatIfChanged(etag: String?, limit: Int? = nil, before: String? = nil, after: Int? = nil, epoch: String? = nil, agentId: String? = nil) async throws -> ChatRead {
        var query = Self.agentQuery(agentId)
        // The cursor of the last answer: the Mac sends only the messages that changed since. An older Mac ignores both.
        if let after, let epoch {
            query.append(URLQueryItem(name: "after", value: String(after)))
            query.append(URLQueryItem(name: "epoch", value: epoch))
        }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        var headers: [String: String] = [:]
        if let etag { headers["If-None-Match"] = etag }
        var urlRequest = request("GET", APIPath.chat, query: query, headers: headers)
        // URLSession's own cache would turn a 304 back into the cached 200, so the answer would not be the Mac's.
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, http) = try await performWithResponse(urlRequest, acceptNotModified: true)
        if http.statusCode == 304 { return .notModified }
        return .snapshot(try decode(RemoteChatSnapshot.self, from: data), etag: http.value(forHTTPHeaderField: "ETag"))
    }

    public func chat(limit: Int? = nil, before: String? = nil, agentId: String? = nil) async throws -> RemoteChatSnapshot {
        var query = Self.agentQuery(agentId)
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        return try await get(RemoteChatSnapshot.self, APIPath.chat, query: query)
    }

    public func chatMessage(id: String, agentId: String? = nil) async throws -> RemoteChatItem {
        try await get(RemoteChatItem.self, APIPath.chatMessage(id), query: Self.agentQuery(agentId))
    }

    public func chatThreads(agentId: String? = nil) async throws -> [RemoteChatThread] {
        try await get(ChatThreadListResponse.self, APIPath.chatThreads, query: Self.agentQuery(agentId)).threads
    }

    /// A saved session, a page at a time: the newest `limit` messages, or the `limit` before `before`. A Mac that ignores both answers
    /// the whole thread with no `has_more`.
    public func chatThread(id: String, limit: Int? = nil, before: String? = nil, agentId: String? = nil) async throws -> RemoteChatThreadDetail {
        var query = Self.agentQuery(agentId)
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        return try await get(RemoteChatThreadDetail.self, APIPath.chatThread(id), query: query)
    }

    /// Every match of `query` in the whole chat, or in the saved session `thread`, counted by the Mac from its store. A Mac from before
    /// this route answers 404 and the caller searches the messages it holds.
    public func chatFind(query: String, thread: String? = nil, agentId: String? = nil) async throws -> [RemoteChatFind.Match] {
        var items = Self.agentQuery(agentId)
        items.append(URLQueryItem(name: "q", value: query))
        if let thread { items.append(URLQueryItem(name: "thread", value: thread)) }
        return try await get(RemoteChatFindResult.self, APIPath.chatFind, query: items).matches
    }

    /// The messages from a few above `through` up to `before`, oldest first, and whether older ones remain. For a jump to a match.
    public func chatAround(through: String, before: String, thread: String? = nil, agentId: String? = nil) async throws -> RemoteChatAround {
        var items = Self.agentQuery(agentId)
        items.append(URLQueryItem(name: "through", value: through))
        items.append(URLQueryItem(name: "before", value: before))
        if let thread { items.append(URLQueryItem(name: "thread", value: thread)) }
        return try await get(RemoteChatAround.self, APIPath.chatAround, query: items)
    }

    /// The agents of the Mac, enabled or not, in the order the Mac lists them (agent 1 first). A Mac from before several agents has no
    /// such route and answers 404, so the caller treats a failure as "agent 1 only".
    public func agentRecords() async throws -> [RemoteAgentRecord] { try await get(AgentRecordListResponse.self, APIPath.agentRecords).agents }

    /// Sends a message into the chat the Mac has open. `uploadIDs` come from `upload`. `clientID` is a UUID the phone made for this message.
    @discardableResult
    public func sendMessage(text: String, uploadIDs: [String] = [], reply: RemoteReplyRef? = nil, clientID: String? = nil, agentId: String? = nil, spoken: Bool = false, voiceInput: Bool = false) async throws -> RemoteSendResult {
        let body = Self.messageBody(text: text, uploadIDs: uploadIDs, reply: reply, clientID: clientID, spoken: spoken, voiceInput: voiceInput)
        return try await post(RemoteSendResult.self, APIPath.chatSend, query: Self.agentQuery(agentId), json: body)
    }

    /// Sends a message into the session `threadID` of the Mac (sync step 4). The Mac opens the session first when it is not open, and
    /// answers 409 (`ClientError.api` with status 409) while a turn runs there, so the caller keeps the message and sends it again.
    /// A session the Mac does not run is 403 `read_only`. `clientID` makes a resend create nothing.
    @discardableResult
    public func sendMessage(threadID: String, text: String, uploadIDs: [String] = [], reply: RemoteReplyRef? = nil, clientID: String? = nil,
                            spoken: Bool = false, voiceInput: Bool = false) async throws -> RemoteSendResult {
        let body = Self.messageBody(text: text, uploadIDs: uploadIDs, reply: reply, clientID: clientID, spoken: spoken, voiceInput: voiceInput)
        return try await post(RemoteSendResult.self, APIPath.chatThreadMessages(threadID), json: body)
    }

    /// Runs a handler of the widget on the message `itemID` in the session `threadID`. `revision` is the widget's revision the caller drew.
    /// The answer holds the widget as it is now, also when the click was refused (`problem`).
    public func chatWidgetClick(thread: String, item: String, handler: String, value: String? = nil, revision: Int) async throws -> RemoteChatWidgetClick {
        var body: [String: Any] = ["handler": handler, "revision": revision]
        if let value { body["value"] = value }
        return try await post(RemoteChatWidgetClick.self, APIPath.chatThreadItemWidgetClick(thread, item: item), json: body)
    }

    /// The image of the message `itemID` in the session `threadID`, from the Mac that runs it. It throws the Mac's reason, such as
    /// "the file is no longer on the Mac".
    public func downloadChatImage(threadID: String, itemID: String) async throws -> Data {
        try await perform(request("GET", APIPath.chatThreadItemFile(threadID, item: itemID)))
    }

    /// The image a synced session holds as a reference (`ironpet-image://<node>/<session>/<item>`), from the device that made it. The
    /// caller picks the client for `image.node`.
    public func downloadChatImage(_ image: SyncedImage) async throws -> Data {
        try await downloadChatImage(threadID: image.session, itemID: image.item)
    }

    private static func messageBody(text: String, uploadIDs: [String], reply: RemoteReplyRef?, clientID: String?, spoken: Bool, voiceInput: Bool) -> [String: Any] {
        var body: [String: Any] = ["text": text]
        if spoken { body["spoken"] = true }
        if voiceInput { body["voice_input"] = true }
        // The Mac dedupes on the client id, so a send that is repeated over HTTPS after the socket lost its ack creates one message.
        if let clientID { body["client_id"] = clientID }
        if !uploadIDs.isEmpty { body["upload_ids"] = uploadIDs }
        if let reply {
            var quote: [String: Any] = ["item_id": reply.itemID]
            if let selection = reply.selectionText { quote["selection_text"] = selection }
            body["reply"] = quote
        }
        return body
    }

    public func stopChat(agentId: String? = nil) async throws { try await post(APIPath.chatStop, query: Self.agentQuery(agentId)) }

    /// Stops one background row. The Mac changes the row when the agent or the job store reports it.
    public func stopBackground(id: String, agentId: String? = nil) async throws { try await post(APIPath.chatBackgroundStop(id), query: Self.agentQuery(agentId)) }

    public func clearFinishedBackground(agentId: String? = nil) async throws { try await post(APIPath.chatBackgroundClear, query: Self.agentQuery(agentId)) }

    /// Makes a saved thread the Mac's open chat. The Mac answers 409 while a turn runs or a question waits.
    public func openThread(id: String, agentId: String? = nil) async throws { try await post(APIPath.chatOpen(id), query: Self.agentQuery(agentId)) }

    public func newChat(agentId: String? = nil) async throws { try await post(APIPath.chatNew, query: Self.agentQuery(agentId)) }

    /// Changes the chat's agent, model, folder or permission mode. The Mac answers 409 while a turn runs, for all but `mode`.
    public func setChatOptions(_ change: RemoteChatOptionsChange, agentId: String? = nil) async throws {
        _ = try await perform(request("PATCH", APIPath.chatOptions, query: Self.agentQuery(agentId), body: try JSONSerialization.data(withJSONObject: change.json)))
    }

    /// `always` also remembers the tool, for the phone's own agent. A Mac ignores it.
    public func decide(approval id: String, allow: Bool, always: Bool = false, agentId: String? = nil) async throws {
        try await post(APIPath.chatApproval(id), query: Self.agentQuery(agentId), json: always ? ["allow": allow, "always": true] : ["allow": allow])
    }

    public func answer(form id: String, answers: [String: RemoteFormAnswer], agentId: String? = nil) async throws {
        try await post(APIPath.chatForm(id), query: Self.agentQuery(agentId), json: ["answers": Self.json(answers)])
    }

    public func submit(form id: String, answers: [String: RemoteFormAnswer] = [:], agentId: String? = nil) async throws {
        try await post(APIPath.chatFormSubmit(id), query: Self.agentQuery(agentId), json: ["answers": Self.json(answers)])
    }

    public func skip(form id: String, agentId: String? = nil) async throws { try await post(APIPath.chatFormSkip(id), query: Self.agentQuery(agentId)) }

    private static func json(_ answers: [String: RemoteFormAnswer]) -> [String: Any] {
        answers.mapValues { answer -> Any in
            switch answer {
            case .text(let text): return text
            case .list(let list): return list
            case .flag(let flag): return flag
            }
        }
    }

    /// Uploads one photo or file, up to 20 MiB, as the raw body. The answer's id goes into `sendMessage`.
    public func upload(_ data: Data, fileName: String, contentType: String) async throws -> RemoteUpload {
        var request = request("POST", APIPath.uploads, body: data, headers: ["Content-Type": contentType,
                                                                              "X-File-Name": fileName.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"])
        request.timeoutInterval = 120
        return try decode(RemoteUpload.self, from: try await perform(request))
    }
}
