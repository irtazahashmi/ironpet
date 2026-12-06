#if DEBUG
import IronPetKit
import SwiftUI

/// The standalone phone with sessions of three devices, for UI tests and screenshots of sync step 4d (`--preview-sessions`): the
/// phone's own chat, Mac A's open chat and an older one, and a session of Mac B, which is not paired with the phone. Mac A answers at
/// `--preview-mac-url` with `--preview-mac-token` (a UI test's mock Mac), and is reachable unless `--preview-mac-unreachable` is given.
/// Everything lives in a temporary folder made fresh at each launch. No sync loop runs.
struct SessionsPreview: View {
    static let macA = "node_00000000000000aa"
    static let macB = "node_00000000000000bb"

    /// The seeded models, made once: SwiftUI makes this view again on every pass of the app's body, and a second seeding would delete
    /// the folder under the open database.
    @MainActor private static let seeded = Seeded()

    @MainActor private final class Seeded {
        let agent: StandaloneAgentModel
        let sync: StandaloneSync
        let voice: VoiceModel
        let app: AppModel

        init() {
            let arguments = ProcessInfo.processInfo.arguments
            func value(_ flag: String) -> String? { arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-preview", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let defaults = UserDefaults(suiteName: "sessions-preview") ?? .standard
            defaults.removePersistentDomain(forName: "sessions-preview")
            app = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
            app.choose(.standalone)
            let mac = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: value("--preview-mac-url") ?? "https://192.168.1.20:7443")!),
                                   token: value("--preview-mac-token") ?? "ipt_preview", deviceID: "dev-a", nodeID: SessionsPreview.macA, name: "MacBook Pro")
            try? app.addPairing(mac)
            agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
            sync = StandaloneSync(model: app, database: agent.database)
            let now = Date()
            let seen = arguments.contains("--preview-mac-unreachable") ? now.addingTimeInterval(-600) : now
            try? agent.database.peers.recordSuccess(SyncPeerRecord(nodeID: SessionsPreview.macA, name: "MacBook Pro", kind: .mac, direction: .outbound,
                                                                   deviceID: "dev-a"), at: seen)
            agent.chats.save(StoredConversation(id: "phone-1", updated: now.addingTimeInterval(-5400),
                                                messages: [.init(role: .user, text: "Plan the coupon campaign"), .init(role: .assistant, text: "Here is a plan.")]))
            _ = try? agent.database.apply(SessionsPreview.changes(now: now))
            sync.follow(app.syncDevices)
            voice = VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: {
                LocalVoiceChannel(transcriber: ParakeetTranscriber(), synthesizer: nil, respond: { _ in "" })
            }, makeMic: { EngineMicSource(voiceProcessing: true) })
        }
    }

    var body: some View {
        let seeded = Self.seeded
        StandaloneContent(agent: seeded.agent, voice: seeded.voice, sync: seeded.sync, switchToRemote: {})
    }

    /// A string as JSON text, as the change log holds a value.
    private static func json(_ text: String) -> String {
        (try? JSONEncoder().encode(text)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    /// What Mac A and Mac B logged: their sessions, their messages and the chat each has open.
    fileprivate static func changes(now: Date) -> [Change] {
        var sequence: [String: Int64] = [:]
        func change(_ node: String, _ type: String, _ record: String, _ field: String, _ op: Change.Op, entry: String? = nil, _ value: String,
                    at date: Date) -> Change {
            sequence[node, default: 0] += 1
            let number = sequence[node]!
            return Change(id: Change.id(node: node, sequence: number), recordType: type, recordID: record, field: field, op: op, entry: entry,
                          value: value, version: FieldVersion(wallMs: Int64(date.timeIntervalSince1970 * 1000) + number, counter: 0, node: node),
                          nodeID: node, agentID: "\(node)/agent_default")
        }
        func session(_ node: String, _ id: String, _ title: String, _ items: [(String, String, String)], at date: Date, current: Bool) -> [Change] {
            var list = [change(node, "chat_thread", id, "title", .set, json(title), at: date),
                        change(node, "chat_thread", id, "agent_id", .set, "\"agent_default\"", at: date),
                        change(node, "chat_thread", id, "owner", .set, json(node), at: date)]
            for (item, kind, text) in items {
                list.append(change(node, "chat_thread", id, "items", .append, entry: item, #"{"id":"\#(item)","kind":{"\#(kind)":{"_0":\#(json(text))}}}"#, at: date))
            }
            if current { list.append(change(node, "chat_current", node, "agent_default", .set, json(id), at: date)) }
            return list
        }
        return session(macA, "th-1", "Fix outbox delete flake", [
            ("C0C0A000-0000-4000-8000-000000000001", "user", "Go through the review comments on PR #631 and group them"),
            ("C0C0A000-0000-4000-8000-000000000002", "assistant", "Three groups: naming, tests and docs."),
            ("C0C0A000-0000-4000-8000-000000000003", "screenshot", "/Users/ana/Desktop/flake.png"),
        ], at: now.addingTimeInterval(-60), current: true)
            + session(macB, "mac-b-1", "Triage Renovate PRs", [("C0C0B000-0000-4000-8000-000000000001", "user", "Which ones are safe?")],
                      at: now.addingTimeInterval(-9000), current: false)
            + session(macA, "mac-a-old", "Review PR #631 comments", [("C0C0A000-0000-4000-8000-000000000009", "user", "Summarise them")],
                      at: now.addingTimeInterval(-90000), current: false)
    }
}
#endif
