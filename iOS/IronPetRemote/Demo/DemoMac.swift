import CryptoKit
import Foundation
import IronPetKit

/// One answer of the sample Mac.
struct DemoResponse {
    var status: Int
    var body: Data
    var contentType = "application/json"
    var headers: [String: String] = [:]
}

/// The Mac of demo mode, in memory. It answers every route of the remote API with `DemoData`, changes its state when the phone presses a
/// button, streams a canned reply to a chat message, and publishes the events a real Mac would. `DemoURLProtocol` hands it the requests of
/// the demo client, and the tab models read its events as their socket, so every screen runs unchanged and nothing leaves the phone.
// @unchecked Sendable: every access to the mutable state below holds `lock`.
final class DemoMac: EventSignalSource, @unchecked Sendable {
    /// `.invalid` is reserved and never resolves. Each demo gets its own host, which `DemoURLProtocol` uses to find it.
    static let domain = "demo.ironpet.invalid"
    static let token = "demo"
    static let deviceID = "demo-device"

    let host: String
    var baseURL: URL { URL(string: "https://\(host)")! }
    /// Where the demo's tabs keep files (the pet's sheet, meeting queues). `shutdown` deletes it.
    let folder: URL
    /// The phone agent's provider and model while the demo runs. `shutdown` deletes the domain.
    static let defaultsSuite = "dev.ironpet.demo"
    let defaults: UserDefaults
    /// How long the agent "thinks" before a reply starts, and the pause between streamed pieces. Tests shorten them.
    var replyDelay: Duration = .milliseconds(700)
    var pieceDelay: Duration = .milliseconds(40)

    private let lock = NSLock()
    private let encoder = WireJSON.makeEncoder()
    private let now: () -> Date
    private var seq = 0
    private var subscribers: [UUID: AsyncStream<EventSignal>.Continuation] = [:]
    private var turns: [Task<Void, Never>] = []
    private var replyIndex = 0
    private var counter = 0

    private var suggestions: [RemoteSuggestion]
    /// The items marked done in this demo, newest first, so Resolved today lists them and a reopen can bring one back.
    private var resolved: [(item: RemoteSuggestion, at: Date)] = []
    private var bubbles: [RemoteBubble]
    private var agents: [RemoteAgent]
    private var alerts: [RemoteAlert]
    private var chat: RemoteChatSnapshot
    private var threads: [RemoteChatThread]
    private var automations: [RemoteAutomation]
    private var meetings: [RemoteMeeting]
    private var summaries = DemoData.summaries()
    private var transcripts = DemoData.transcripts()
    private var meetingUploads: [String: RemoteUploadStatus] = [:]
    private var memoryPages: [RemoteMemoryPage]
    private var screenStatus: RemoteScreenStatus
    private var config = DemoData.config
    private var pets = DemoData.pets
    private var dashboard = DemoData.dashboard
    private var dashboardChecked = false
    private var dashboardDetail = false
    private var dashboardNotesDone = false
    private var dashboardRowTaps: [String: Int] = [:]
    private var pendingDashboard: RemoteDashboard? = DemoData.pendingDashboard
    private var assets: [RemoteAsset] = []
    private var assetData: [String: Data] = [:]
    private var uploads: [String: String] = [:]

    init(sprite: Data? = DemoMac.bundledSprite, now: @escaping () -> Date = Date.init) {
        self.now = now
        let id = UUID().uuidString.prefix(8).lowercased()
        host = "\(id).\(Self.domain)"
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-demo-\(id)", isDirectory: true)
        defaults = UserDefaults(suiteName: Self.defaultsSuite) ?? .standard
        // A demo that ended with the app killed never ran `shutdown`, so its leftovers go now.
        defaults.removePersistentDomain(forName: Self.defaultsSuite)
        Self.removeLeftoverFolders()
        let date = now()
        suggestions = DemoData.suggestions(now: date)
        bubbles = DemoData.bubbles(now: date)
        agents = DemoData.agents(now: date)
        alerts = DemoData.alerts(now: date)
        chat = DemoData.chat(now: date)
        threads = DemoData.threads(now: date)
        automations = DemoData.automations(now: date)
        meetings = DemoData.meetings(now: date)
        memoryPages = DemoData.memoryPages(now: date)
        screenStatus = RemoteScreenStatus(running: true, accessibility: true, screenRecording: true, captureCount: 214, lastCapture: date.addingTimeInterval(-6 * 60))
        if let sprite { addAsset(RemoteAsset(id: "pet.sprite", name: "ghost.webp", sha256: "", bytes: sprite.count, contentType: "image/webp", width: Atlas.width, height: 2704), sprite) }
        DemoURLProtocol.register(self)
    }

    private static func removeLeftoverFolders() {
        let temp = FileManager.default.temporaryDirectory
        for url in (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? [] where url.lastPathComponent.hasPrefix("ironpet-demo-") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Ghost's sheet, bundled for the demo so the pet animates without a Mac to download it from.
    static var bundledSprite: Data? { Bundle.main.url(forResource: "ghost", withExtension: "webp").flatMap { try? Data(contentsOf: $0) } }

    /// The client the tabs use: its session answers from this Mac only, so no request reaches the network.
    func makeClient() -> IronPetClient {
        IronPetClient(endpoint: ServerEndpoint(baseURL: baseURL), token: Self.token, protocolClasses: [DemoURLProtocol.self])
    }

    /// Ends the demo: no more answers, events or replies, and nothing left on disk.
    func shutdown() {
        DemoURLProtocol.unregister(self)
        try? FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: Self.defaultsSuite)
        lock.lock()
        let running = turns, open = subscribers
        turns = []
        subscribers = [:]
        lock.unlock()
        running.forEach { $0.cancel() }
        open.values.forEach { $0.finish() }
    }

    // MARK: Events

    /// The socket the tabs listen to. It opens at once and carries what `publish` sends.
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

    private func publish(_ kind: String, id: String? = nil, item: RemoteChatItem? = nil) {
        lock.lock()
        seq += 1
        let event = RemoteEvent(seq: seq, kind: kind, at: now(), id: id, item: item)
        let targets = Array(subscribers.values)
        lock.unlock()
        for target in targets { target.yield(.event(event)) }
    }

    // MARK: Reads for tests

    func snapshot<T>(_ read: (DemoMac) -> T) -> T { lock.lock(); defer { lock.unlock() }; return read(self) }
    var currentChat: RemoteChatSnapshot { snapshot { $0.chat } }
    var currentSuggestions: [RemoteSuggestion] { snapshot { $0.suggestions } }

    // MARK: Requests

    func respond(method: String, url: URL, headers: [String: String] = [:], body: Data = Data()) -> DemoResponse {
        let parts = url.path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        guard parts.count >= 2, parts[0] == "v1" else { return notFound() }
        let fileName = headers.first { $0.key.lowercased() == "x-file-name" }?.value.removingPercentEncoding
        let request = Request(method: method, parts: Array(parts.dropFirst()), value: value, json: json, body: body, fileName: fileName)
        lock.lock()
        defer { lock.unlock() }
        switch request.parts[0] {
        case "devices": return devices(request)
        case "suggestions": return inbox(request)
        case "pet", "bubbles", "agents", "agent-records", "alerts", "today", "assets", "records": return resources(request)
        case "chat", "uploads", "files": return chatRoute(request)
        case "dashboards": return dashboards(request)
        case "automations": return automationsRoute(request)
        case "memory": return memory(request)
        case "meetings", "meeting-uploads", "meeting-recordings": return meetingsRoute(request)
        case "screen": return screen(request)
        case "settings", "usage": return settings(request)
        default: return notFound()
        }
    }

    private struct Request {
        var method: String
        /// The path after `/v1`.
        var parts: [String]
        var value: (String) -> String?
        var json: [String: Any]
        var body: Data
        var fileName: String?
        var get: Bool { method == "GET" }
        var post: Bool { method == "POST" }
        func part(_ index: Int) -> String? { parts.indices.contains(index) ? parts[index] : nil }
    }

    private func ok<T: Encodable>(_ value: T, status: Int = 200) -> DemoResponse { DemoResponse(status: status, body: (try? encoder.encode(value)) ?? Data("{}".utf8)) }
    private func ok(_ raw: String = "{}", status: Int = 200) -> DemoResponse { DemoResponse(status: status, body: Data(raw.utf8)) }
    private func fail(_ status: Int, _ code: String, _ message: String) -> DemoResponse { ok(APIErrorBody(error: .init(code: code, message: message)), status: status) }
    private func notFound() -> DemoResponse { fail(404, "not_found", "The demo has no such page.") }

    /// Runs after the lock is released, so a publish never waits on the request that caused it. One serial queue keeps events in order.
    private func later(_ work: @escaping @Sendable () -> Void) { events.async(execute: work) }
    private let events = DispatchQueue(label: "demo-mac-events")

    private func nextID(_ prefix: String) -> String { counter += 1; return "\(prefix)-\(counter)" }

    // MARK: Device and inbox

    private func devices(_ r: Request) -> DemoResponse {
        switch (r.method, r.part(1), r.part(2)) {
        case ("GET", "me", nil): return ok(RemoteDevice(id: Self.deviceID, name: "This iPhone", created: now(), lastSeen: now()))
        case ("DELETE", "me", nil): return ok(#"{"revoked":true}"#)
        case ("PUT", "me", "agent"):
            return ok(RemoteAgentRecord(id: "agent_demo_phone", number: 2, name: r.json["name"] as? String ?? "Ghost on iPhone",
                                        agentCli: r.json["provider"] as? String ?? "anthropic", model: r.json["model"] as? String, deviceID: Self.deviceID))
        default: return notFound()
        }
    }

    private func inbox(_ r: Request) -> DemoResponse {
        switch (r.method, r.parts.count) {
        case ("GET", 1): return ok(SuggestionListResponse(suggestions: suggestions))
        case ("POST", 1):
            let id = "demo-in-\(r.json["id"] as? String ?? nextID("phone"))"
            let isNew = !suggestions.contains { $0.id == id }
            if isNew {
                suggestions.insert(RemoteSuggestion(id: id, title: r.json["title"] as? String ?? "New item", created: now(), origin: "automation",
                                                    due: r.json["due"] as? String, notes: r.json["notes"] as? String ?? "",
                                                    sources: [RemoteSource(kind: "agent", ref: "Ghost on iPhone", label: "Ghost on iPhone")]), at: 0)
                later { self.publish(RemoteEvent.suggestionsChanged) }
            }
            return ok(#"{"added":\#(isNew),"id":"\#(id)"}"#)
        case ("GET", 2) where r.parts[1] == "resolved":
            let rows = resolved.map { ["id": $0.item.id, "title": $0.item.title, "resolved": ISO8601DateFormatter().string(from: $0.at)] }
            return ok(["resolved": rows])
        case ("POST", 2) where r.parts[1] == "manual":
            let item = RemoteSuggestion(id: nextID("demo-in"), title: r.json["title"] as? String ?? "New item", created: now(), origin: "automation",
                                        due: (r.json["due"] as? String).flatMap { $0.isEmpty ? nil : $0 }, notes: r.json["notes"] as? String ?? "",
                                        sources: [RemoteSource(kind: "user", ref: "inbox")], labels: r.json["labels"] as? [String] ?? [])
            suggestions.insert(item, at: 0)
            later { self.publish(RemoteEvent.suggestionsChanged) }
            return ok(item)
        case ("POST", 3) where r.parts[2] == "edit":
            guard let index = suggestions.firstIndex(where: { $0.id == r.parts[1] }) else { return fail(404, "not_found", "That item is no longer in the Inbox.") }
            suggestions[index].title = r.json["title"] as? String ?? suggestions[index].title
            suggestions[index].notes = r.json["notes"] as? String ?? suggestions[index].notes
            suggestions[index].due = (r.json["due"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            suggestions[index].labels = r.json["labels"] as? [String] ?? suggestions[index].labels
            later { self.publish(RemoteEvent.suggestionsChanged) }
            return ok(suggestions[index])
        case ("POST", 3) where r.parts[2] == "reopen":
            guard let index = resolved.firstIndex(where: { $0.item.id == r.parts[1] }) else { return fail(409, "conflict", InboxReopen.unavailable) }
            var item = resolved.remove(at: index).item
            item.id = InboxReopen.id(after: item.id)
            suggestions.insert(item, at: 0)
            later { self.publish(RemoteEvent.suggestionsChanged) }
            return ok(item)
        case ("POST", 3) where r.parts[2] == "accept" || r.parts[2] == "reject":
            let id = r.parts[1]
            guard let item = suggestions.first(where: { $0.id == id }) else { return fail(404, "not_found", "That item is no longer in the Inbox.") }
            suggestions.removeAll { $0.id == id }
            if r.parts[2] == "accept" { resolved.insert((item, now()), at: 0) }
            later { self.publish(RemoteEvent.suggestionsChanged) }
            return r.parts[2] == "accept" ? ok(RemoteDone(done: id)) : ok(RemoteRejected(rejected: id))
        default: return notFound()
        }
    }

    // MARK: Pet, bubbles, agents, alerts, today, assets

    private var mood: String {
        if agents.contains(where: { $0.status == .needsInput }) { return "needsInput" }
        if agents.contains(where: { $0.status == .running }) || chat.running { return "working" }
        return "idle"
    }

    private var pet: RemotePet {
        DemoData.pet(mood: mood, badge: agents.filter { $0.status == .needsInput }.count + alerts.count, background: config.chat.background)
            .with(backgroundAsset: assets.contains { $0.id == "chat.background" } ? "chat.background" : nil)
    }

    private func resources(_ r: Request) -> DemoResponse {
        let id = r.part(1)
        switch (r.parts[0], r.method, r.parts.count) {
        case ("pet", "GET", 1): return ok(pet)
        case ("pet", "POST", 3) where r.parts[1] == "tricks":
            guard DemoData.tricks.contains(r.parts[2]) else { return fail(404, "not_found", "Ghost does not know that trick.") }
            return ok(RemoteTrickResult(performed: r.parts[2]))
        case ("bubbles", "GET", 1): return ok(BubbleListResponse(bubbles: bubbles))
        case ("bubbles", "POST", 4) where r.parts[2] == "actions":
            guard let bubble = bubbles.first(where: { $0.id == id }), !bubble.macOnly, bubble.actions.contains(where: { $0.id == r.parts[3] }) else {
                return fail(404, "not_found", "That bubble is gone.")
            }
            bubbles.removeAll { $0.id == id }
            later { self.publish(RemoteEvent.bubbleDismissed, id: id) }
            return ok(RemoteBubblePress(pressed: r.parts[3]))
        case ("agents", "GET", 1): return ok(AgentListResponse(agents: agents))
        case ("agents", "GET", 2):
            guard let agent = agents.first(where: { $0.id == id }) else { return fail(404, "not_found", "That session ended.") }
            return ok(agent)
        case ("agents", "POST", 3) where r.parts[2] == "acknowledge":
            guard let agent = agents.first(where: { $0.id == id }), agent.canAcknowledge else { return fail(404, "not_found", "That session is not finished.") }
            agents.removeAll { $0.id == id }
            let mood = self.mood
            later { self.publish(RemoteEvent.agentsChanged); self.publish(RemoteEvent.petMood, id: mood) }
            return ok(RemoteAcknowledged(acknowledged: agent.id))
        case ("agents", "POST", 3) where r.parts[2] == "ask":
            guard let agent = agents.first(where: { $0.id == id }) else { return fail(404, "not_found", "That session ended.") }
            startTurn(userText: "What is \(agent.sourceName) doing in \(agent.workspace)?",
                      reply: "\(agent.sourceName) in \(agent.workspace) (\(agent.statusLabel)): \(agent.lastResponse ?? agent.summary ?? "no summary yet.") This is a sample answer from the demo.")
            return ok(RemoteSendResult(outcome: "sent"))
        case ("agent-records", "GET", 1): return ok(AgentRecordListResponse(agents: DemoData.agentRecords()))
        case ("agent-records", "GET", 2):
            guard let record = DemoData.agentRecords().first(where: { $0.id == id }) else { return notFound() }
            return ok(record)
        case ("alerts", "GET", 1): return ok(AlertListResponse(alerts: alerts))
        case ("alerts", "POST", 2) where r.parts[1] == "dismiss-all":
            let count = alerts.count
            alerts = []
            later { self.publish(RemoteEvent.alertsChanged) }
            return ok(RemoteDismissedCount(dismissed: count))
        case ("alerts", "POST", 3) where r.parts[2] == "dismiss":
            guard alerts.contains(where: { $0.id == id }) else { return fail(404, "not_found", "That alert is already gone.") }
            alerts.removeAll { $0.id == id }
            later { self.publish(RemoteEvent.alertsChanged) }
            return ok(RemoteDismissed(dismissed: id ?? ""))
        case ("alerts", "POST", 3) where r.parts[2] == "ask":
            guard let alert = alerts.first(where: { $0.id == id }) else { return fail(404, "not_found", "That alert is already gone.") }
            startTurn(userText: "Look into this alert: \(alert.title) (\(alert.subtitle))",
                      reply: "\"\(alert.title)\" usually means \(alert.detail ?? "something changed upstream"). In a paired app I would open the logs on your Mac and suggest a fix. This is a sample answer from the demo.")
            return ok(RemoteSendResult(outcome: "sent"))
        case ("today", "GET", 1):
            switch r.value("kind") ?? "brief" {
            case "brief": return ok(DemoData.brief(agents: agents, alerts: alerts))
            case "recap": return ok(DemoData.recap(agents: agents))
            default: return fail(400, "invalid", "kind must be brief or recap")
            }
        case ("assets", "GET", 2) where r.parts[1] == "manifest": return ok(AssetManifestResponse(assets: assets))
        case ("assets", "GET", 2):
            guard let data = id.flatMap({ assetData[$0] }) else { return fail(404, "not_found", "no asset") }
            return DemoResponse(status: 200, body: data, contentType: assets.first { $0.sha256 == id }?.contentType ?? "application/octet-stream")
        default: return notFound()
        }
    }

    private func addAsset(_ asset: RemoteAsset, _ data: Data) {
        var asset = asset
        asset.sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        asset.bytes = data.count
        assets.removeAll { $0.id == asset.id }
        assets.append(asset)
        assetData[asset.sha256] = data
    }

    // MARK: Chat

    private func chatRoute(_ r: Request) -> DemoResponse {
        if r.parts[0] == "uploads", r.post {
            let id = nextID("demo-upload")
            let name = r.fileName ?? "photo.jpg"
            let stored = "\(id)-\(name)"
            uploads[id] = stored
            return ok(RemoteUpload(id: id, fileName: name, storedName: stored, bytes: r.body.count), status: 201)
        }
        if r.parts[0] == "files" {
            let path = r.value("path") ?? ""
            guard path.hasSuffix("fixture.ts") else { return fail(404, "not_found", "That file is not part of the demo.") }
            return DemoResponse(status: 200, body: Data(Self.fixtureSource.utf8), contentType: "text/plain; charset=utf-8")
        }
        let id = r.part(2)
        switch (r.method, r.parts.count, r.part(1) ?? "") {
        case ("GET", 2, "current"): return ok(page(limit: r.value("limit").flatMap(Int.init), before: r.value("before")))
        case ("GET", 3, "messages"):
            guard let item = chat.items.first(where: { $0.id == id }) else { return fail(404, "not_found", "That message is gone.") }
            return ok(item)
        case ("GET", 4, "messages"): return fail(404, "not_found", "The demo has no file for this message.")
        case ("POST", 7, "threads") where r.part(3) == "items" && r.part(5) == "widget" && r.part(6) == "click":
            guard let index = chat.items.firstIndex(where: { $0.id == r.part(4) }), let widget = chat.items[index].widget else {
                return fail(404, "not_found", "That message is gone.")
            }
            let sorted = (r.json["value"] as? String) == "true"
            let next = DemoData.comparisonWidget(sortedBySpeed: sorted, revision: widget.revision + 1)
            chat.items[index].widget = next
            return ok(RemoteChatWidgetClick(widget: next))
        case ("GET", 2, "threads"): return ok(ChatThreadListResponse(threads: threads))
        case ("GET", 3, "threads"):
            guard let thread = threads.first(where: { $0.id == id }) else { return fail(404, "not_found", "That chat is gone.") }
            let all = DemoData.threadItems(thread.id, now: now())
            guard let limit = r.value("limit").flatMap(Int.init) else { return ok(RemoteChatThreadDetail(thread: thread, items: all)) }
            let end = r.value("before").map { id in all.firstIndex { $0.id == id } ?? 0 } ?? all.count
            return ok(RemoteChatThreadDetail(thread: thread, items: Array(all[max(0, end - limit)..<end]), hasMore: end - limit > 0))
        case ("POST", 3, "current") where id == "messages":
            let text = (r.json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let files = (r.json["upload_ids"] as? [String] ?? []).compactMap { uploads[$0] }
            guard !text.isEmpty || !files.isEmpty else { return fail(400, "invalid", "The message is empty.") }
            let reply = DemoData.replies[replyIndex % DemoData.replies.count]
            replyIndex += 1
            startTurn(userText: text, files: files, reply: files.isEmpty ? reply : "Thanks for the photo. In the demo it stays on this phone; with your Mac paired, the agent would see it.",
                      spoken: r.json["spoken"] as? Bool ?? false)
            return ok(RemoteSendResult(outcome: "sent"))
        case ("POST", 3, "current") where id == "stop":
            turns.forEach { $0.cancel() }
            turns = []
            chat.running = false
            chat.state = "idle"
            chat.activity = nil
            later { self.publish(RemoteEvent.chatState) }
            return ok(#"{"stopped":true}"#)
        case ("POST", 4, "background") where r.parts[3] == "stop":
            guard let index = chat.background.firstIndex(where: { $0.id == id }) else { return fail(404, "not_found", "That work already ended.") }
            chat.background[index].state = "stopped"
            later { self.publish(RemoteEvent.chatState, id: "background") }
            return ok(#"{"stopped":true}"#)
        case ("POST", 3, "background") where id == "clear":
            chat.background.removeAll { $0.state != "running" }
            later { self.publish(RemoteEvent.chatState, id: "background") }
            return ok(#"{"cleared":true}"#)
        case ("POST", 3, "open"):
            guard let thread = threads.first(where: { $0.id == id }) else { return fail(404, "not_found", "That chat is gone.") }
            turns.forEach { $0.cancel() }
            turns = []
            chat = RemoteChatSnapshot(threadID: thread.id, title: thread.title, state: "done", folderLabel: thread.folderLabel, agent: DemoData.agent, model: "Sonnet",
                                      items: DemoData.threadItems(thread.id, now: now()), options: DemoData.chatOptions)
            later { self.publish(RemoteEvent.chatItem) }
            return ok()
        case ("POST", 2, "new"):
            turns.forEach { $0.cancel() }
            turns = []
            chat = RemoteChatSnapshot(title: "New chat", folderLabel: "lighthouse", agent: DemoData.agent, model: "Sonnet", options: DemoData.chatOptions)
            later { self.publish(RemoteEvent.chatItem) }
            return ok()
        case ("PATCH", 2, "options"):
            if let mode = r.json["mode"] as? String {
                guard chat.options.modes.contains(where: { $0.id == mode }) else { return fail(400, "invalid", "Choose one of the modes the agent offers.") }
                chat.options.mode = mode
            }
            if let agent = r.json["agent"] as? String, let choice = chat.options.agents.first(where: { $0.id == agent }) { chat.agent = RemoteChatAgent(id: choice.id, name: choice.name) }
            if let model = r.json["model"] as? String, let choice = chat.options.models.first(where: { $0.id == model }) { chat.model = choice.name }
            later { self.publish(RemoteEvent.chatState, id: "options") }
            return ok(#"{"changed":true}"#)
        case ("POST", 3, "approvals"):
            guard chat.approvals.contains(where: { $0.id == id }) else { return fail(404, "not_found", "That approval is no longer waiting.") }
            chat.approvals.removeAll { $0.id == id }
            let allow = r.json["allow"] as? Bool ?? false
            later { self.publish(RemoteEvent.chatState, id: "approvals") }
            if allow {
                appendItem(RemoteChatItem(id: nextID("demo-tool"), kind: "tool", date: now(), text: "Ran npm test -- checkout", ok: true))
                startTurn(userText: nil, reply: "All 12 checkout tests pass, and the flaky one passed 20 runs in a row. I'll leave the commit for you to review.")
            } else {
                startTurn(userText: nil, reply: "OK, I won't run the tests. The fix is in `src/cart/fixture.ts` when you want to try it.")
            }
            return ok(#"{"allowed":\#(allow)}"#)
        case ("POST", 3, "forms"), ("POST", 4, "forms"):
            guard let index = chat.forms.firstIndex(where: { $0.id == id }) else { return fail(404, "not_found", "That question is no longer waiting.") }
            if r.parts.count == 4 { chat.forms.remove(at: index) }
            later { self.publish(RemoteEvent.chatState, id: "forms") }
            return ok()
        default: return notFound()
        }
    }

    /// The chat as the Mac pages it: the `limit` messages before `before`, with `has_more`. Without `limit`, the whole thread.
    private func page(limit: Int?, before: String?) -> RemoteChatSnapshot {
        guard let limit else { return chat }
        let end = before.map { id in chat.items.firstIndex { $0.id == id } ?? 0 } ?? chat.items.count
        var page = chat
        page.items = Array(chat.items[max(0, end - limit)..<end])
        page.hasMore = end - limit > 0
        return page
    }

    private func appendItem(_ item: RemoteChatItem) {
        chat.items.append(item)
        later { self.publish(RemoteEvent.chatItem, id: item.id, item: item) }
    }

    /// Adds the user's message (when there is one), then streams `reply` as the agent's answer a few words at a time and ends the turn.
    /// A message the phone sends while a turn runs starts its own reply, so the demo never leaves a message waiting.
    private func startTurn(userText: String?, files: [String] = [], reply: String, spoken: Bool = false) {
        if let userText, !userText.isEmpty { appendItem(RemoteChatItem(id: nextID("demo-user"), kind: "user", date: now(), origin: "ios", text: userText)) }
        for file in files { appendItem(RemoteChatItem(id: nextID("demo-file"), kind: "screenshot", date: now(), origin: "ios", fileName: file, isImage: true)) }
        chat.running = true
        chat.state = "running"
        chat.activity = "Thinking"
        chat.runStarted = now()
        let replyID = nextID("demo-reply")
        let delay = replyDelay, pause = pieceDelay
        later { self.publish(RemoteEvent.chatState) }
        let turn = Task.detached { [weak self] in
            try? await Task.sleep(for: delay)
            var text = ""
            for word in reply.split(separator: " ", omittingEmptySubsequences: false) {
                guard !Task.isCancelled, let self else { return }
                text += text.isEmpty ? String(word) : " " + String(word)
                self.stream(replyID, text)
                try? await Task.sleep(for: pause)
            }
            guard !Task.isCancelled, let self else { return }
            self.finishTurn(spoken: spoken)
        }
        turns.append(turn)
    }

    private func stream(_ id: String, _ text: String) {
        lock.lock()
        let item: RemoteChatItem
        if let index = chat.items.firstIndex(where: { $0.id == id }) {
            chat.items[index].text = text
            item = chat.items[index]
        } else {
            item = RemoteChatItem(id: id, kind: "assistant", date: now(), text: text)
            chat.items.append(item)
            chat.activity = "Writing"
        }
        lock.unlock()
        later { self.publish(RemoteEvent.chatItem, id: id, item: item) }
    }

    private func finishTurn(spoken: Bool) {
        lock.lock()
        chat.running = false
        chat.state = "done"
        chat.activity = nil
        let mood = self.mood
        lock.unlock()
        let done = spoken ? onSpokenReplyFinished : nil
        later {
            self.publish(RemoteEvent.chatState)
            self.publish(RemoteEvent.petMood, id: mood)
            done?()
        }
    }

    /// Told when the reply to a spoken message ends, so the demo voice socket can end the turn and let the phone listen again.
    var onSpokenReplyFinished: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onSpokenReplyFinished }
        set { lock.lock(); _onSpokenReplyFinished = newValue; lock.unlock() }
    }
    private var _onSpokenReplyFinished: (@Sendable () -> Void)?

    /// What the voice socket does with a transcript in `send` mode: the same as a typed message.
    func sendSpoken(_ text: String, spoken: Bool) {
        lock.lock()
        let reply = DemoData.replies[replyIndex % DemoData.replies.count]
        replyIndex += 1
        startTurn(userText: text, reply: reply, spoken: spoken)
        lock.unlock()
    }

    static let fixtureSource = """
        import type { Page } from '@playwright/test'
        import type { Item } from '../types'

        export async function seedCart(page: Page, items: Item[]) {
          await page.evaluate((items) => window.cart.replace(items), items)
          await page.waitForFunction(() => window.cart.ready)
        }
        """

    // MARK: Dashboards

    /// The demo's request to add a dashboard. Like the Mac, it refuses a decision that does not carry the list it shows.
    private func pendingDashboardRoute(_ r: Request, _ pending: RemoteDashboard) -> DemoResponse {
        switch (r.method, r.part(2)) {
        case ("GET", "view"): return ok(RemoteDashboardView(dashboard: pending, root: DashboardNode(type: "text", text: "Nothing runs until you approve."), updated: now()))
        case ("POST", "approve"), ("POST", "deny"):
            guard (r.json["tokens"] as? [String]).map(Set.init) == Set(pending.pendingTokens) else { return fail(409, "conflict", "The request changed.") }
            var decided = pending
            decided.approval = "approved"
            decided.pendingTokens = []
            decided.decided = true
            decided.capabilities = decided.capabilities.map { var row = $0; row.isNew = false; return row }
            pendingDashboard = decided
            later { self.publish(RemoteEvent.dashboardsChanged, id: pending.id) }
            return ok(decided)
        default: return notFound()
        }
    }

    private func dashboards(_ r: Request) -> DemoResponse {
        guard r.parts.count > 1 else { return r.get ? ok(DashboardListResponse(dashboards: [dashboard] + (pendingDashboard.map { [$0] } ?? []))) : notFound() }
        if let pending = pendingDashboard, r.parts[1] == pending.id { return pendingDashboardRoute(r, pending) }
        guard r.parts[1] == dashboard.id else { return fail(404, "not_found", "That dashboard is gone.") }
        switch (r.method, r.part(2)) {
        case ("GET", "view"): return ok(DemoData.dashboardView(checked: dashboardChecked, detail: dashboardDetail, notesDone: dashboardNotesDone, taps: dashboardRowTaps, now: now()))
        case ("POST", "click") where r.json["handler"] as? String == "detail":
            dashboardDetail = true
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(RemoteDashboardClick())
        case ("POST", "back"):
            dashboardDetail = false
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(RemoteDashboardClick())
        case ("POST", "close"):
            dashboardDetail = false
            return ok()
        case ("POST", "click") where (r.json["handler"] as? String)?.hasPrefix("done-") == true:
            if r.json["handler"] as? String == "done-notes" { dashboardNotesDone = true }
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(RemoteDashboardClick())
        case ("POST", "click") where (r.json["handler"] as? String)?.hasPrefix("row-") == true:
            // A row tap counts and opens nothing, so a test can tell a tap from a scroll without leaving the app.
            if let handler = r.json["handler"] as? String { dashboardRowTaps[handler, default: 0] += 1 }
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(RemoteDashboardClick())
        case ("POST", "click"):
            dashboardChecked = true
            dashboard.count = 0
            startTurn(userText: "Give me a status on release 2.4", reply: "Release 2.4 is on track for Thursday: CI is green again, the notes are a draft and the staging certificate has 9 days left. This is a sample answer from the demo.")
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(RemoteDashboardClick(effects: [RemoteDashboardEffect(kind: "chat")]))
        case ("PATCH", nil):
            if let icon = r.json["icon"] as? String { dashboard.icon = icon }
            if let color = r.json["color"] as? String { dashboard.color = color }
            later { self.publish(RemoteEvent.dashboardsChanged, id: DemoData.dashboard.id) }
            return ok(dashboard)
        default: return notFound()
        }
    }

    // MARK: Automations

    private func automationsRoute(_ r: Request) -> DemoResponse {
        if r.parts.count == 1 {
            if r.get { return ok(AutomationListResponse(automations: automations)) }
            guard r.post else { return notFound() }
            let name = (r.json["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return fail(400, "invalid", "name is required") }
            let action = (r.json["action"] as? [String: Any])?["type"] as? String ?? "bubble"
            var item = RemoteAutomation(id: nextID("demo-auto"), name: name, trigger: "as you set it", action: action, createdBy: "remote:\(Self.deviceID)")
            if action != "bubble" { item.approval = "pending" }
            automations.append(item)
            later { self.publish(RemoteEvent.automationsChanged, id: item.id) }
            return ok(item, status: 201)
        }
        if r.parts[1] == "request", r.post {
            startTurn(userText: "New automation: \(r.json["text"] as? String ?? "")",
                      reply: "In a paired app I would build that automation on your Mac and ask you to approve it there. This is a sample answer from the demo.")
            return ok(#"{"outcome":"sent"}"#)
        }
        guard let index = automations.firstIndex(where: { $0.id == r.parts[1] }) else { return fail(404, "not_found", "That automation is gone.") }
        let id = automations[index].id
        switch (r.method, r.part(2)) {
        case ("GET", nil):
            var item = automations[index]
            item.definition = "{\n  \"name\" : \"\(item.name)\",\n  \"trigger\" : \"\(item.trigger)\",\n  \"action\" : { \"type\" : \"\(item.action)\" }\n}"
            return ok(item)
        case ("DELETE", nil):
            automations.remove(at: index)
            later { self.publish(RemoteEvent.automationsChanged, id: id) }
            return ok(#"{"deleted":"\#(id)"}"#)
        case ("PATCH", nil):
            if let name = r.json["name"] as? String { automations[index].name = name }
            let item = automations[index]
            later { self.publish(RemoteEvent.automationsChanged, id: id) }
            return ok(item)
        case ("GET", "history"): return ok(AutomationHistoryResponse(history: DemoData.automationHistory(now: now())))
        case ("GET", "log"): return ok(AutomationLogResponse(log: DemoData.automationLog(id, now: now())))
        case ("POST", "pause"), ("POST", "resume"):
            automations[index].enabled = r.parts[2] == "resume"
            let item = automations[index]
            later { self.publish(RemoteEvent.automationsChanged, id: id) }
            return ok(item)
        case ("POST", "run-now"):
            if automations[index].approval == nil { automations[index].lastRun = RemoteAutomationRun(date: now(), outcome: "ok", output: "Ran from the phone") }
            let waiting = automations[index].approval != nil
            later { self.publish(RemoteEvent.automationsChanged, id: id) }
            return ok(RemoteAutomationRunResult(id: id, status: waiting ? "waiting for approval" : "started"))
        default: return notFound()
        }
    }

    // MARK: Memory

    private func memory(_ r: Request) -> DemoResponse {
        if r.parts.count == 1, r.get {
            let types = ["people": "person", "projects": "project", "organizations": "org", "topics": "topic", "tools": "tool"]
            let filter = r.value("filter") ?? "all", needle = (r.value("q") ?? "").lowercased()
            let inFilter = memoryPages.filter { filter == "all" || $0.type == types[filter] }
            let rows = inFilter.filter { needle.isEmpty || $0.title.lowercased().contains(needle) || $0.facts.contains { $0.text.lowercased().contains(needle) } }.map {
                RemoteMemoryRow(id: $0.id, type: $0.type, typeLabel: $0.typeLabel, name: $0.title, summary: ($0.facts.first { $0.pinned } ?? $0.facts.first)?.text ?? "",
                                factCount: $0.facts.count, updated: $0.updated)
            }
            let label = needle.isEmpty ? "\(inFilter.count) pages" : "\(rows.count) of \(inFilter.count) \(filter == "all" ? "pages" : filter)"
            return ok(RemoteMemoryList(pages: rows, total: inFilter.count, countLabel: label))
        }
        guard r.parts.count >= 3 else { return notFound() }
        let id = r.parts[2]
        switch (r.method, r.parts[1], r.parts.count) {
        case ("GET", "pages", 3):
            guard let page = memoryPages.first(where: { $0.id == id }) else { return fail(404, "not_found", "no page with that id") }
            return ok(page)
        case ("DELETE", "pages", 3):
            memoryPages.removeAll { $0.id == id }
            return ok(#"{"forgotten":"\#(id)"}"#)
        case ("DELETE", "facts", 3):
            for index in memoryPages.indices { memoryPages[index].facts.removeAll { $0.id == id } }
            return ok(#"{"forgotten":"\#(id)"}"#)
        case ("POST", "facts", 4) where r.parts[3] == "pin":
            let pinned = r.json["pinned"] as? Bool ?? true
            for page in memoryPages.indices {
                for fact in memoryPages[page].facts.indices where memoryPages[page].facts[fact].id == id { memoryPages[page].facts[fact].pinned = pinned }
                memoryPages[page].facts.sort { $0.pinned && !$1.pinned }
            }
            return ok(#"{"id":"\#(id)","pinned":\#(pinned)}"#)
        default: return notFound()
        }
    }

    // MARK: Meetings

    private func meetingsRoute(_ r: Request) -> DemoResponse {
        switch r.parts[0] {
        case "meeting-uploads": return meetingUpload(r)
        case "meeting-recordings":
            if r.part(2) == "complete" {
                addMeeting(title: "Recording from iPhone", preview: "Recorded on this phone during the demo.")
            }
            return ok()
        default: break
        }
        if r.parts.count == 1, r.get { return ok(MeetingListResponse(meetings: meetings)) }
        if r.parts.count == 2, r.parts[1] == "state", r.get { return ok(RemoteMeetingState()) }
        if r.parts.count == 2, r.parts[1] == "stop" { return fail(409, "conflict", "No meeting is being recorded.") }
        guard r.parts.count >= 2, let meeting = meetings.first(where: { $0.id == r.parts[1] }) else { return fail(404, "not_found", "That meeting is gone.") }
        switch (r.method, r.part(2)) {
        case ("DELETE", nil):
            meetings.removeAll { $0.id == meeting.id }
            later { self.publish(RemoteEvent.meetingsChanged) }
            return ok(#"{"deleted":"\#(meeting.id)"}"#)
        case ("GET", "summary"):
            guard let text = summaries[meeting.id] else { return fail(404, "not_found", "This meeting has no summary yet.") }
            return ok(RemoteMeetingText(id: meeting.id, text: text))
        case ("GET", "transcript"):
            guard let text = transcripts[meeting.id] else { return fail(404, "not_found", "This meeting has no transcript yet.") }
            return ok(RemoteMeetingText(id: meeting.id, text: text))
        case ("POST", "regenerate"): return ok(#"{"started":"\#(meeting.id)"}"#, status: 202)
        case ("POST", "ask"):
            startTurn(userText: "What did we decide in \(meeting.title ?? "the meeting")?",
                      reply: "From \(meeting.title ?? "the meeting"): \(meeting.preview) This is a sample answer from the demo.")
            return ok(#"{"asked":"\#(meeting.id)"}"#)
        default: return notFound()
        }
    }

    private func meetingUpload(_ r: Request) -> DemoResponse {
        if r.parts.count == 1, r.post {
            guard let start = try? JSONDecoder().decode(RemoteUploadStart.self, from: r.body) else { return fail(400, "invalid", "The upload needs an id, a file name and a size.") }
            let status = meetingUploads[start.id] ?? RemoteUploadStatus(id: start.id, size: start.size, received: 0)
            meetingUploads[start.id] = status
            return ok(status)
        }
        guard let id = r.part(1), var status = meetingUploads[id] else { return fail(404, "not_found", "That upload is gone.") }
        switch (r.method, r.part(2)) {
        case ("GET", nil): return ok(status)
        case ("PUT", nil):
            status.received = min(status.size, (Int64(r.value("offset") ?? "") ?? status.received) + Int64(r.body.count))
            meetingUploads[id] = status
            return ok(status)
        case ("POST", "complete"):
            meetingUploads[id] = nil
            addMeeting(title: "Shared recording", preview: "Imported from another app during the demo.")
            return ok()
        default: return notFound()
        }
    }

    private func addMeeting(title: String, preview: String) {
        let id = nextID("demo-m")
        meetings.insert(RemoteMeeting(id: id, date: now(), preview: preview, hasSummary: true, hasTranscript: true, title: title), at: 0)
        summaries[id] = "## Summary\n\(preview)\n\nIn a paired app, your Mac transcribes the audio and writes this summary."
        transcripts[id] = "# \(title)\nThe demo does not transcribe audio. Pair with your Mac for real transcripts."
        later { self.publish(RemoteEvent.meetingsChanged) }
    }

    // MARK: Screen

    private func screen(_ r: Request) -> DemoResponse {
        switch (r.method, r.part(1)) {
        case ("GET", "status"): return ok(screenStatus)
        case ("GET", "changes"): return ok(RemoteScreenChanges(changes: DemoData.screenWindows(now: now())))
        case ("GET", "search"):
            let needle = (r.value("q") ?? "").lowercased()
            let hits = DemoData.screenWindows(now: now()).flatMap { window in
                window.changes.compactMap { line -> RemoteScreenHit? in
                    guard !needle.isEmpty, line.lowercased().contains(needle), let id = RemoteScreenWindow.captureID(in: line) else { return nil }
                    let text = line.components(separatedBy: " | ").dropFirst().first ?? line
                    return RemoteScreenHit(id: id, time: now(), app: window.app, window: window.window, snippet: text)
                }
            }
            return ok(RemoteScreenSearch(count: hits.count, hits: hits))
        case ("GET", "captures"):
            guard let id = r.part(2).flatMap(Int.init), let capture = DemoData.screenCapture(id, now: now()) else { return fail(404, "not_found", "That capture is gone.") }
            return ok(RemoteScreenCaptureResponse(capture: capture))
        case ("POST", "pause"):
            let minutes = r.json["minutes"] as? Int
            screenStatus.paused = true
            screenStatus.pausedUntil = minutes.map { now().addingTimeInterval(Double($0) * 60) } ?? Calendar.current.startOfDay(for: now().addingTimeInterval(86400))
            return ok(screenStatus)
        default: return notFound()
        }
    }

    // MARK: Settings

    private func settings(_ r: Request) -> DemoResponse {
        if r.parts[0] == "usage" { return ok(DemoData.usage) }
        switch (r.method, r.part(1)) {
        case ("GET", nil): return ok(config)
        case ("PATCH", nil):
            let json = r.json
            if let reminders = json["reminders"] as? [String: Any], let paused = reminders["paused"] as? Bool { config.reminders.paused = paused }
            if let tasks = json["tasks"] as? [String: Any], let on = tasks["meetingSuggestions"] as? Bool { config.tasks.meetingSuggestions = on }
            if let welcome = json["welcomeBack"] as? [String: Any], let on = welcome["enabled"] as? Bool { config.welcomeBack.enabled = on }
            if let speech = json["speech"] as? [String: Any], let on = speech["enabled"] as? Bool { config.speech.enabled = on }
            if let chat = json["chat"] as? [String: Any], let background = chat["background"] as? String { config.chat.background = background }
            if let meetings = json["meetings"] as? [String: Any], meetings["enabled"] as? Bool == false { config.meetings.enabled = false }
            if let screen = json["screenCapture"] as? [String: Any], screen["enabled"] as? Bool == false { config.screenCapture.enabled = false }
            later { self.publish(RemoteEvent.settingsChanged) }
            return ok(config)
        case ("GET", "pets"): return ok(PetChoiceListResponse(pets: pets))
        case ("POST", "pet"):
            let id = r.json["id"] as? String
            guard pets.contains(where: { $0.id == id }) else { return fail(404, "not_found", "no pet") }
            for index in pets.indices { pets[index].selected = pets[index].id == id }
            return ok(#"{"selected":true}"#)
        case ("POST", "background"):
            guard !r.body.isEmpty else { return fail(415, "unsupported_type", "the background must be a JPEG, PNG or HEIC image") }
            addAsset(RemoteAsset(id: "chat.background", kind: "background", name: "custom.jpg", sha256: "", contentType: "image/jpeg"), r.body)
            config.chat.background = ChatBackgrounds.customID
            later { self.publish(RemoteEvent.assetsChanged); self.publish(RemoteEvent.settingsChanged) }
            return ok(config)
        default: return notFound()
        }
    }
}

private extension RemotePet {
    func with(backgroundAsset: String?) -> RemotePet { var copy = self; copy.backgroundAsset = backgroundAsset; return copy }
}
