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
            app = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults)
            let mac = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: value("--preview-mac-url") ?? "https://192.168.1.20:7443")!),
                                   token: value("--preview-mac-token") ?? "ipt_preview", deviceID: "dev-a", nodeID: SessionsPreview.macA, name: "MacBook Pro")
            try? app.addPairing(mac)
            let keys = MemoryAgentKeyStore()
            if let reply = value("--preview-phone-reply") {
                // A phone that can answer: a key, a model, and a transport that replies with this text to every message.
                try? keys.setKey("preview", for: .anthropic)
                func milliseconds(_ flag: String) -> Duration { .milliseconds(value(flag).flatMap(Int.init) ?? 0) }
                let transport = PreviewReplyTransport(text: reply, hold: milliseconds("--preview-phone-hold"), wordDelay: milliseconds("--preview-phone-word-delay"))
                agent = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory, transport: transport)
                agent.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "preview")))
                _ = agent.phoneChat // makes the chat and its server, which the next two lines set up
                agent.chatServer?.sendDelay = milliseconds("--preview-phone-send-delay")
                agent.chatServer?.failSends = value("--preview-phone-fail-sends").flatMap(Int.init) ?? 0
            } else {
                agent = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory)
            }
            sync = StandaloneSync(model: app, database: agent.database)
            agent.macDevices = { [app] in app.server.map { [$0] } ?? [] }
            // The computer's pet, as a sync brought it (`--preview-mac-pet bunny:Bunny`).
            if let pet = value("--preview-mac-pet")?.split(separator: ":", maxSplits: 1).map(String.init), pet.count == 2 {
                agent.database.setPet(SyncedPet(id: pet[0], name: pet[1]))
                agent.mergeLegacyPet()
            }
            let now = Date()
            let seen = arguments.contains("--preview-mac-unreachable") ? now.addingTimeInterval(-600) : now
            try? agent.database.peers.recordSuccess(SyncPeerRecord(nodeID: SessionsPreview.macA, name: "MacBook Pro", kind: .mac, direction: .outbound,
                                                                   deviceID: "dev-a"), at: seen)
            if arguments.contains("--preview-pairing-summary") { SessionsPreview.seedPairingSummary(in: agent) }
            agent.chats.save(StoredConversation(id: "phone-1", updated: now.addingTimeInterval(-5400),
                                                messages: [.init(role: .user, text: "Plan the coupon campaign"), .init(role: .assistant, text: "Here is a plan.")]))
            // A chat to open on, as a UI test lays it out: lines as `{"id", "kind", "text"}`, where an id is a UUID.
            if let json = value("--preview-phone-items"), let data = json.data(using: .utf8),
               let lines = (try? JSONSerialization.jsonObject(with: data)) as? [[String: String]] {
                let roles: [String: StoredChatMessage.Role] = ["user": .user, "assistant": .assistant, "tool": .tool, "error": .error]
                let messages = lines.compactMap { line -> StoredChatMessage? in
                    guard let id = line["id"], let role = line["kind"].flatMap({ roles[$0] }), let text = line["text"] else { return nil }
                    return StoredChatMessage(id: id, role: role, text: text)
                }
                agent.chats.save(StoredConversation(id: "phone-open", updated: now, messages: messages))
                agent.open(sessionID: "phone-open")
            }
            if arguments.contains("--preview-meetings") { SessionsPreview.seedMeetings(in: agent, now: now) }
            _ = try? agent.database.apply(SessionsPreview.changes(now: now))
            sync.follow(app.syncDevices)
            voice = VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: {
                LocalVoiceChannel(transcriber: ParakeetTranscriber(), synthesizer: nil, respond: { _ in "" })
            }, makeMic: { EngineMicSource(voiceProcessing: true) })
        }
    }

    /// Answers every request of the phone's agent with one Anthropic text stream. It can wait first (`hold`), and send the text a
    /// word at a time with a pause between the words (`wordDelay`), so a UI test sees the reply grow or a turn that is still working.
    private struct PreviewReplyTransport: AgentTransport {
        let text: String
        var hold: Duration = .zero
        var wordDelay: Duration = .zero

        private func line(_ text: String) -> String {
            let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            return #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(escaped)"}}"#
        }

        func lines(for request: AgentHTTPRequest) -> AsyncThrowingStream<String, Error> {
            let head = [
                #"data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"preview","stop_reason":null}}"#, "",
                #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#, "",
            ]
            let tail = [
                #"data: {"type":"content_block_stop","index":0}"#, "",
                #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}"#, "",
                #"data: {"type":"message_stop"}"#, "",
            ]
            let pieces = wordDelay > .zero ? text.split(separator: " ", omittingEmptySubsequences: false).map { String($0) + " " } : [text]
            let hold = hold, wordDelay = wordDelay
            return AsyncThrowingStream { continuation in
                let task = Task {
                    if hold > .zero { try? await Task.sleep(for: hold) }
                    for line in head { continuation.yield(line) }
                    for piece in pieces {
                        if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
                        continuation.yield(line(piece)); continuation.yield("")
                        if wordDelay > .zero { try? await Task.sleep(for: wordDelay) }
                    }
                    for line in tail { continuation.yield(line) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    var body: some View {
        let seeded = Self.seeded
        if ProcessInfo.processInfo.arguments.contains("--preview-settings") {
            // Settings of a phone paired with a computer.
            NavigationStack { PhoneOwnSettingsView(app: seeded.app, agent: seeded.agent, sync: seeded.sync) }
        } else if ProcessInfo.processInfo.arguments.contains("--preview-meeting-detail") {
            // The page of "Release planning", with its notes. Needs `--preview-meetings` for the sample meetings.
            NavigationStack { StandaloneMeetingDetail(model: seeded.agent.meetingsModel, meetingID: "synced-1") }
        } else if ProcessInfo.processInfo.arguments.contains("--preview-meetings") {
            // The Meetings screen on its own, with the sample meetings of `seedMeetings`.
            NavigationStack { StandaloneMeetingsView(agent: seeded.agent, sync: seeded.sync) }
                .onAppear {
                    if ProcessInfo.processInfo.arguments.contains("--preview-meeting-recording") {
                        seeded.agent.meetingRecorder.loadPreview(notes: "- ship Friday, not Monday\n- ask Ana about pricing")
                    }
                }
        } else if ProcessInfo.processInfo.arguments.contains("--preview-pairing-summary") {
            // The sheet after a first sync with the MacBook Pro, with sample counts.
            StandaloneContent(agent: seeded.agent, voice: seeded.voice, sync: seeded.sync).pairingSummarySheet(seeded.sync)
        } else {
            StandaloneContent(agent: seeded.agent, voice: seeded.voice, sync: seeded.sync)
                .environment(\.macBackground, MacBackground(id: Self.argument("--preview-background") ?? ChatBackgrounds.defaultID))
        }
    }

    /// The value after `name` on the command line, for a UI test that picks the chat background.
    private static func argument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    /// The first sync with Mac A brought 18 inbox items and the like, and merged the pet and two pages.
    @MainActor fileprivate static func seedPairingSummary(in agent: StandaloneAgentModel) {
        agent.database.peers.openSummary(nodeID: macA)
        agent.database.peers.addToSummary(SyncSummary(added: ["inbox": 18, "chats": 6, "pages": 9, "facts": 41, "meetings": 3],
                                                      merged: .init(pet: true, pages: 2, automations: 1)), nodeID: macA)
    }

    /// A string as JSON text, as the change log holds a value.
    private static func json(_ text: String) -> String {
        (try? JSONEncoder().encode(text)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    /// Two meetings the MacBook Pro recorded, as the records sync wrote them (sync step 7c): the audio of "Release planning" has
    /// arrived (a made-up 95 seconds), the audio of "Design review" has not.
    fileprivate static func seedMeetings(in agent: StandaloneAgentModel, now: Date) {
        let arrived = "meeting_00000000a001", waiting = "meeting_00000000a002"
        func synced(_ id: String, ref: String, title: String, summary: String, ago: TimeInterval) -> LocalMeeting {
            LocalMeeting(id: id, startedAt: now.addingTimeInterval(-ago), duration: 95, lines: [], speakers: [], summary: summary, recorder: macA, ref: ref,
                         title: title, syncedTranscript: "# Meeting\n[10:30:05] Me: Shall we ship on Friday?\n[10:31:40] Them: Yes.\n")
        }
        agent.meetings.save(synced("synced-1", ref: arrived, title: "Release planning", summary: "Ship on Friday.", ago: 3600))
        agent.meetings.setNotes(id: "synced-1", "- ship Friday, not Monday\n- ask Ana about pricing")
        agent.meetings.save(synced("synced-2", ref: waiting, title: "Design review", summary: "Keep Settings in its own window.", ago: 90_000))
        let speech: [Int16] = (0..<WAV.sampleRate * 95).map { index in
            let frequency: Double = 180 + Double(index % 16_000) / 80
            let phase: Double = Double(index) * 2 * Double.pi * frequency / 16_000
            return Int16(sin(phase) * 6000)
        }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("preview-meeting-\(UUID().uuidString).wav")
        try? WAV.encode(speech).write(to: wav)
        try? FileManager.default.createDirectory(at: agent.meetingAudio.url(ref: arrived).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? AACMeetingAudio().encode(groups: [[wav]], to: agent.meetingAudio.url(ref: arrived))
        try? FileManager.default.removeItem(at: wav)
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
