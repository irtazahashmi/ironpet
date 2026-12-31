import CryptoKit
import Foundation
import IronPetKit
import Network

/// A stand-in for the Mac's remote API on 127.0.0.1, for `swift test` and the iOS unit and UI tests. It serves canned DTOs, answers
/// pairing as configured, records every request and speaks enough WebSocket to push events. The same file is compiled into the iOS test targets.
final class MockIronPetServer: @unchecked Sendable {
    enum PairingOutcome { case allow, deny, expire }

    struct Recorded: Equatable {
        var method: String
        var path: String
        var query: String
        var headers: [String: String]
        var body: Data

        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var line: String { "\(method) \(path)" }
    }

    let code = "mock-pairing-code"
    let token = "ipt_mock-token"
    let deviceID = "device-1"
    /// The node id and name the mock Mac hands out with a token.
    static let macNode = "node_mockmac000000001"
    let macNodeID: String
    let macName = "Mock Mac"

    /// The mock Mac's change log, served by the sync routes. Tests add the Mac's sessions to it.
    let syncLog: MockSyncLog

    private let queue = DispatchQueue(label: "mock-ironpet-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var sockets: [NWConnection] = []
    private var _suggestions: [RemoteSuggestion]
    private var _requests: [Recorded] = []
    private var _outcome: PairingOutcome = .allow
    private var _pendingPolls = 1
    private var polls = 0
    private var _tokenValid = true
    private var _seq = 0
    private var buffer: [RemoteEvent] = []
    private var _gapOnNextConnect = false
    private var _resumeSupported = false
    private var _epoch = "mock-epoch-1"
    private var _bufferFloor = 0
    private var _replayDelay = 0.0
    private var _socketURLs: [String] = []
    private var _pet = RemotePet(name: "Ghost", mood: "idle", badge: 0, tricks: ["Wave", "Jump", "Dance", "Zoomies"])
    private var _bubbles: [RemoteBubble] = MockIronPetServer.sampleBubbles
    private var _agents: [RemoteAgent] = MockIronPetServer.sampleAgents
    private var _alerts: [RemoteAlert] = MockIronPetServer.sampleAlerts
    private var _dashboardViews: [String: RemoteDashboardView] = [:]
    private var _dashboardList: [RemoteDashboard] = []
    private var _onDashboardClick: ((String) -> Void)?
    private var _chatWidgetClick = RemoteChatWidgetClick(widget: RemoteChatWidget(tree: DashboardNode(type: "text", text: "after"), revision: 1))
    private var _today: [String: RemoteToday] = ["brief": MockIronPetServer.sampleBrief, "recap": MockIronPetServer.sampleRecap]
    private var _assetData: [String: Data] = [:]
    private var _assets: [RemoteAsset] = []
    private var _chat = MockIronPetServer.sampleChat
    private var _chatThreads = MockIronPetServer.sampleThreads
    private var _agentRecords: [RemoteAgentRecord]?
    private var _addedByPhone: [[String: Any]] = []
    private var _phoneAgentRegistrations: [[String: Any]] = []
    private var _addRefusal: (status: Int, message: String)?
    private var _agentChats: [String: RemoteChatSnapshot] = [:]
    private var _agentThreads: [String: [RemoteChatThread]] = [:]
    private var _threadItems: [String: [RemoteChatItem]] = ["th-1": [RemoteChatItem(id: "th-1-u", kind: "user", text: "Old question"), RemoteChatItem(id: "th-1-a", kind: "assistant", text: "Old answer")]]
    private var _openConflict: String?
    private var _uploadFails = false
    private var _brokenRoutes: [String: Int] = [:]
    private var _uploads: [String: Data] = [:]
    private var _chatImages: [String: Data] = [:]
    private var _chatImageHits = 0
    private var _previews: [String: (data: Data, contentType: String, truncated: Bool)] = [:]
    private var _uploadNames: [String: String] = [:]
    private var _uploadDelay: TimeInterval = 0
    private var _sendFails = false
    private var _sessionConflicts = 0
    private var _threadsIgnoreLimit = false
    private var _findUnsupported = false
    private var _findReads = 0
    private var _sessionSends: [(thread: String, text: String, clientID: String?)] = []
    private var _chatReadFailures = 0
    private var _chatCursor: (epoch: String, seq: Int, changed: Set<String>)?
    private var _sendDelay: TimeInterval = 0
    private var _formDelay: TimeInterval = 0
    private var _formFails = false
    private var _sendPushesFirst = false
    private var _legacyEvents = false
    private var _messageReadDelay: TimeInterval = 0
    private var _messageReads = 0
    private var _readsInFlight = 0
    private var _maxReadsInFlight = 0
    fileprivate var _p4 = MockPhaseFour()
    private let encoder = WireJSON.makeEncoder()
    private(set) var port: UInt16 = 0
    private let tlsIdentity: SecIdentity?

    /// With `tlsIdentity` the server speaks HTTPS using that certificate, for the pinning tests.
    /// `node` is the node id of the mock Mac, for a test that pairs with two of them.
    init(suggestions: [RemoteSuggestion] = MockIronPetServer.sampleSuggestions,
         tlsIdentity: SecIdentity? = nil, node: String = MockIronPetServer.macNode) {
        self.tlsIdentity = tlsIdentity
        macNodeID = node
        syncLog = MockSyncLog(node: node)
        _suggestions = suggestions
    }

    static let sampleSuggestions: [RemoteSuggestion] = [
        RemoteSuggestion(id: "s-1", title: "Send the notes to Bo", origin: "meeting"),
        RemoteSuggestion(id: "s-2", title: "Check the flaky build", origin: "automation", originDetail: "CI watcher (a1)"),
    ]

    static let sampleBubbles: [RemoteBubble] = [
        RemoteBubble(id: "session:a", symbol: "checkmark.circle.fill", title: "demo-app: Done", body: "Edited 3 files",
                     actions: [RemoteBubbleAction(id: "act-open", title: "Open", style: "primary"), RemoteBubbleAction(id: "act-snooze", title: "Snooze")]),
        RemoteBubble(id: "approval:1", symbol: "hand.raised.fill", title: "Ghost wants to: Run this command?", macOnly: true),
    ]

    static let sampleAgents: [RemoteAgent] = [
        RemoteAgent(id: "s-needs", status: .needsInput, statusLabel: "Needs input", workspace: "demo-app", prompt: "Fix the login test",
                    detail: "Allow npm test?", summary: "Edited login.ts"),
        RemoteAgent(id: "s-run", source: "codex", sourceName: "Codex", status: .running, statusLabel: "Running", workspace: "api"),
        RemoteAgent(id: "s-done", status: .done, statusLabel: "Done", workspace: "docs", summary: "Edited 2 files", editedFiles: ["/a/README.md", "/a/SPEC.md"],
                    lastResponse: "Updated the docs."),
    ]

    static let sampleAlerts: [RemoteAlert] = [
        RemoteAlert(id: "al-ci", title: "CI failed on main", subtitle: "build #42", label: "CI failed", mood: "failed", url: "https://example.com/build/42"),
        RemoteAlert(id: "al-pr", title: "Review requested", label: "Review", canAsk: false),
    ]

    static let sampleBrief = RemoteToday(kind: "brief", title: "Morning brief", lines: ["1 agent needs you"], sections: [
        TodaySection(id: "agents", title: "Agents", items: [TodayItem(id: "i-session", symbol: "terminal", title: "demo-app", target: TodayTarget(type: .session, id: "s-needs"))]),
        TodaySection(id: "alerts", title: "Alerts", items: [TodayItem(id: "i-alert", symbol: "exclamationmark.triangle", title: "CI failed", target: TodayTarget(type: .alert, id: "al-ci", url: "https://example.com/build/42"))]),
        TodaySection(id: "meetings", title: "Meetings", items: [TodayItem(id: "i-meeting", symbol: "person.2", title: "Standup", target: TodayTarget(type: .meeting, id: "2026-01-01-standup"))]),
    ])

    static let sampleRecap = RemoteToday(kind: "recap", title: "Today's recap", sections: [
        TodaySection(id: "done", title: "Finished", items: [TodayItem(id: "r-1", title: "demo-app finished", target: TodayTarget(type: .session, id: "s-needs"))]),
    ])

    // MARK: State

    var baseURL: URL { URL(string: "\(tlsIdentity == nil ? "http" : "https")://127.0.0.1:\(port)")! }
    var pairingLink: String { pairingLink() }
    func pairingLink(fingerprint: String?) -> String { pairingLink(fingerprint) }
    private func pairingLink(_ fingerprint: String? = nil) -> String {
        "ironpet://pair?u=\(baseURL.absoluteString)&c=\(code)" + (fingerprint.map { "&f=\($0)" } ?? "")
    }

    var requests: [Recorded] { lock.lock(); defer { lock.unlock() }; return _requests }
    var suggestions: [RemoteSuggestion] { get { lock.lock(); defer { lock.unlock() }; return _suggestions } set { lock.lock(); _suggestions = newValue; lock.unlock() } }
    var outcome: PairingOutcome { get { lock.lock(); defer { lock.unlock() }; return _outcome } set { lock.lock(); _outcome = newValue; lock.unlock() } }
    /// How many polls answer `pending` before the outcome.
    var pendingPolls: Int { get { lock.lock(); defer { lock.unlock() }; return _pendingPolls } set { lock.lock(); _pendingPolls = newValue; lock.unlock() } }
    /// False answers every token request with 401.
    var tokenValid: Bool { get { lock.lock(); defer { lock.unlock() }; return _tokenValid } set { lock.lock(); _tokenValid = newValue; lock.unlock() } }
    /// The next socket that connects gets `resync` after `hello`, as if the buffer had lost its events.
    var gapOnNextConnect: Bool { get { lock.lock(); defer { lock.unlock() }; return _gapOnNextConnect } set { lock.lock(); _gapOnNextConnect = newValue; lock.unlock() } }
    /// True makes the mock a Mac that can resume: its hello announces `events.resume` and an epoch, and a socket opened with `since`
    /// gets the missed events and then `resumed`, or `resync` when the `since` is too old or from another epoch. False is an older Mac.
    var resumeSupported: Bool { get { lock.lock(); defer { lock.unlock() }; return _resumeSupported } set { lock.lock(); _resumeSupported = newValue; lock.unlock() } }
    /// Names this launch of the mock Mac. Changing it is a Mac restart: a phone that sends the old one gets `resync`.
    var epoch: String { get { lock.lock(); defer { lock.unlock() }; return _epoch } set { lock.lock(); _epoch = newValue; lock.unlock() } }
    /// Seconds between the hello frame and the replay that follows it, so a test can tell which signal the phone acts on.
    var replayDelay: Double { get { lock.lock(); defer { lock.unlock() }; return _replayDelay } set { lock.lock(); _replayDelay = newValue; lock.unlock() } }
    /// Events with a seq at or below this are gone from the mock's buffer, so a `since` below it is too old.
    var bufferFloor: Int { get { lock.lock(); defer { lock.unlock() }; return _bufferFloor } set { lock.lock(); _bufferFloor = newValue; lock.unlock() } }
    /// The request target of every socket upgrade, such as `/v1/events?since=3`.
    var socketURLs: [String] { lock.lock(); defer { lock.unlock() }; return _socketURLs }
    var openSocketCount: Int { lock.lock(); defer { lock.unlock() }; return sockets.count }

    var pet: RemotePet { get { lock.lock(); defer { lock.unlock() }; return _pet } set { lock.lock(); _pet = newValue; lock.unlock() } }
    var bubbles: [RemoteBubble] { get { lock.lock(); defer { lock.unlock() }; return _bubbles } set { lock.lock(); _bubbles = newValue; lock.unlock() } }
    var agents: [RemoteAgent] { get { lock.lock(); defer { lock.unlock() }; return _agents } set { lock.lock(); _agents = newValue; lock.unlock() } }
    /// What `GET /v1/dashboards` answers: the rows of the list, which a live Mac sends with their approval state.
    var dashboardList: [RemoteDashboard] { get { lock.lock(); defer { lock.unlock() }; return _dashboardList } set { lock.lock(); _dashboardList = newValue; lock.unlock() } }
    /// What `GET /v1/dashboards/:id/view` answers, by dashboard id. An id with no entry gets 404. Change it, then `publish` `dashboards.changed`.
    var dashboardViews: [String: RemoteDashboardView] { get { lock.lock(); defer { lock.unlock() }; return _dashboardViews } set { lock.lock(); _dashboardViews = newValue; lock.unlock() } }
    /// Runs when a `click` request arrives, before the answer. A test publishes `dashboards.changed` from it, as the Mac does for a handler that writes data.
    var onDashboardClick: ((String) -> Void)? { get { lock.lock(); defer { lock.unlock() }; return _onDashboardClick } set { lock.lock(); _onDashboardClick = newValue; lock.unlock() } }
    /// What a click on a chat widget answers.
    var chatWidgetClick: RemoteChatWidgetClick { get { lock.lock(); defer { lock.unlock() }; return _chatWidgetClick } set { lock.lock(); _chatWidgetClick = newValue; lock.unlock() } }
    var alerts: [RemoteAlert] { get { lock.lock(); defer { lock.unlock() }; return _alerts } set { lock.lock(); _alerts = newValue; lock.unlock() } }
    /// The sheet the Mac serves as `pet.sprite`. Setting a new one changes the manifest, like picking another pet on the Mac.
    func setSprite(_ data: Data) {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let atlas = Atlas.load(data: data)
        lock.lock()
        _assetData[hash] = data
        _assets.removeAll { $0.id == "pet.sprite" }
        _assets.insert(RemoteAsset(id: "pet.sprite", name: "sheet.png", sha256: hash, bytes: data.count, width: atlas == nil ? nil : Atlas.width,
                                   height: atlas.map { $0.rows.count * Int(Atlas.cell.height) }), at: 0)
        lock.unlock()
    }

    /// The custom chat background the Mac serves as `chat.background`, as if it was picked on the Mac. The hash is the image's SHA-256.
    @discardableResult
    func setBackgroundImage(_ data: Data) -> String {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        _assetData[hash] = data
        _assets.removeAll { $0.id == "chat.background" }
        _assets.append(RemoteAsset(id: "chat.background", kind: "background", name: "custom.jpg", sha256: hash, bytes: data.count, contentType: "image/jpeg"))
        _p4.config.chat.background = "custom"
        _pet.background = "custom"
        _pet.backgroundAsset = "chat.background"
        lock.unlock()
        return hash
    }

    /// The chat the Mac has open, as `GET /v1/chat/current` answers it. Change it, then `publish` the event a real Mac would.
    var chat: RemoteChatSnapshot { get { lock.lock(); defer { lock.unlock() }; return _chat } set { lock.lock(); _chat = newValue; lock.unlock() } }
    var chatThreads: [RemoteChatThread] { get { lock.lock(); defer { lock.unlock() }; return _chatThreads } set { lock.lock(); _chatThreads = newValue; lock.unlock() } }
    /// When set, opening a thread or starting a new chat answers 409 with this text, as a Mac with a running turn does.
    var openConflict: String? { get { lock.lock(); defer { lock.unlock() }; return _openConflict } set { lock.lock(); _openConflict = newValue; lock.unlock() } }
    /// Routes that answer with a fixed status instead of their data, by exact path. Status 200 answers a body the client cannot decode.
    var brokenRoutes: [String: Int] { get { lock.lock(); defer { lock.unlock() }; return _brokenRoutes } set { lock.lock(); _brokenRoutes = newValue; lock.unlock() } }
    /// True answers every upload with 500.
    var uploadFails: Bool { get { lock.lock(); defer { lock.unlock() }; return _uploadFails } set { lock.lock(); _uploadFails = newValue; lock.unlock() } }
    /// Seconds the mock waits before it answers an upload, to look at the app while a send is in flight.
    var uploadDelay: TimeInterval { get { lock.lock(); defer { lock.unlock() }; return _uploadDelay } set { lock.lock(); _uploadDelay = newValue; lock.unlock() } }
    /// The bytes `GET /v1/chat/messages/:id/file` serves for a message id. A message without them gets the Mac's 404 for a missing file.
    func setChatImage(_ data: Data?, for id: String) { lock.lock(); _chatImages[id] = data; lock.unlock() }
    /// How many sends by session id answer 409 before one goes through, as while a turn runs on the Mac.
    var sessionConflicts: Int { get { lock.lock(); defer { lock.unlock() }; return _sessionConflicts } set { lock.lock(); _sessionConflicts = newValue; lock.unlock() } }
    /// The sends by session id the mock Mac took: the session, the text and the client id.
    var sessionSends: [(thread: String, text: String, clientID: String?)] { lock.lock(); defer { lock.unlock() }; return _sessionSends }
    /// True makes `GET /v1/chat/threads/:id` answer the whole thread with no `has_more`, as a Mac from before the route paged.
    var threadsIgnoreLimit: Bool { get { lock.lock(); defer { lock.unlock() }; return _threadsIgnoreLimit } set { lock.lock(); _threadsIgnoreLimit = newValue; lock.unlock() } }
    /// The messages of a saved thread, which `GET /v1/chat/threads/:id` and a send into it read.
    /// True makes `GET /v1/chat/find` and `/v1/chat/around` answer 404, as a Mac from before them does.
    var findUnsupported: Bool { get { lock.lock(); defer { lock.unlock() }; return _findUnsupported } set { lock.lock(); _findUnsupported = newValue; lock.unlock() } }
    /// How many times `GET /v1/chat/find` was read.
    var findReads: Int { lock.lock(); defer { lock.unlock() }; return _findReads }
    func setThreadItems(_ items: [RemoteChatItem], for id: String) { lock.lock(); _threadItems[id] = items; lock.unlock() }
    /// The folder the mock Mac's chat works in. `GET /v1/files/preview` answers 404 when no file was set for a path with
    /// `setFilePreview`, and 403 for a key or `.env` path, with the Mac's own wording.
    /// A file the preview route sends for `path`.
    func setFilePreview(_ data: Data, path: String, contentType: String = "text/plain; charset=utf-8", truncated: Bool = false) {
        lock.lock(); _previews[path] = (data, contentType, truncated); lock.unlock()
    }
    /// The paths the preview route was asked for, decoded.
    var previewRequests: [String] {
        lock.lock(); defer { lock.unlock() }
        return _requests.filter { $0.path == "/v1/files/preview" }.map { Self.previewPath($0.query) }
    }
    fileprivate static func previewPath(_ query: String) -> String {
        let value = query.split(separator: "&").first { $0.hasPrefix("path=") }.map { String($0.dropFirst(5)) } ?? ""
        return value.removingPercentEncoding ?? value
    }

    /// How many times the file route was asked for an image, to show that a screenshot is fetched once.
    var chatImageRequests: Int { lock.lock(); defer { lock.unlock() }; return _chatImageHits }
    /// The next sends answer 500 while this is true.
    var sendFails: Bool { get { lock.lock(); defer { lock.unlock() }; return _sendFails } set { lock.lock(); _sendFails = newValue; lock.unlock() } }
    /// How many of the next chat reads (the whole chat or one message) answer 503, as a Mac that is busy or out of reach does through a proxy. `Int.max` is an outage, and 0 ends it. A dropped
    /// connection is not used because URLSession sends a dropped GET again by itself.
    /// When set, chat answers carry this `epoch` and `seq`, and a read with a matching `after` and `epoch` gets only the items in `changed`
    /// with `delta: true`, as a Mac that supports incremental sync does. Nil answers as an older Mac does.
    var chatCursor: (epoch: String, seq: Int, changed: Set<String>)? { get { lock.lock(); defer { lock.unlock() }; return _chatCursor } set { lock.lock(); _chatCursor = newValue; lock.unlock() } }
    var chatReadFailures: Int { get { lock.lock(); defer { lock.unlock() }; return _chatReadFailures } set { lock.lock(); _chatReadFailures = newValue; lock.unlock() } }
    /// Seconds the Mac takes to answer a send after it has recorded the message.
    var sendDelay: TimeInterval { get { lock.lock(); defer { lock.unlock() }; return _sendDelay } set { lock.lock(); _sendDelay = newValue; lock.unlock() } }
    /// Seconds the Mac takes to answer a form answer, Submit or Skip.
    var formDelay: TimeInterval { get { lock.lock(); defer { lock.unlock() }; return _formDelay } set { lock.lock(); _formDelay = newValue; lock.unlock() } }
    /// The next form answers, Submits and Skips answer 409 while this is true, as a Mac whose question already closed does.
    var formFails: Bool { get { lock.lock(); defer { lock.unlock() }; return _formFails } set { lock.lock(); _formFails = newValue; lock.unlock() } }
    /// Push the `chat.item` event before the answer to the send, as a fast socket can.
    var sendPushesFirst: Bool { get { lock.lock(); defer { lock.unlock() }; return _sendPushesFirst } set { lock.lock(); _sendPushesFirst = newValue; lock.unlock() } }
    /// Adds a user message as the Mac's chat would after a voice transcript, and pushes its `chat.item` event.
    func pushUserItem(text: String, origin: String) {
        let id = UUID().uuidString.lowercased()
        lock.lock(); _chat.items.append(RemoteChatItem(id: id, kind: "user", date: Date(), origin: origin, text: text)); lock.unlock()
        _ = publish(RemoteEvent.chatItem, id: id)
    }
    /// True makes `streamChunk` send `chat.item` without the text, as a Mac before this change does.
    var legacyEvents: Bool { get { lock.lock(); defer { lock.unlock() }; return _legacyEvents } set { lock.lock(); _legacyEvents = newValue; lock.unlock() } }
    /// Seconds `GET /v1/chat/messages/:id` takes to answer, as a slow route to the Mac does.
    var messageReadDelay: TimeInterval { get { lock.lock(); defer { lock.unlock() }; return _messageReadDelay } set { lock.lock(); _messageReadDelay = newValue; lock.unlock() } }
    /// The single-message reads waiting for an answer now.
    var messageReadsInFlight: Int { lock.lock(); defer { lock.unlock() }; return _readsInFlight }
    /// The most single-message reads that were waiting for an answer at one time.
    var maxMessageReadsInFlight: Int { lock.lock(); defer { lock.unlock() }; return _maxReadsInFlight }
    /// How many times a single message was read with a GET.
    var messageReads: Int { lock.lock(); defer { lock.unlock() }; return _messageReads }
    /// The bytes of an upload by id.
    func uploaded(_ id: String) -> Data? { lock.lock(); defer { lock.unlock() }; return _uploads[id] }

    /// Appends `text` to an assistant item and sends `chat.item` for it, as one streamed chunk does on the Mac. Makes the item when it is new.
    func streamChunk(item id: String, _ text: String) {
        lock.lock()
        if let index = _chat.items.firstIndex(where: { $0.id == id }) { _chat.items[index].text = (_chat.items[index].text ?? "") + text }
        else { _chat.items.append(RemoteChatItem(id: id, kind: "assistant", date: Date(), text: text)) }
        _chat.running = true
        let inline = _legacyEvents ? nil : _chat.items.first { $0.id == id }
        lock.unlock()
        publish(RemoteEvent.chatItem, id: id, item: inline)
    }

    /// Ends the running turn.
    func finishTurn() {
        lock.lock(); _chat.running = false; _chat.state = "done"; lock.unlock()
        publish(RemoteEvent.chatState)
    }

    func count(_ line: String) -> Int { requests.filter { $0.line == line }.count }

    // MARK: Lifecycle

    func start() throws {
        var parameters = NWParameters.tcp
        if let tlsIdentity {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, sec_identity_create(tlsIdentity)!)
            parameters = NWParameters(tls: options)
        }
        // A restart after `stop()` takes the same port again, so a paired phone finds the Mac where it was.
        let listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 20) == .success, let port = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        self.port = port
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        dropSockets()
    }

    // MARK: Events

    /// Sends an event to every open socket and keeps it for replay.
    @discardableResult
    func publish(_ kind: String, id: String? = nil, item: RemoteChatItem? = nil, agentId: String? = nil) -> Int {
        lock.lock()
        _seq += 1
        let event = RemoteEvent(seq: _seq, kind: kind, at: Date(), id: id, item: item, agentId: agentId)
        buffer.append(event)
        let open = sockets
        lock.unlock()
        for socket in open { sendText(event, on: socket) }
        return event.seq
    }

    func dropSockets() {
        lock.lock()
        let open = sockets
        sockets = []
        lock.unlock()
        for socket in open { socket.cancel() }
    }

    // MARK: HTTP

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, pending: Data())
    }

    private func read(_ connection: NWConnection, pending: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = pending
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.handle(request, on: connection)
            } else if error == nil, !done {
                self.read(connection, pending: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private static func parse(_ data: Data) -> Recorded? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = head[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap(Int.init) ?? 0
        let body = data[split.upperBound...]
        guard body.count >= length else { return nil }
        let target = String(start[1])
        let parts = target.split(separator: "?", maxSplits: 1).map(String.init)
        return Recorded(method: String(start[0]), path: parts[0], query: parts.count > 1 ? parts[1] : "", headers: headers, body: Data(body.prefix(length)))
    }

    fileprivate func respond(_ connection: NWConnection, _ status: Int, _ body: Data) {
        let reason = [200: "OK", 201: "Created", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict",
                      413: "Content Too Large", 500: "Internal Server Error"][status] ?? "OK"
        var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        connection.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    fileprivate func respond(_ connection: NWConnection, _ status: Int, _ body: Data, contentType: String, headers: [String: String] = [:]) {
        let extra = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        var out = Data("HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\n\(extra)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        connection.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    fileprivate func respond<T: Encodable>(_ connection: NWConnection, _ status: Int, _ value: T) {
        respond(connection, status, (try? encoder.encode(value)) ?? Data("{}".utf8))
    }

    fileprivate func fail(_ connection: NWConnection, _ status: Int, _ code: String, _ message: String) {
        respond(connection, status, APIErrorBody(error: .init(code: code, message: message)))
    }

    private func handle(_ request: Recorded, on connection: NWConnection) {
        lock.lock()
        _requests.append(request)
        let valid = _tokenValid
        lock.unlock()

        let open = request.path == APIPath.pair || request.path.hasPrefix("/v1/pair/")
        if !open, !(valid && request.headers["authorization"] == "Bearer \(token)") {
            return fail(connection, 401, "unauthorized", "unauthorized")
        }
        if let status = brokenRoutes[request.path] {
            return status == 200 ? respond(connection, 200, Data(#"{"unexpected":true}"#.utf8)) : fail(connection, status, "failed", "the Mac could not answer")
        }
        let parts = request.path.split(separator: "/").map(String.init)
        if request.method == "GET", request.path == APIPath.agentRecords { return routeAgentRecords(request, connection) }
        if routeResources(request, parts, connection) || routeChat(request, parts, connection) || routePhaseFour(request, parts, connection) { return }
        switch (request.method, parts.count) {
        case ("POST", 2) where request.path == APIPath.pair: pair(request, connection)
        case ("GET", 3) where parts[1] == "pair": poll(parts[2], request, connection)
        case ("GET", 3) where request.path == APIPath.deviceMe: respond(connection, 200, RemoteDevice(id: deviceID, name: "Test phone"))
        case ("DELETE", 3) where request.path == APIPath.deviceMe:
            lock.lock(); _tokenValid = false; lock.unlock()
            respond(connection, 200, Data(#"{"revoked":true}"#.utf8))
        case ("GET", 2) where parts[1] == "events": upgrade(request, connection)
        case ("POST", 2) where parts[1] == "suggestions": addSuggestion(request, connection)
        case ("PUT", 4) where request.path == APIPath.deviceAgent: registerPhoneAgent(request, connection)
        case ("GET", 2) where parts[1] == "suggestions": respond(connection, 200, SuggestionListResponse(suggestions: suggestions))
        case ("POST", 3) where parts[1] == "suggestions" && parts[2] == "manual": saveSuggestion(nil, request, connection)
        case ("POST", 4) where parts[1] == "suggestions" && parts[3] == "edit": saveSuggestion(parts[2], request, connection)
        case ("POST", 4) where parts[1] == "suggestions" && parts[3] == "accept": accept(parts[2], connection)
        case ("POST", 4) where parts[1] == "suggestions" && parts[3] == "reject": reject(parts[2], connection)
        default: fail(connection, 404, "not_found", "not found")
        }
    }

    // MARK: Phase 2 routes

    /// Answers the pet, bubble, agent, alert, today and asset routes. Returns false for any other request.
    private func routeResources(_ request: Recorded, _ parts: [String], _ connection: NWConnection) -> Bool {
        guard parts.count >= 2, parts[0] == "v1" else { return false }
        let get = request.method == "GET", post = request.method == "POST"
        switch (parts[1], parts.count) {
        case ("sync", 3) where post && parts[2] == "changes": syncChanges(request, connection)
        case ("sync", 3) where post && parts[2] == "push": syncPush(request, connection)
        case ("pet", 2) where get: respond(connection, 200, pet)
        case ("pet", 4) where post && parts[2] == "tricks": respond(connection, 200, Data("{}".utf8))
        case ("bubbles", 2) where get: respond(connection, 200, BubbleListResponse(bubbles: bubbles))
        case ("bubbles", 5) where post && parts[3] == "actions":
            lock.lock()
            let found = _bubbles.first { $0.id == parts[2] }
            let known = found.map { !$0.macOnly && $0.actions.contains { $0.id == parts[4] } } ?? false
            if known { _bubbles.removeAll { $0.id == parts[2] } }
            lock.unlock()
            guard known else { fail(connection, 404, "not_found", "no such action"); return true }
            respond(connection, 200, Data("{}".utf8))
            publish(RemoteEvent.bubbleDismissed, id: parts[2])
        case ("agents", 2) where get: respond(connection, 200, AgentListResponse(agents: agents))
        case ("agents", 3) where get:
            guard let agent = agents.first(where: { $0.id == parts[2] }) else { fail(connection, 404, "not_found", "no session"); return true }
            respond(connection, 200, agent)
        case ("agents", 4) where post && parts[3] == "acknowledge":
            lock.lock()
            let known = _agents.contains { $0.id == parts[2] }
            _agents.removeAll { $0.id == parts[2] }
            lock.unlock()
            guard known else { fail(connection, 404, "not_found", "no session"); return true }
            respond(connection, 200, Data("{}".utf8))
            publish(RemoteEvent.agentsChanged)
        case ("agents", 4) where post && parts[3] == "ask": respond(connection, 200, Data(#"{"outcome":"sent"}"#.utf8))
        case ("dashboards", 2) where get: respond(connection, 200, DashboardListResponse(dashboards: dashboardList))
        case ("dashboards", 4) where get && parts[3] == "view":
            guard let view = dashboardViews[parts[2]] else { fail(connection, 404, "not_found", "no dashboard"); return true }
            respond(connection, 200, view)
        case ("dashboards", 4) where post && parts[3] == "click":
            lock.lock(); let hook = _onDashboardClick; lock.unlock()
            hook?(parts[2])
            respond(connection, 200, RemoteDashboardClick())
        case ("dashboards", 3) where request.method == "PATCH":
            let body = request.json
            lock.lock(); let known = _dashboardList.first { $0.id == parts[2] }; lock.unlock()
            var row = known ?? RemoteDashboard(id: parts[2], title: "Work", icon: "chart.bar")
            if let title = body["title"] as? String { row.title = title }
            if let icon = body["icon"] as? String { row.icon = icon }
            if let color = body["color"] as? String { row.color = color }
            respond(connection, 200, row)
        case ("dashboards", 4) where post && parts[3] == "back": respond(connection, 200, RemoteDashboardClick())
        case ("dashboards", 4) where post && parts[3] == "answer": respond(connection, 200, Data(#"{"accepted":true}"#.utf8))
        case ("dashboards", 4) where post && (parts[3] == "approve" || parts[3] == "deny"):
            respond(connection, 200, RemoteDashboard(id: parts[2], title: "Work", icon: "chart.bar"))
        case ("alerts", 2) where get: respond(connection, 200, AlertListResponse(alerts: alerts))
        case ("alerts", 3) where post && parts[2] == "dismiss-all":
            lock.lock(); _alerts = []; lock.unlock()
            respond(connection, 200, Data("{}".utf8))
            publish(RemoteEvent.alertsChanged)
        case ("alerts", 4) where post && parts[3] == "dismiss":
            lock.lock()
            let known = _alerts.contains { $0.id == parts[2] }
            _alerts.removeAll { $0.id == parts[2] }
            lock.unlock()
            guard known else { fail(connection, 404, "not_found", "no alert"); return true }
            respond(connection, 200, Data("{}".utf8))
            publish(RemoteEvent.alertsChanged)
        case ("alerts", 4) where post && parts[3] == "ask": respond(connection, 200, Data(#"{"outcome":"sent"}"#.utf8))
        case ("today", 2) where get:
            let kind = request.query.split(separator: "&").compactMap { $0.hasPrefix("kind=") ? String($0.dropFirst(5)) : nil }.first ?? "brief"
            lock.lock(); let today = _today[kind]; lock.unlock()
            guard let today else { fail(connection, 400, "invalid", "kind must be brief or recap"); return true }
            respond(connection, 200, today)
        case ("assets", 3) where get && parts[2] == "manifest":
            lock.lock(); let assets = _assets; lock.unlock()
            respond(connection, 200, AssetManifestResponse(assets: assets))
        case ("assets", 3) where get:
            lock.lock(); let data = _assetData[parts[2]]; lock.unlock()
            guard let data else { fail(connection, 404, "not_found", "no asset"); return true }
            respond(connection, 200, data)
        default: return false
        }
        return true
    }

    private func pair(_ request: Recorded, _ connection: NWConnection) {
        guard request.json["code"] as? String == code else { return fail(connection, 401, "unauthorized", "unauthorized") }
        respond(connection, 202, PairAccepted(pairingID: "pairing-1", secret: "pairing-secret", expiresIn: 300))
    }

    private func poll(_ id: String, _ request: Recorded, _ connection: NWConnection) {
        guard request.headers["x-pairing-secret"] == "pairing-secret" else { return fail(connection, 401, "unauthorized", "unauthorized") }
        lock.lock()
        polls += 1
        let waiting = polls <= _pendingPolls
        let result = _outcome
        lock.unlock()
        if waiting { return respond(connection, 200, PairPoll(status: .pending)) }
        switch result {
        case .allow: respond(connection, 200, PairPoll(status: .allowed, token: token, deviceID: deviceID, nodeID: macNodeID, name: macName))
        case .deny: respond(connection, 200, PairPoll(status: .denied))
        case .expire: respond(connection, 200, PairPoll(status: .expired))
        }
    }

    // MARK: Inbox routes

    /// What the phone's agent sent with `POST /v1/suggestions`, by the stable id it made. A second send of an id adds nothing.
    var addedByPhone: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _addedByPhone }
    /// What `PUT /v1/devices/me/agent` last received.
    var phoneAgentRegistrations: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _phoneAgentRegistrations }
    /// The answer to `POST /v1/suggestions`: 200 by default. Set a status to make the Mac refuse the item.
    var addRefusal: (status: Int, message: String)? { get { lock.lock(); defer { lock.unlock() }; return _addRefusal } set { lock.lock(); _addRefusal = newValue; lock.unlock() } }

    private func syncChanges(_ request: Recorded, _ connection: NWConnection) {
        let body = request.json
        let vector = (body["vector"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.int64Value } ?? [:]
        let stream = (body["stream"] as? String).flatMap(SyncStream.init(rawValue:)) ?? .records
        syncLog.setSessions(agents)
        syncLog.setAlerts(alerts)
        syncLog.setInbox(suggestions)
        lock.lock(); let today = Array(_today.values); lock.unlock()
        syncLog.setToday(today)
        lock.lock()
        let petState = (pet: _pet, bubbles: _bubbles, sprite: _assets.first { $0.id == "pet.sprite" }?.sha256, background: _assets.first { $0.id == "chat.background" }?.sha256)
        lock.unlock()
        syncLog.setPetState(petState.pet, bubbles: petState.bubbles, spriteHash: petState.sprite, backgroundHash: petState.background)
        respond(connection, 200, syncLog.page(since: vector, limit: body["limit"] as? Int, stream: stream))
    }

    private func syncPush(_ request: Recorded, _ connection: NWConnection) {
        guard let push = try? WireJSON.makeDecoder().decode(SyncPush.self, from: request.body) else { return fail(connection, 400, "invalid", "not a push") }
        guard let result = syncLog.push(push) else { return fail(connection, 409, "conflict", "the batch would leave a gap") }
        // The Mac closes an alert the phone dismissed when it applies the delete.
        let dismissed = Set(push.changes.filter { $0.recordType == "alert" && $0.op == .delete }.compactMap { $0.recordID.split(separator: "/", maxSplits: 1).last.map(String.init) })
        if !dismissed.isEmpty { lock.lock(); _alerts.removeAll { dismissed.contains($0.id) }; lock.unlock() }
        respond(connection, 200, result)
    }

    private func addSuggestion(_ request: Recorded, _ connection: NWConnection) {
        lock.lock()
        if let refusal = _addRefusal { lock.unlock(); return fail(connection, refusal.status, "invalid", refusal.message) }
        let body = request.json
        let id = body["id"] as? String ?? ""
        let isNew = !_addedByPhone.contains { $0["id"] as? String == id }
        if isNew {
            _addedByPhone.append(body)
            _suggestions.append(RemoteSuggestion(id: "item-\(id)", title: body["title"] as? String ?? "", origin: "automation", originDetail: "agent agent (agent:agent)",
                                                 due: body["due"] as? String, notes: body["notes"] as? String ?? ""))
        }
        lock.unlock()
        respond(connection, 200, Data(#"{"added":\#(isNew),"id":"item-\#(id)"}"#.utf8))
        if isNew { publish(RemoteEvent.suggestionsChanged) }
    }

    private func registerPhoneAgent(_ request: Recorded, _ connection: NWConnection) {
        lock.lock(); _phoneAgentRegistrations.append(request.json); lock.unlock()
        let body = request.json
        respond(connection, 200, RemoteAgentRecord(id: "agent_phone", number: 2, name: body["name"] as? String ?? "", agentCli: body["provider"] as? String ?? "",
                                                   model: body["model"] as? String, deviceID: deviceID))
    }

    /// What the phone's form sent to `POST /v1/suggestions/manual` (an add) or `POST /v1/suggestions/:id/edit`, as the Mac answers it: the
    /// item with the form's title, description, due date (blank clears it) and labels.
    private func saveSuggestion(_ id: String?, _ request: Recorded, _ connection: NWConnection) {
        let body = request.json
        let title = body["title"] as? String
        // An add needs a title. An edit may leave any key out and keeps what the item has.
        if id == nil || title != nil, title?.trimmingCharacters(in: .whitespaces).isEmpty ?? true { return fail(connection, 400, "invalid", "title is empty") }
        lock.lock()
        var item: RemoteSuggestion
        if let id {
            guard let index = _suggestions.firstIndex(where: { $0.id == id }) else {
                lock.unlock(); return fail(connection, 404, "not_found", "no inbox item \"\(id)\"")
            }
            item = _suggestions[index]
            if let title { item.title = title }
            if let notes = body["notes"] as? String { item.notes = notes }
            if let due = body["due"] as? String { item.due = due.isEmpty ? nil : due }
            if let labels = body["labels"] as? [String] { item.labels = labels }
            _suggestions[index] = item
        } else if let clientID = body["id"] as? String, let existing = _suggestions.first(where: { $0.id == clientID }) {
            item = existing
        } else {
            let due = (body["due"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            item = RemoteSuggestion(id: body["id"] as? String ?? "item-\(UUID().uuidString.lowercased())", title: title ?? "", origin: "user", due: due,
                                    notes: body["notes"] as? String ?? "", labels: body["labels"] as? [String] ?? [])
            _suggestions.append(item)
        }
        lock.unlock()
        respond(connection, 200, item)
        publish(RemoteEvent.suggestionsChanged)
    }

    private func accept(_ id: String, _ connection: NWConnection) {
        lock.lock()
        guard let index = _suggestions.firstIndex(where: { $0.id == id }) else {
            lock.unlock(); return fail(connection, 404, "not_found", "no suggestion \(id)")
        }
        _suggestions.remove(at: index)
        lock.unlock()
        respond(connection, 200, Data(#"{"done":"\#(id)"}"#.utf8))
        publish(RemoteEvent.suggestionsChanged)
    }

    private func reject(_ id: String, _ connection: NWConnection) {
        lock.lock()
        guard let index = _suggestions.firstIndex(where: { $0.id == id }) else {
            lock.unlock(); return fail(connection, 404, "not_found", "no suggestion \(id)")
        }
        _suggestions.remove(at: index)
        lock.unlock()
        respond(connection, 200, Data(#"{"rejected":"\#(id)"}"#.utf8))
        publish(RemoteEvent.suggestionsChanged)
    }

    // MARK: WebSocket

    private func upgrade(_ request: Recorded, _ connection: NWConnection) {
        guard let key = request.headers["sec-websocket-key"] else { return fail(connection, 426, "upgrade_required", "this route is a WebSocket") }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        let since = request.query.split(separator: "&").compactMap { pair -> Int? in
            let kv = pair.split(separator: "=")
            return kv.count == 2 && kv[0] == "since" ? Int(kv[1]) : nil
        }.first
        let sinceEpoch = request.query.split(separator: "&").compactMap { pair -> String? in
            let kv = pair.split(separator: "=")
            return kv.count == 2 && kv[0] == "epoch" ? String(kv[1]) : nil
        }.first
        lock.lock()
        _socketURLs.append(request.query.isEmpty ? request.path : "\(request.path)?\(request.query)")
        var gap = _gapOnNextConnect
        _gapOnNextConnect = false
        let resume = _resumeSupported
        if resume, let since, since < _bufferFloor || since > _seq || sinceEpoch.map({ $0 != _epoch }) == true { gap = true }
        let hello = RemoteEvent(seq: _seq, kind: RemoteEvent.hello)
        let helloRaw = #"{"kind":"hello","seq":\#(_seq),"epoch":"\#(_epoch)","capabilities":["events.resume"]}"#
        let replay = since.map { floor in buffer.filter { $0.seq > floor } } ?? []
        let seqNow = _seq
        let delay = _replayDelay
        lock.unlock()
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            if resume { self.sendPayload(Data(helloRaw.utf8), on: connection) } else { self.sendText(hello, on: connection) }
            let rest = {
                if gap { self.sendText(RemoteEvent(seq: self.currentSeq, kind: RemoteEvent.resync), on: connection) } else {
                    for event in replay { self.sendText(event, on: connection) }
                    if resume, since != nil { self.sendPayload(Data(#"{"kind":"resumed","seq":\#(seqNow),"replayed":\#(replay.count)}"#.utf8), on: connection) }
                }
            }
            if delay > 0 { self.queue.asyncAfter(deadline: .now() + delay, execute: rest) } else { rest() }
            self.lock.lock(); self.sockets.append(connection); self.lock.unlock()
            self.drain(connection)
        })
    }

    var currentSeq: Int { lock.lock(); defer { lock.unlock() }; return _seq }

    /// Reads and drops client frames so a close from the phone ends the socket.
    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self else { return }
            if data == nil || done || error != nil {
                self.lock.lock(); self.sockets.removeAll { $0 === connection }; self.lock.unlock()
                connection.cancel()
                return
            }
            self.drain(connection)
        }
    }

    private func sendText(_ event: RemoteEvent, on connection: NWConnection) {
        sendPayload((try? encoder.encode(event)) ?? Data(), on: connection)
    }

    private func sendPayload(_ payload: Data, on connection: NWConnection) {
        var frame = Data([0x81])
        if payload.count < 126 { frame.append(UInt8(payload.count)) } else {
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }
}

// MARK: Phase 3 chat routes

extension MockIronPetServer {
    static let sampleChat = RemoteChatSnapshot(
        threadID: "th-now", title: "Fix the login test", state: "idle", folderLabel: "demo-app",
        items: [RemoteChatItem(id: "m-1", kind: "user", date: Date(timeIntervalSince1970: 1_700_000_000), text: "Why does the login test fail?"),
                RemoteChatItem(id: "m-2", kind: "assistant", date: Date(timeIntervalSince1970: 1_700_000_010), text: "The **fixture** is stale.")])

    static let sampleThreads = [RemoteChatThread(id: "th-1", title: "Old chat", folderLabel: "demo-app"),
                                RemoteChatThread(id: "th-2", title: "Another chat", folderLabel: "api", updated: Date(timeIntervalSince1970: 1_700_000_500))]

    /// The chat as the Mac pages it: the `limit` messages before `before`, with `has_more`. Without `limit` the whole thread, as an old Mac.
    fileprivate static func queryValues(_ query: String) -> [String: String] {
        Dictionary(query.split(separator: "&").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return (parts[0], parts[1].removingPercentEncoding ?? parts[1])
        }, uniquingKeysWith: { a, _ in a })
    }

    fileprivate static func page(of chat: RemoteChatSnapshot, query: String) -> RemoteChatSnapshot {
        let pairs = query.split(separator: "&").map { $0.split(separator: "=", maxSplits: 1).map(String.init) }
        func value(_ key: String) -> String? { pairs.first { $0.first == key }.flatMap { $0.count > 1 ? $0[1] : nil } }
        guard let limit = value("limit").flatMap(Int.init) else { return chat }
        let end = value("before").map { before in chat.items.firstIndex { $0.id == before } ?? 0 } ?? chat.items.count
        var page = chat
        page.items = Array(chat.items[max(0, end - limit)..<end])
        page.hasMore = end - limit > 0
        return page
    }

    /// Answers the chat and upload routes. Returns false for any other request.
    fileprivate func routeChat(_ request: Recorded, _ parts: [String], _ connection: NWConnection) -> Bool {
        guard parts.count >= 2, parts[0] == "v1" else { return false }
        let get = request.method == "GET", post = request.method == "POST"
        if parts[1] == "uploads", post, parts.count == 2 {
            if uploadFails { fail(connection, 500, "failed", "the upload failed"); return true }
            let id = "up-\(UUID().uuidString.prefix(6))"
            let name = (request.headers["x-file-name"] ?? "file").removingPercentEncoding ?? "file"
            let stored = "\(id.suffix(6))-\(name)"
            lock.lock(); _uploads[id] = request.body; _uploadNames[id] = stored; let delay = _uploadDelay; lock.unlock()
            let answer = RemoteUpload(id: id, fileName: name, storedName: stored, bytes: request.body.count)
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay) { [self] in respond(connection, 201, answer) } } else { respond(connection, 201, answer) }
            return true
        }
        if parts.count == 3, parts[1] == "files", parts[2] == "preview", get {
            let path = Self.previewPath(request.query)
            lock.lock(); let file = _previews[path]; lock.unlock()
            if let file, file.contentType.hasPrefix("video/") {
                // A video is sent in parts, as the Mac does: `bytes=a-b` gets 206 with that part and the file's size.
                let range = request.headers["range"]?.dropFirst(6).split(separator: "-").compactMap { Int($0) } ?? []
                let start = min(range.first ?? 0, file.data.count), end = min(range.count > 1 ? range[1] : file.data.count - 1, file.data.count - 1)
                respond(connection, 206, file.data.subdata(in: start..<max(start, end + 1)), contentType: file.contentType,
                        headers: ["Content-Range": "bytes \(start)-\(end)/\(file.data.count)", "Accept-Ranges": "bytes"])
            } else if let file {
                respond(connection, 200, file.data, contentType: file.contentType, headers: file.truncated ? ["X-Ironpet-Truncated": "1"] : [:])
            } else if path.contains("/.ssh/") || path.hasSuffix("/.env") {
                fail(connection, 403, "forbidden", "the Mac does not send keys or .env files to the phone")
            } else {
                fail(connection, 404, "not_found", "there is no such file on the Mac")
            }
            return true
        }
        guard parts[1] == "chat" else { return false }
        if let agentId = Self.queryValue("agentId", in: request.query) { return routeAgentChat(agentId, request, parts, connection) }
        if get, (parts.count == 3 && parts[2] == "current") || (parts.count == 4 && parts[2] == "messages") {
            lock.lock()
            let drop = _chatReadFailures > 0
            if drop, _chatReadFailures != Int.max { _chatReadFailures -= 1 }
            lock.unlock()
            if drop { fail(connection, 503, "unavailable", "the Mac could not answer"); return true }
        }
        switch (parts.count, parts.dropFirst(2).first ?? "") {
        case (3, "find") where get:
            // Find over the whole chat, as the Mac counts it from its store. An older Mac has no such route.
            lock.lock(); let unsupported = _findUnsupported; lock.unlock()
            if unsupported { fail(connection, 404, "not_found", "not found"); return true }
            let query = Self.queryValues(request.query)
            lock.lock(); let items = query["thread"].flatMap { _threadItems[$0] } ?? _chat.items; _findReads += 1; lock.unlock()
            let matches = RemoteChatFind.matches(query: query["q"] ?? "", in: items)
            let body: [String: Any] = ["count": matches.count, "matches": matches.map { ["item_id": $0.itemID, "segment": $0.segment, "occurrence": $0.occurrence] as [String: Any] }]
            respond(connection, 200, (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8), contentType: "application/json; charset=utf-8")
        case (3, "around") where get:
            lock.lock(); let unsupported = _findUnsupported; lock.unlock()
            if unsupported { fail(connection, 404, "not_found", "not found"); return true }
            let query = Self.queryValues(request.query)
            lock.lock(); let items = query["thread"].flatMap { _threadItems[$0] } ?? _chat.items; lock.unlock()
            guard let through = items.firstIndex(where: { $0.id == query["through"] }), let before = items.firstIndex(where: { $0.id == query["before"] }),
                  through < before else { respond(connection, 200, RemoteChatAround(items: [], hasMore: false)); return true }
            let lower = max(0, through - 10)
            respond(connection, 200, RemoteChatAround(items: Array(items[lower..<before]), hasMore: lower > 0))
        case (3, "current") where get:
            // The ETag is a hash of the body, as the Mac sends it. The phone's `If-None-Match` gets 304 with no body.
            var answer = Self.page(of: chat, query: request.query)
            if let cursor = chatCursor {
                answer.epoch = cursor.epoch
                answer.seq = cursor.seq
                let query = request.query
                if query.contains("epoch=\(cursor.epoch)"), query.contains("after=") {
                    answer.items = chat.items.filter { cursor.changed.contains($0.id) }
                    answer.delta = true
                    answer.hasMore = nil
                }
            }
            let body = (try? encoder.encode(answer)) ?? Data("{}".utf8)
            let etag = "\"" + String(body.reduce(0) { ($0 &* 31) &+ Int($1) }) + "\""
            if request.headers["if-none-match"] == etag {
                respond(connection, 304, Data(), contentType: "application/json; charset=utf-8", headers: ["ETag": etag])
            } else {
                respond(connection, 200, body, contentType: "application/json; charset=utf-8", headers: ["ETag": etag])
            }
        case (4, "messages") where get:
            guard let item = chat.items.first(where: { $0.id == parts[3] }) else { fail(connection, 404, "not_found", "no message"); return true }
            lock.lock(); _messageReads += 1; _readsInFlight += 1; _maxReadsInFlight = max(_maxReadsInFlight, _readsInFlight); let delay = _messageReadDelay; lock.unlock()
            let answer = { [self] in
                lock.lock(); _readsInFlight -= 1; lock.unlock()
                respond(connection, 200, item)
            }
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: answer) } else { answer() }
        case (3, "options") where request.method == "PATCH":
            // Only `mode` is acted on: it must be one the chat advertises, as on the Mac, and then it is the mode in force.
            guard let mode = request.json["mode"] as? String else { respond(connection, 200, Data("{\"changed\":true}".utf8)); return true }
            lock.lock(); let known = _chat.options.modes.contains { $0.id == mode }; if known { _chat.options.mode = mode }; lock.unlock()
            if known { respond(connection, 200, Data("{\"changed\":true}".utf8)) } else { fail(connection, 400, "invalid", "choose one of the modes the agent offers") }
        case (5, "messages") where get && parts[4] == "file":
            lock.lock(); let image = _chatImages[parts[3]]; _chatImageHits += 1; lock.unlock()
            guard let image else { fail(connection, 404, "not_found", "the file is no longer on the Mac"); return true }
            respond(connection, 200, image)
        case (3, "threads") where get: respond(connection, 200, ChatThreadListResponse(threads: chatThreads))
        case (5, "threads") where post && parts[4] == "messages":
            // Sync step 4b: a send by session id opens the session first, so it answers 409 while a turn runs in another one.
            lock.lock()
            let id = parts[3]
            let busy = _sessionConflicts > 0 || (_chat.running && _chat.threadID != id)
            if _sessionConflicts > 0 { _sessionConflicts -= 1 }
            lock.unlock()
            if busy { fail(connection, 409, "conflict", "The agent is working. Stop it first, or wait for it to finish."); return true }
            guard let text = request.json["text"] as? String, !text.isEmpty else { fail(connection, 400, "invalid", "the message is empty"); return true }
            lock.lock()
            if _chat.threadID != id {
                _chat.threadID = id
                _chat.items = _threadItems[id] ?? []
                if let thread = _chatThreads.first(where: { $0.id == id }) { _chat.title = thread.title; _chat.folderLabel = thread.folderLabel }
            }
            let item = "m-\(_chat.items.count + 1)"
            _chat.items.append(RemoteChatItem(id: item, kind: "user", date: Date(), origin: "ios", text: text,
                                              sender: RemoteChatSender(deviceID: "phone-1", kind: "phone", name: "iPhone")))
            _chat.running = true; _chat.state = "running"
            _sessionSends.append((id, text, request.json["client_id"] as? String))
            lock.unlock()
            respond(connection, 200, RemoteSendResult(outcome: "sent", threadID: id, itemID: item))
            publish(RemoteEvent.chatItem, id: item)
        case (8, "threads") where post && parts[4] == "items" && parts[6] == "widget" && parts[7] == "click":
            lock.lock(); let answer = _chatWidgetClick; lock.unlock()
            respond(connection, 200, answer)
        case (7, "threads") where get && parts[4] == "items" && parts[6] == "file":
            lock.lock(); let image = _chatImages[parts[5]]; _chatImageHits += 1; lock.unlock()
            guard let image else { fail(connection, 404, "not_found", "the file is no longer on the Mac"); return true }
            respond(connection, 200, image)
        case (4, "threads") where get:
            lock.lock(); let items = _threadItems[parts[3]]; lock.unlock()
            guard let thread = chatThreads.first(where: { $0.id == parts[3] }), let items else { fail(connection, 404, "not_found", "no thread"); return true }
            // An older Mac ignores `limit` and `before` and sends the whole thread with no `has_more`.
            if threadsIgnoreLimit { respond(connection, 200, RemoteChatThreadDetail(thread: thread, items: items)); return true }
            var paged = RemoteChatSnapshot(threadID: thread.id, title: thread.title, state: "idle", folderLabel: thread.folderLabel, items: items)
            paged = Self.page(of: paged, query: request.query)
            respond(connection, 200, RemoteChatThreadDetail(thread: thread, items: paged.items, hasMore: paged.hasMore))
        case (4, "current") where post && parts[3] == "messages":
            if sendFails { fail(connection, 500, "failed", "the Mac could not take the message"); return true }
            guard let text = request.json["text"] as? String, !text.isEmpty || request.json["upload_ids"] != nil else { fail(connection, 400, "invalid", "the message is empty"); return true }
            lock.lock()
            let queued = _chat.running
            let id = "m-\(_chat.items.count + 1)"
            if queued { _chat.queue.append(RemoteQueued(id: "q-\(id)", text: text)) }
            else {
                _chat.items.append(RemoteChatItem(id: id, kind: "user", date: Date(), origin: "ios", text: text)); _chat.running = true; _chat.state = "running"
                // The Mac records each upload as a screenshot item under the name it stored the file as.
                for (index, upload) in ((request.json["upload_ids"] as? [String]) ?? []).enumerated() {
                    guard let stored = _uploadNames[upload] else { continue }
                    _chat.items.append(RemoteChatItem(id: "\(id)-file-\(index)", kind: "screenshot", date: Date(), origin: "ios", fileName: stored, isImage: true))
                }
            }
            let delay = _sendDelay, pushFirst = _sendPushesFirst
            lock.unlock()
            let answer = { [self] in respond(connection, 200, RemoteSendResult(outcome: queued ? "queued" : "sent")) }
            let push = { [self] in _ = publish(queued ? RemoteEvent.chatState : RemoteEvent.chatItem, id: queued ? "queue" : id) }
            if pushFirst { push() }
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay) { answer(); if !pushFirst { push() } } } else { answer(); if !pushFirst { push() } }
        case (4, "current") where post && parts[3] == "stop":
            lock.lock(); _chat.running = false; _chat.state = "idle"; lock.unlock()
            respond(connection, 200, Data(#"{"stopped":true}"#.utf8))
            publish(RemoteEvent.chatState)
        case (4, "open") where post, (3, "new") where post:
            if let conflict = openConflict { fail(connection, 409, "conflict", conflict); return true }
            if parts[2] == "open" {
                lock.lock()
                let items = _threadItems[parts[3]] ?? []
                _chat.threadID = parts[3]; _chat.items = items
                lock.unlock()
            } else {
                lock.lock(); _chat.threadID = nil; _chat.items = []; _chat.title = "New chat"; lock.unlock()
            }
            respond(connection, 200, Data("{}".utf8))
            publish(RemoteEvent.chatItem)
        case (4, "approvals") where post:
            lock.lock()
            let known = _chat.approvals.contains { $0.id == parts[3] }
            _chat.approvals.removeAll { $0.id == parts[3] }
            lock.unlock()
            guard known else { fail(connection, 404, "not_found", "that approval is no longer waiting"); return true }
            respond(connection, 200, Data(#"{"allowed":true}"#.utf8))
            publish(RemoteEvent.chatState, id: "approvals")
        case (4, "forms") where post, (5, "forms") where post:
            lock.lock()
            let known = _chat.forms.contains { $0.id == parts[3] }
            let closes = parts.count == 5
            let delay = _formDelay, failing = _formFails
            if known, closes, !failing { _chat.forms.removeAll { $0.id == parts[3] } }
            // The Mac keeps what the phone chose, so the next read carries it.
            if known, !failing, let index = _chat.forms.firstIndex(where: { $0.id == parts[3] }),
               let sent = try? JSONDecoder().decode([String: [String: RemoteFormAnswer]].self, from: request.body)["answers"] {
                _chat.forms[index].answers.merge(sent) { _, new in new }
            }
            lock.unlock()
            guard known else { fail(connection, 404, "not_found", "that question is no longer waiting"); return true }
            let answer = { [self] in
                if failing { fail(connection, 409, "conflict", "That question already closed on the Mac."); return }
                respond(connection, 200, Data("{}".utf8))
                publish(RemoteEvent.chatState, id: "forms")
            }
            if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: answer) } else { answer() }
        default: return false
        }
        return true
    }
}


// MARK: Phase 4 routes

/// What the phase 4 mock serves. Change it through the properties on the server, then `publish` the event a real Mac would send.
struct MockPhaseFour {
    var automations: [RemoteAutomation] = MockIronPetServer.sampleAutomations
    var meetings: [RemoteMeeting] = MockIronPetServer.sampleMeetings
    var summaries: [String: String] = ["2026-11-14-1400": "## Summary\nPlanned the launch.\n"]
    var transcripts: [String: String] = ["2026-11-14-1400": "# Meeting\n[14:00:00] Me: hello secret-word\n", "2026-11-15-1000": "# Meeting\n[10:00:00] Me: second\n"]
    var meetingState = RemoteMeetingState()
    /// Invented pages, like the design mockups: no real memory goes into a fixture.
    var memoryPages: [RemoteMemoryPage] = MockIronPetServer.sampleMemoryPages
    var config = RemoteConfig(pet: .init(name: "Ghost"), speech: .init(enabled: false, voice: "am_puck"), meetings: .init(enabled: true))
    var pets = [RemotePetChoice(id: "p-ghost", name: "Ghost", builtIn: true, selected: true), RemotePetChoice(id: "p-fox", name: "Fox", builtIn: false)]
    /// The screen scope. False answers every screen route with 403, like a Mac that has not granted it.
    var screenAllowed = true
    var screenStatus = RemoteScreenStatus(running: true, captureCount: 42, lastCapture: Date(timeIntervalSince1970: 1_700_000_000))
    var screenWindows: [RemoteScreenWindow] = MockIronPetServer.sampleScreenWindows
    var screenHits: [RemoteScreenHit] = MockIronPetServer.sampleScreenHits
    var usage = RemoteUsage(days: 7, rows: [.init(feature: "chat", model: "claude", requests: 12, totalTokens: 3400, cost: 0.42)], todayCost: 0.1, rangeCost: 0.42, hasCost: true)
}

extension MockIronPetServer {
    static let sampleAutomations: [RemoteAutomation] = [
        RemoteAutomation(id: "water", name: "Drink water", trigger: "every 45 minutes", triggerType: "interval", action: "bubble",
                         nextRun: Date(timeIntervalSince1970: 1_800_000_000), lastRun: RemoteAutomationRun(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "shown")),
        RemoteAutomation(id: "ci-watch", name: "CI watcher", enabled: true, trigger: "polls every 5 minutes", triggerType: "poll", action: "shell",
                         createdBy: "agent:ghost", approval: "pending", approvalDetail: "gh run list --limit 3"),
    ]

    static let sampleMeetings: [RemoteMeeting] = [
        RemoteMeeting(id: "2026-11-15-1000", date: Date(timeIntervalSince1970: 1_700_100_000), preview: "second", hasTranscript: true),
        RemoteMeeting(id: "2026-11-14-1400", date: Date(timeIntervalSince1970: 1_700_000_000), preview: "Planned the launch.", hasSummary: true, hasTranscript: true, hasAudio: true),
    ]

    static let sampleScreenWindows: [RemoteScreenWindow] = [
        RemoteScreenWindow(app: "Slack", window: "Ana (DM) - Acme", container: "Ana",
                           changes: ["2026-11-21T09:58+01:00 message | Can you review PR 4649? | c12 #a1b", "2026-11-21T10:02+01:00 message | Sure, after lunch | c13 #a1c"]),
        RemoteScreenWindow(app: "Safari", window: "Release notes", changes: ["2026-11-21T09:30+01:00 page | Release notes | c9"], url: "https://example.com/notes", more: 3),
    ]

    static let sampleScreenHits: [RemoteScreenHit] = [
        RemoteScreenHit(id: 12, time: Date(timeIntervalSince1970: 1_700_000_000), app: "Slack", bundleID: "com.tinyspeck.slackmacgap", window: "Ana (DM) - Acme",
                        snippet: "ship the release with key [redacted:openai-key] before standup"),
    ]

    var screenAllowed: Bool { get { lock.lock(); defer { lock.unlock() }; return _p4.screenAllowed } set { lock.lock(); _p4.screenAllowed = newValue; lock.unlock() } }
    var screenStatus: RemoteScreenStatus { get { lock.lock(); defer { lock.unlock() }; return _p4.screenStatus } set { lock.lock(); _p4.screenStatus = newValue; lock.unlock() } }
    var screenWindows: [RemoteScreenWindow] { get { lock.lock(); defer { lock.unlock() }; return _p4.screenWindows } set { lock.lock(); _p4.screenWindows = newValue; lock.unlock() } }

    var memoryPages: [RemoteMemoryPage] { get { lock.lock(); defer { lock.unlock() }; return _p4.memoryPages } set { lock.lock(); _p4.memoryPages = newValue; lock.unlock() } }

    static let sampleMemoryPages: [RemoteMemoryPage] = {
        let day = Date(timeIntervalSince1970: 1_795_000_000)
        func link(_ id: String, _ name: String, _ type: String, _ label: String, _ mentions: Int) -> RemoteMemoryLink {
            RemoteMemoryLink(id: id, name: name, type: type, typeLabel: label, mentions: mentions, lastSeen: day)
        }
        return [
            RemoteMemoryPage(id: "page_4e91b0", type: "project", typeLabel: "Project", title: "Lighthouse", aliases: ["lighthouse", "LH"],
                             identifiers: ["git.northwind.example/lighthouse"],
                             facts: [RemoteMemoryFact(id: "claim_a1", text: "Database migrations are one-way.", date: "2026-11-20", pinned: true, sources: ["chat:abc"]),
                                     RemoteMemoryFact(id: "claim_a2", text: "The CI size limit for the app bundle is 64 MB.", date: "2026-11-21", pinned: false, sources: ["screen"])],
                             earlier: [RemoteMemoryFact(id: "claim_a0", text: "The CI size limit for the app bundle is 60 MB.", date: "2026-11-10", pinned: false, sources: ["tasks"], replaced: day)],
                             linkGroups: [RemoteMemoryLinkGroup(title: "Worked on by", links: [link("page_9594cc", "Maya Chen", "person", "Person", 24)]),
                                          RemoteMemoryLinkGroup(title: "Uses", links: [link("page_7c11d2", "Linear", "tool", "Tool", 9)])],
                             updated: day, firstSeen: day),
            RemoteMemoryPage(id: "page_9594cc", type: "person", typeLabel: "Person", title: "Maya Chen", aliases: ["Maya"],
                             facts: [RemoteMemoryFact(id: "claim_b1", text: "Owns the Lighthouse repository and reviews every release build.", date: "2026-11-25", pinned: false, sources: ["tasks"])],
                             linkGroups: [RemoteMemoryLinkGroup(title: "Works on", links: [link("page_4e91b0", "Lighthouse", "project", "Project", 24)])],
                             updated: day, firstSeen: day),
            RemoteMemoryPage(id: "page_7c11d2", type: "tool", typeLabel: "Tool", title: "Linear",
                             facts: [RemoteMemoryFact(id: "claim_c1", text: "The Lighthouse team tracks bugs in the LH project.", date: "2026-11-24", pinned: false, sources: ["chat:def"])],
                             updated: day, firstSeen: day),
        ]
    }()

    var automations: [RemoteAutomation] { get { lock.lock(); defer { lock.unlock() }; return _p4.automations } set { lock.lock(); _p4.automations = newValue; lock.unlock() } }
    var meetings: [RemoteMeeting] { get { lock.lock(); defer { lock.unlock() }; return _p4.meetings } set { lock.lock(); _p4.meetings = newValue; lock.unlock() } }
    var meetingState: RemoteMeetingState { get { lock.lock(); defer { lock.unlock() }; return _p4.meetingState } set { lock.lock(); _p4.meetingState = newValue; lock.unlock() } }
    var config: RemoteConfig { get { lock.lock(); defer { lock.unlock() }; return _p4.config } set { lock.lock(); _p4.config = newValue; lock.unlock() } }

    fileprivate func routePhaseFour(_ request: Recorded, _ parts: [String], _ connection: NWConnection) -> Bool {
        guard parts.count >= 2, parts[0] == "v1" else { return false }
        switch parts[1] {
        case "automations": routeAutomations(request, parts, connection)
        case "meetings": routeMeetings(request, parts, connection)
        case "memory": routeMemory(request, parts, connection)
        case "settings": routeSettings(request, parts, connection)
        case "screen": routeScreen(request, parts, connection)
        case "usage": lock.lock(); let usage = _p4.usage; lock.unlock(); respond(connection, 200, usage)
        default: return false
        }
        return true
    }

    private func routeAutomations(_ request: Recorded, _ parts: [String], _ connection: NWConnection) {
        let method = request.method
        if parts.count == 2 {
            if method == "GET" { lock.lock(); let list = _p4.automations; lock.unlock(); return respond(connection, 200, AutomationListResponse(automations: list)) }
            if method == "POST" {
                let json = request.json
                let name = json["name"] as? String ?? ""
                guard !name.isEmpty else { return fail(connection, 400, "invalid", "name is required") }
                let action = (json["action"] as? [String: Any])?["type"] as? String ?? "bubble"
                var item = RemoteAutomation(id: name.lowercased().replacingOccurrences(of: " ", with: "-"), name: name, action: action, createdBy: "remote:\(deviceID)")
                if action != "bubble" { item.approval = "pending" }
                lock.lock(); _p4.automations.append(item); lock.unlock()
                respond(connection, 201, item)
                publish(RemoteEvent.automationsChanged, id: item.id)
                if item.approval != nil { publish(RemoteEvent.automationNeedsApproval, id: item.id) }
                return
            }
        }
        if parts.count == 3, parts[2] == "request", method == "POST" { return respond(connection, 200, Data(#"{"outcome":"sent"}"#.utf8)) }
        guard parts.count >= 3 else { return fail(connection, 404, "not_found", "not found") }
        let id = parts[2]
        lock.lock()
        let index = _p4.automations.firstIndex { $0.id == id }
        lock.unlock()
        guard let index else { return fail(connection, 404, "not_found", "no automation with id \"\(id)\"") }
        if parts.count == 3 {
            switch method {
            case "GET": lock.lock(); var item = _p4.automations[index]; lock.unlock(); item.definition = "{\n  \"name\" : \"\(item.name)\"\n}"; respond(connection, 200, item)
            case "DELETE":
                lock.lock(); _p4.automations.remove(at: index); lock.unlock()
                respond(connection, 200, Data(#"{"deleted":"\#(id)"}"#.utf8))
                publish(RemoteEvent.automationsChanged, id: id)
            case "PATCH":
                lock.lock()
                if let name = request.json["name"] as? String { _p4.automations[index].name = name }
                let item = _p4.automations[index]
                lock.unlock()
                respond(connection, 200, item)
                publish(RemoteEvent.automationsChanged, id: id)
            default: fail(connection, 404, "not_found", "not found")
            }
            return
        }
        switch (method, parts[3]) {
        case ("GET", "history"): respond(connection, 200, AutomationHistoryResponse(history: [RemoteAutomationRun(date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", output: "shown")]))
        case ("GET", "log"):
            respond(connection, 200, AutomationLogResponse(log: [RemoteAutomationLogEntry(id: 1, automation: id, date: Date(timeIntervalSince1970: 1_700_000_000), outcome: "ok", summary: "shown")]))
        case ("POST", "pause"), ("POST", "resume"):
            lock.lock(); _p4.automations[index].enabled = parts[3] == "resume"; let item = _p4.automations[index]; lock.unlock()
            respond(connection, 200, item)
            publish(RemoteEvent.automationsChanged, id: id)
        case ("POST", "run-now"):
            lock.lock(); let waiting = _p4.automations[index].approval != nil; lock.unlock()
            respond(connection, 200, RemoteAutomationRunResult(id: id, status: waiting ? "waiting for approval" : "started"))
        default: fail(connection, 404, "not_found", "not found")
        }
    }

    private func routeMeetings(_ request: Recorded, _ parts: [String], _ connection: NWConnection) {
        let method = request.method
        if parts.count == 2, method == "GET" { lock.lock(); let list = _p4.meetings; lock.unlock(); return respond(connection, 200, MeetingListResponse(meetings: list)) }
        if parts.count == 3, method == "GET", parts[2] == "state" { lock.lock(); let state = _p4.meetingState; lock.unlock(); return respond(connection, 200, state) }
        if parts.count == 3, method == "POST", parts[2] == "stop" {
            lock.lock()
            let recording = _p4.meetingState.isRecording
            if recording { _p4.meetingState.phase = "summarizing" }
            lock.unlock()
            guard recording else { return fail(connection, 409, "conflict", "no meeting is being recorded") }
            respond(connection, 200, Data(#"{"stopped":true}"#.utf8))
            publish(RemoteEvent.meetingsChanged)
            return
        }
        guard parts.count >= 3 else { return fail(connection, 404, "not_found", "not found") }
        let id = parts[2]
        lock.lock(); let known = _p4.meetings.contains { $0.id == id }; lock.unlock()
        guard known else { return fail(connection, 404, "not_found", "no meeting with id \"\(id)\"") }
        if parts.count == 3, method == "DELETE" {
            lock.lock(); _p4.meetings.removeAll { $0.id == id }; lock.unlock()
            respond(connection, 200, Data(#"{"deleted":"\#(id)"}"#.utf8))
            publish(RemoteEvent.meetingsChanged)
            return
        }
        switch (method, parts.count == 4 ? parts[3] : "") {
        case ("GET", "summary"), ("GET", "transcript"):
            lock.lock(); let text = parts[3] == "summary" ? _p4.summaries[id] : _p4.transcripts[id]; lock.unlock()
            guard let text else { return fail(connection, 404, "not_found", "this meeting has no \(parts[3]) yet") }
            respond(connection, 200, RemoteMeetingText(id: id, text: text))
        case ("POST", "regenerate"): respond(connection, 202, Data(#"{"started":"\#(id)"}"#.utf8))
        case ("POST", "ask"): respond(connection, 200, Data(#"{"asked":"\#(id)"}"#.utf8))
        default: fail(connection, 404, "not_found", "not found")
        }
    }

    /// The Memory routes over `memoryPages`: filter and search by name or fact, a page, pin, and forget.
    private func routeMemory(_ request: Recorded, _ parts: [String], _ connection: NWConnection) {
        let method = request.method
        func query(_ name: String) -> String? {
            request.query.split(separator: "&").compactMap { pair -> String? in
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2, kv[0] == name else { return nil }
                return kv[1].removingPercentEncoding
            }.first
        }
        lock.lock(); let pages = _p4.memoryPages; lock.unlock()
        if parts.count == 2, method == "GET" {
            let types = ["people": "person", "projects": "project", "organizations": "org", "topics": "topic", "tools": "tool"]
            let filter = query("filter") ?? "all", needle = (query("q") ?? "").lowercased()
            let inFilter = pages.filter { filter == "all" || $0.type == types[filter] }
            let rows = inFilter.filter { needle.isEmpty || $0.title.lowercased().contains(needle) || $0.facts.contains { $0.text.lowercased().contains(needle) } }.map {
                RemoteMemoryRow(id: $0.id, type: $0.type, typeLabel: $0.typeLabel, name: $0.title, summary: ($0.facts.first { $0.pinned } ?? $0.facts.first)?.text ?? "",
                                factCount: $0.facts.count, updated: $0.updated)
            }
            let label = needle.isEmpty ? "\(inFilter.count) pages" : "\(rows.count) of \(inFilter.count) \(filter == "all" ? "pages" : filter)"
            return respond(connection, 200, RemoteMemoryList(pages: rows, total: inFilter.count, countLabel: label))
        }
        if method == "POST", parts.count == 3, parts[2] == "facts" {
            let body = request.json
            guard let page = body["page"] as? String, let text = body["text"] as? String, !text.isEmpty else { return fail(connection, 400, "invalid", "page and text are required") }
            guard let at = pages.firstIndex(where: { $0.id == page }) else { return fail(connection, 404, "not_found", "no page with that id") }
            lock.lock()
            // The same client id adds one note.
            let ref = body["id"] as? String ?? "claim_\(UUID().uuidString.prefix(12).lowercased())"
            if !_p4.memoryPages[at].facts.contains(where: { $0.id == ref }) {
                _p4.memoryPages[at].facts.append(RemoteMemoryFact(id: ref, text: text, date: "", pinned: false, sources: []))
            }
            lock.unlock()
            return respond(connection, 200, RemoteMemoryNoteRef(ref: ref, page: page, text: text))
        }
        guard parts.count >= 4 else { return fail(connection, 404, "not_found", "not found") }
        let id = parts[3]
        switch (method, parts[2], parts.count) {
        case ("POST", "facts", 5) where parts[4] == "edit":
            guard let text = request.json["text"] as? String, !text.isEmpty else { return fail(connection, 400, "invalid", "text is required") }
            guard pages.contains(where: { $0.facts.contains { $0.id == id } }) else { return fail(connection, 404, "not_found", "no fact with that id") }
            lock.lock()
            for page in _p4.memoryPages.indices {
                for fact in _p4.memoryPages[page].facts.indices where _p4.memoryPages[page].facts[fact].id == id { _p4.memoryPages[page].facts[fact].text = text }
            }
            lock.unlock()
            respond(connection, 200, RemoteMemoryNoteRef(ref: id, text: text))
        case ("GET", "pages", 4):
            guard let page = pages.first(where: { $0.id == id }) else { return fail(connection, 404, "not_found", "no page with that id") }
            respond(connection, 200, page)
        case ("DELETE", "pages", 4):
            guard pages.contains(where: { $0.id == id }) else { return fail(connection, 404, "not_found", "no page with that id") }
            lock.lock(); _p4.memoryPages.removeAll { $0.id == id }; lock.unlock()
            respond(connection, 200, Data(#"{"forgotten":"\#(id)"}"#.utf8))
        case ("DELETE", "facts", 4):
            guard pages.contains(where: { $0.facts.contains { $0.id == id } }) else { return fail(connection, 404, "not_found", "no fact with that id") }
            lock.lock()
            for index in _p4.memoryPages.indices { _p4.memoryPages[index].facts.removeAll { $0.id == id } }
            lock.unlock()
            respond(connection, 200, Data(#"{"forgotten":"\#(id)"}"#.utf8))
        case ("POST", "facts", 5) where parts[4] == "pin":
            let pinned = ((try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any])?["pinned"] as? Bool ?? true
            guard pages.contains(where: { $0.facts.contains { $0.id == id } }) else { return fail(connection, 404, "not_found", "no fact with that id") }
            lock.lock()
            for page in _p4.memoryPages.indices {
                for fact in _p4.memoryPages[page].facts.indices where _p4.memoryPages[page].facts[fact].id == id { _p4.memoryPages[page].facts[fact].pinned = pinned }
                _p4.memoryPages[page].facts.sort { $0.pinned && !$1.pinned }
            }
            lock.unlock()
            respond(connection, 200, Data(#"{"id":"\#(id)","pinned":\#(pinned)}"#.utf8))
        default: fail(connection, 404, "not_found", "not found")
        }
    }

    private func routeScreen(_ request: Recorded, _ parts: [String], _ connection: NWConnection) {
        lock.lock(); let state = _p4; lock.unlock()
        guard state.screenAllowed else { return fail(connection, 403, "forbidden", "This device may not read the screen. Turn on Screen text for it in Settings → Devices on the Mac.") }
        switch (request.method, parts.count > 2 ? parts[2] : "") {
        case ("GET", "status"): respond(connection, 200, state.screenStatus)
        case ("GET", "changes"): respond(connection, 200, RemoteScreenChanges(changes: state.screenWindows))
        case ("GET", "search"):
            // The mock has one hit and returns it for any non-empty query.
            let hits = request.query.contains("q=") ? state.screenHits : []
            respond(connection, 200, RemoteScreenSearch(count: hits.count, hits: hits))
        case ("GET", "captures") where parts.count == 4:
            guard let id = Int(parts[3]), id == 12 || id == 13 else { return fail(connection, 404, "not_found", "no capture \(parts[3]).") }
            respond(connection, 200, RemoteScreenCaptureResponse(capture: RemoteScreenCapture(
                id: id, time: Date(timeIntervalSince1970: 1_700_000_000), app: "Slack", window: "Ana (DM) - Acme", trigger: "click",
                outline: "Window\n  List (2)\n    Group [#a1b]: Can you review PR 4649?")))
        case ("POST", "pause"):
            lock.lock()
            _p4.screenStatus.paused = true
            _p4.screenStatus.pausedUntil = Date(timeIntervalSince1970: 1_700_000_900)
            let status = _p4.screenStatus
            lock.unlock()
            respond(connection, 200, status)
        default: fail(connection, 404, "not_found", "not found")
        }
    }

    private func routeSettings(_ request: Recorded, _ parts: [String], _ connection: NWConnection) {
        let method = request.method
        if parts.count == 2 {
            if method == "GET" { lock.lock(); let config = _p4.config; lock.unlock(); return respond(connection, 200, config) }
            if method == "PATCH" {
                let json = request.json
                lock.lock()
                var denied: String?
                if let reminders = json["reminders"] as? [String: Any], let paused = reminders["paused"] as? Bool { _p4.config.reminders.paused = paused }
                if let speech = json["speech"] as? [String: Any], let on = speech["enabled"] as? Bool { _p4.config.speech.enabled = on }
                // A background picked on the phone changes the Mac's config, so the pet resource every phone reads follows.
                if let chat = json["chat"] as? [String: Any], let background = chat["background"] as? String {
                    _p4.config.chat.background = background
                    _pet.background = background
                }
                if let meetings = json["meetings"] as? [String: Any] { if meetings["enabled"] as? Bool == false { _p4.config.meetings.enabled = false } else { denied = "meetings.enabled" } }
                if json["voice"] != nil { denied = "voice.baseUrl" }
                let config = _p4.config
                lock.unlock()
                if let denied { return fail(connection, 403, "forbidden", "\"\(denied)\" cannot be changed from the phone") }
                respond(connection, 200, config)
                publish(RemoteEvent.settingsChanged)
                return
            }
        }
        if parts.count == 3, parts[2] == "background", method == "POST" {
            // The Mac keeps the image as the custom background and tells every phone, this one included.
            let isImage = request.body.starts(with: [0xFF, 0xD8, 0xFF]) || request.body.starts(with: [0x89, 0x50, 0x4E, 0x47])
            guard isImage else { return fail(connection, 415, "unsupported_type", "the background must be a JPEG, PNG or HEIC image") }
            let hash = SHA256.hash(data: request.body).map { String(format: "%02x", $0) }.joined()
            lock.lock()
            _assetData[hash] = request.body
            _assets.removeAll { $0.id == "chat.background" }
            _assets.append(RemoteAsset(id: "chat.background", kind: "background", name: "custom.jpg", sha256: hash, bytes: request.body.count, contentType: "image/jpeg"))
            _p4.config.chat.background = "custom"
            _pet.background = "custom"
            _pet.backgroundAsset = "chat.background"
            let config = _p4.config
            lock.unlock()
            respond(connection, 200, config)
            publish(RemoteEvent.assetsChanged)
            publish(RemoteEvent.settingsChanged)
            return
        }
        if parts.count == 3, parts[2] == "pets", method == "GET" { lock.lock(); let pets = _p4.pets; lock.unlock(); return respond(connection, 200, PetChoiceListResponse(pets: pets)) }
        if parts.count == 3, parts[2] == "pet", method == "POST" {
            let id = request.json["id"] as? String
            lock.lock()
            let known = _p4.pets.contains { $0.id == id }
            if known { for index in _p4.pets.indices { _p4.pets[index].selected = _p4.pets[index].id == id } }
            lock.unlock()
            guard known else { return fail(connection, 404, "not_found", "no pet") }
            return respond(connection, 200, Data(#"{"selected":true}"#.utf8))
        }
        fail(connection, 404, "not_found", "not found")
    }
}

// MARK: Several agents

extension MockIronPetServer {
    /// What `GET /v1/agent-records` answers. Nil is a Mac from before several agents: the route is 404.
    var agentRecords: [RemoteAgentRecord]? { get { lock.lock(); defer { lock.unlock() }; return _agentRecords } set { lock.lock(); _agentRecords = newValue; lock.unlock() } }

    /// The chat of an agent other than agent 1, and its saved threads. A chat call for an id without one answers 404, as an unknown agent does.
    func setAgentChat(_ id: String, chat: RemoteChatSnapshot, threads: [RemoteChatThread] = []) {
        lock.lock(); _agentChats[id] = chat; _agentThreads[id] = threads; lock.unlock()
    }

    func agentChat(_ id: String) -> RemoteChatSnapshot? { lock.lock(); defer { lock.unlock() }; return _agentChats[id] }

    /// Adds a message to an agent's chat and sends the `chat.item` event with the agent's id, as the Mac does for an agent other than agent 1.
    func postAgentMessage(_ agentId: String, id: String, text: String) {
        lock.lock()
        let item = RemoteChatItem(id: id, kind: "assistant", date: Date(), text: text)
        _agentChats[agentId]?.items.append(item)
        lock.unlock()
        _ = publish(RemoteEvent.chatItem, id: id, item: item, agentId: agentId)
    }

    static func queryValue(_ key: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2, kv[0] == key { return kv[1].removingPercentEncoding ?? kv[1] }
        }
        return nil
    }

    fileprivate func routeAgentRecords(_ request: Recorded, _ connection: NWConnection) {
        guard let records = agentRecords else { return fail(connection, 404, "not_found", "not found") }
        respond(connection, 200, AgentRecordListResponse(agents: records))
    }

    /// The chat routes with `agentId`: read the agent's chat, its threads and one message, send a message, and accept the rest.
    fileprivate func routeAgentChat(_ agentId: String, _ request: Recorded, _ parts: [String], _ connection: NWConnection) -> Bool {
        lock.lock(); let chat = _agentChats[agentId]; let threads = _agentThreads[agentId] ?? []; lock.unlock()
        guard let chat else { fail(connection, 404, "not_found", "no agent \(agentId)"); return true }
        let get = request.method == "GET", post = request.method == "POST"
        switch (parts.count, parts.dropFirst(2).first ?? "") {
        case (3, "current") where get: respond(connection, 200, Self.page(of: chat, query: request.query))
        case (3, "threads") where get: respond(connection, 200, ChatThreadListResponse(threads: threads))
        case (4, "messages") where get:
            guard let item = chat.items.first(where: { $0.id == parts[3] }) else { fail(connection, 404, "not_found", "no message"); return true }
            respond(connection, 200, item)
        case (4, "current") where post && parts[3] == "messages":
            guard let text = request.json["text"] as? String, !text.isEmpty else { fail(connection, 400, "invalid", "the message is empty"); return true }
            let id = "\(agentId)-m-\(chat.items.count + 1)"
            let item = RemoteChatItem(id: id, kind: "user", date: Date(), origin: "ios", text: text)
            lock.lock(); _agentChats[agentId]?.items.append(item); lock.unlock()
            respond(connection, 200, RemoteSendResult(outcome: "sent"))
            _ = publish(RemoteEvent.chatItem, id: id, item: item, agentId: agentId)
        default: respond(connection, 200, Data("{}".utf8))
        }
        return true
    }
}
