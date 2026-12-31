import Foundation
import IronPetKit

/// The change log of the mock Mac, for the routes `POST /v1/sync/changes` and `POST /v1/sync/push`. It holds the Mac's own changes (the
/// sessions a test adds, with the Mac's name and open chat) and the changes phones pushed, and answers pages and pushes the way the
/// Mac's `SyncAPI` does: per stream and per node, in sequence order. It uses only the public types of IronPetKit, because the same file
/// is compiled into the iOS test targets, which cannot see the package-level sync code.
final class MockSyncLog: @unchecked Sendable {
    struct Line: Equatable {
        enum Role: String { case user, assistant }
        var role: Role
        var text: String
        var id = UUID().uuidString
    }

    /// The record types of the `chats` stream. Every other type is in `records`.
    private static let chatTypes: Set<String> = ["chat_thread", "chat_current", "device"]

    let node: String
    private let lock = NSLock()
    private var changes: [Change] = []
    private var sequence: Int64 = 0
    private var wall: Int64 = 1_800_000_000_000
    private var counter = 0

    init(node: String) { self.node = node }

    // MARK: What the Mac has

    /// Names the Mac, as a Mac logs its own `device` record, so the phone labels its sessions with it.
    func logDevice(name: String) {
        lock.lock(); defer { lock.unlock() }
        append("device", node, [("name", json(name)), ("kind", json("mac"))])
    }

    /// A session the Mac runs, with its lines in order. With `current` it is also the chat the Mac has open for `agent`.
    func addSession(id: String, title: String, lines: [Line], agent: String = "agent_default", current: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        append("chat_thread", id, [("title", json(title)), ("owner", json(node)), ("agent_id", json(agent))])
        for line in lines {
            changes.append(make("chat_thread", id, "items", .append, entry: line.id, value: item(line)))
        }
        if current { append("chat_current", node, [(agent, json(id))]) }
    }

    /// An inbox item the Mac has, as it logs one. The phone shows it once it has synced.
    func addInboxItem(id: String, title: String) {
        lock.lock(); defer { lock.unlock() }
        for (field, value) in [("title", json(title)), ("notes", json(""))] {
            changes.append(make("inbox_item", id, field, .set, value: value, agent: "\(node)/agent_default"))
        }
    }

    /// The inbox the Mac lists over REST, as it logs it: a record for each item with its title, description, due date and labels, only for
    /// what changed since the last call, and a delete for an item that left the list. A phone that pulls sees what a REST write changed.
    func setInbox(_ items: [RemoteSuggestion]) {
        lock.lock(); defer { lock.unlock() }
        for item in items {
            var fields = ["title": json(item.title), "notes": json(item.notes), "due": item.due.map { json($0) } ?? "null"]
            if !item.labels.isEmpty, let data = try? JSONEncoder().encode(item.labels), let text = String(data: data, encoding: .utf8) { fields["labels"] = json(text) }
            let known = loggedInbox[item.id]
            for (field, value) in fields.sorted(by: { $0.key < $1.key }) where known?[field] != value {
                changes.append(make("inbox_item", item.id, field, .set, value: value, agent: "\(node)/agent_default"))
            }
            loggedInbox[item.id] = fields
        }
        for id in loggedInbox.keys.sorted() where !items.contains(where: { $0.id == id }) {
            changes.append(make("inbox_item", id, "", .delete, value: "null", agent: "\(node)/agent_default"))
            loggedInbox[id] = nil
        }
    }

    private var loggedInbox: [String: [String: String]] = [:]

    /// An automation the Mac hosts and runs. The phone lists it once it has synced.
    func addAutomation(id: String, name: String) {
        lock.lock(); defer { lock.unlock() }
        for (field, value) in [("name", json(name)), ("enabled", "true"), ("trigger", #"{"cron":"0 8 * * *"}"#)] {
            changes.append(make("automation", id, field, .set, value: value, agent: "\(node)/agent_default"))
        }
    }

    /// A memory page the Mac has, without facts. `ref` is the `page_` ref the phone's screens name it by.
    func addMemoryPage(id: String, type: String, name: String, ref: String) {
        lock.lock(); defer { lock.unlock() }
        for (field, value) in [("type", json(type)), ("name", json(name)), ("ref", json(ref))] {
            changes.append(make("memory_entity", id, field, .set, value: value, agent: "\(node)/agent_default"))
        }
    }

    /// A fact on a memory page the Mac has, as the Mac logs one: an append to the page's `claims` and the fact's own record.
    func addMemoryFact(page: String, ref: String, text: String) {
        lock.lock(); defer { lock.unlock() }
        let object: [String: Any] = ["entity": page, "date": "2026-12-01", "sources": "", "pinned": 0, "work": 0, "text": text]
        let value = String(data: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
        changes.append(make("memory_entity", page, "claims", .append, entry: ref, value: value, agent: "\(node)/agent_default"))
        for (field, value) in [("entity", json(page)), ("date", json("2026-12-01")), ("sources", json("")), ("pinned", "0"), ("work", "0")] {
            changes.append(make("memory_claim", ref, field, .set, value: value, agent: "\(node)/agent_default"))
        }
    }

    /// A meeting the Mac recorded and processed, as it logs one. The phone lists it with its title once it has synced.
    func addMeeting(ref: String, title: String, transcript: String, summary: String) {
        lock.lock(); defer { lock.unlock() }
        let fields = [("recorder", json(node)), ("started_at", "1799990000"), ("duration", "600"), ("title", json(title)),
                      ("transcript", json(transcript)), ("summary", json(summary))]
        for (field, value) in fields { changes.append(make("meeting", ref, field, .set, value: value, agent: "\(node)/agent_default")) }
    }

    /// The coding sessions the Mac lists, as it logs them: a record `<node>/<id>` for each, with the fields the Agents tab draws, only for
    /// what changed since the last call, and a delete for a session that left the list. A session that comes back is logged whole again.
    func setSessions(_ agents: [RemoteAgent]) {
        lock.lock(); defer { lock.unlock() }
        for agent in agents {
            let fields = Self.sessionFields(agent)
            let known = loggedSessions[agent.id]
            for (field, value) in fields where known?[field] != value { changes.append(make("coding_session", "\(node)/\(agent.id)", field, .set, value: value)) }
            loggedSessions[agent.id] = fields
        }
        for id in loggedSessions.keys.sorted() where !agents.contains(where: { $0.id == id }) {
            changes.append(make("coding_session", "\(node)/\(id)", "", .delete, value: "null"))
            loggedSessions[id] = nil
        }
    }

    private var loggedSessions: [String: [String: String]] = [:]

    private static func sessionFields(_ agent: RemoteAgent) -> [String: String] {
        func text(_ value: String?) -> String {
            value.flatMap { (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) } } ?? "null"
        }
        return ["source": text(agent.source), "source_name": text(agent.sourceName), "status": text(agent.status.rawValue), "status_label": text(agent.statusLabel),
                "workspace": text(agent.workspace), "prompt": text(agent.prompt), "detail": text(agent.status == .needsInput ? agent.detail : nil),
                "summary": text(agent.summary), "updated": String(agent.updated.timeIntervalSince1970)]
    }

    /// The alerts the Mac has open, as it logs them: a record `<node>/<id>` for each, with the fields the Alerts screen draws, only for what
    /// changed since the last call, and a delete for an alert that closed.
    func setAlerts(_ alerts: [RemoteAlert]) {
        lock.lock(); defer { lock.unlock() }
        for alert in alerts {
            let fields = Self.alertFields(alert)
            let known = loggedAlerts[alert.id]
            for (field, value) in fields where known?[field] != value { changes.append(make("alert", "\(node)/\(alert.id)", field, .set, value: value)) }
            loggedAlerts[alert.id] = fields
        }
        for id in loggedAlerts.keys.sorted() where !alerts.contains(where: { $0.id == id }) {
            changes.append(make("alert", "\(node)/\(id)", "", .delete, value: "null"))
            loggedAlerts[id] = nil
        }
    }

    private var loggedAlerts: [String: [String: String]] = [:]

    /// The brief and the recap the Mac shows, as it logs them: a record `<node>/<kind>` for each, with only the fields that changed since
    /// the last call. Nothing deletes one.
    func setToday(_ lists: [RemoteToday]) {
        lock.lock(); defer { lock.unlock() }
        for list in lists {
            let fields = Self.todayFields(list)
            let known = loggedToday[list.kind]
            for (field, value) in fields.sorted(by: { $0.key < $1.key }) where known?[field] != value {
                changes.append(make("today", "\(node)/\(list.kind)", field, .set, value: value))
            }
            loggedToday[list.kind] = fields
        }
    }

    /// The fields of a `today` record: the title, the bubble lines and the rows as JSON text, each as a JSON string.
    static func todayFields(_ list: RemoteToday) -> [String: String] {
        func text(_ value: String) -> String { (try? JSONEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json<T: Encodable>(_ value: T) -> String { (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]" }
        return ["title": text(list.title), "lines": text(json(list.lines)), "sections": text(json(list.sections))]
    }

    private var loggedToday: [String: [String: String]] = [:]

    /// The pet the Mac shows, as it logs it: one `pet_state` record under its node id, with only the fields that changed since the last
    /// call. Nothing deletes it.
    func setPetState(_ pet: RemotePet, bubbles: [RemoteBubble], spriteHash: String?, backgroundHash: String?) {
        lock.lock(); defer { lock.unlock() }
        let fields = Self.petStateFields(pet, bubbles: bubbles, spriteHash: spriteHash, backgroundHash: backgroundHash)
        for (field, value) in fields.sorted(by: { $0.key < $1.key }) where loggedPetState[field] != value {
            changes.append(make("pet_state", node, field, .set, value: value))
        }
        loggedPetState = fields
    }

    /// The fields of a `pet_state` record, each as the JSON text the log holds. A bubble keeps only what its card draws.
    static func petStateFields(_ pet: RemotePet, bubbles: [RemoteBubble], spriteHash: String?, backgroundHash: String?) -> [String: String] {
        func text(_ value: String?) -> String { value.flatMap { (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) } } ?? "null" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json<T: Encodable>(_ value: T) -> String { (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]" }
        let drawn = bubbles.map { RemoteBubble(id: $0.id, symbol: $0.symbol, title: $0.title, subtitle: $0.subtitle, body: $0.body, lines: $0.lines, actions: $0.actions, macOnly: $0.macOnly) }
        return ["name": text(pet.name), "mood": text(pet.mood), "badge": "\(pet.badge)", "tricks": text(json(pet.tricks)), "background": text(pet.background),
                "accent": text(pet.accent), "accent_dark": text(pet.accentDark), "sprite_hash": text(spriteHash), "background_hash": text(backgroundHash),
                "bubbles": text(json(drawn))]
    }

    private var loggedPetState: [String: String] = [:]

    private static func alertFields(_ alert: RemoteAlert) -> [String: String] {
        func text(_ value: String?) -> String {
            value.flatMap { (try? JSONEncoder().encode($0)).flatMap { String(data: $0, encoding: .utf8) } } ?? "null"
        }
        return ["title": text(alert.title), "subtitle": text(alert.subtitle), "label": text(alert.label), "symbol": text(alert.symbol), "mood": text(alert.mood),
                "date": String(alert.date.timeIntervalSince1970), "can_ask": alert.canAsk ? "1" : "0", "url": text(alert.url)]
    }

    /// Adds a line to a session of the Mac, as a turn that ended there.
    func addLine(_ line: Line, to session: String) {
        lock.lock(); defer { lock.unlock() }
        changes.append(make("chat_thread", session, "items", .append, entry: line.id, value: item(line)))
    }

    /// Every change the log holds, the Mac's and the phones'.
    var all: [Change] { lock.lock(); defer { lock.unlock() }; return changes }

    // MARK: Routes

    func page(since: SyncVector, limit: Int?, stream: SyncStream) -> SyncPage {
        lock.lock(); defer { lock.unlock() }
        let limit = min(max(limit ?? 200, 1), 1000)
        var page: [Change] = []
        var vector = since
        var more = false
        for node in Set(changes.map(\.nodeID)).sorted() {
            for change in changes where change.nodeID == node && Self.stream(of: change.recordType) == stream && (change.sequence ?? 0) > (since[node] ?? 0) {
                if page.count >= limit { more = true; break }
                page.append(change)
                vector[node] = max(vector[node] ?? 0, change.sequence ?? 0)
            }
        }
        return SyncPage(changes: page, vector: vector, more: more, have: have(stream), node: node, stream: stream)
    }

    /// Takes the changes of a push that follow on the log. Nil when the batch would leave a gap, which the route answers with 409.
    func push(_ push: SyncPush) -> SyncPushResult? {
        lock.lock(); defer { lock.unlock() }
        let stream = push.stream ?? .records
        let held = have(stream)
        if Set(push.changes.map(\.nodeID)).contains(where: { (push.since[$0] ?? 0) > (held[$0] ?? 0) }) { return nil }
        var accepted = 0
        for change in push.changes where change.nodeID != node {
            guard let sequence = change.sequence, sequence > (have(stream)[change.nodeID] ?? 0) else { continue }
            changes.append(change)
            accepted += 1
        }
        return SyncPushResult(accepted: accepted, have: have(stream))
    }

    // MARK: Building changes

    private static func stream(of type: String) -> SyncStream { chatTypes.contains(type) ? .chats : .records }

    private func have(_ stream: SyncStream) -> SyncVector {
        var vector: SyncVector = [:]
        for change in changes where Self.stream(of: change.recordType) == stream {
            vector[change.nodeID] = max(vector[change.nodeID] ?? 0, change.sequence ?? 0)
        }
        return vector
    }

    private func append(_ type: String, _ id: String, _ fields: [(String, String)]) {
        for (field, value) in fields { changes.append(make(type, id, field, .set, value: value)) }
    }

    private func make(_ type: String, _ id: String, _ field: String, _ op: Change.Op, entry: String? = nil, value: String, agent: String? = nil) -> Change {
        sequence += 1
        counter += 1
        wall += 1
        return Change(id: Change.id(node: node, sequence: sequence), recordType: type, recordID: id, field: field, op: op, entry: entry, value: value,
                      version: FieldVersion(wallMs: wall, counter: counter, node: node), nodeID: node, agentID: agent)
    }

    private func json(_ text: String) -> String {
        String(data: (try? JSONEncoder().encode(text)) ?? Data("null".utf8), encoding: .utf8) ?? "null"
    }

    /// A line in the JSON shape of a Mac chat item.
    private func item(_ line: Line) -> String {
        let object: [String: Any] = ["id": line.id, "kind": [line.role.rawValue: ["_0": line.text]]]
        return String(data: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }
}
