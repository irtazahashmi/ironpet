import CryptoKit
import Foundation
import IronPetKit

/// What the tabs talk to and where they keep things: a paired Mac, or the sample Mac of demo mode. `MainTabs` builds every model from it,
/// so the screens are the same in both and only this type knows the difference.
@MainActor
struct TabsBackend {
    let client: IronPetClient
    /// The event socket, or the demo's events.
    let events: SharedEventSource
    /// Typed chat messages go over it while it is open. Nil in the demo, which takes them over its HTTP stand-in.
    let socket: (any ChatSocket)?
    /// The sample Mac, while the demo runs.
    let demo: DemoMac?
    let assetsDirectory: URL
    let uploads: MeetingUploadQueue
    let recordings: MeetingRecordingQueue

    var isDemo: Bool { demo != nil }

    static func paired(_ device: PairedDevice) -> TabsBackend {
        let client = IronPetClient(endpoint: device.endpoint, token: device.token)
        // The Mac allows three sockets per device and five screens want events, so they share one.
        // The last event seq survives a restart of the app, so the first connection after a launch can resume too.
        let key = DefaultsResumeStore.keyPrefix + SHA256.hash(data: Data((client.token ?? "").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let connection = EventConnection(client: client, store: DefaultsResumeStore(key: key))
        return TabsBackend(client: client, events: SharedEventSource(connection), socket: connection, demo: nil, assetsDirectory: Self.assetsDirectory,
                           uploads: MeetingUploadsModel.defaultQueue(), recordings: MeetingUploadsModel.defaultRecordings())
    }

    /// Everything the demo writes goes under the sample Mac's temporary folder, which it deletes when the demo ends. The App Group's
    /// upload and recording queues are left alone, so a file shared from another app waits for the real Mac.
    static func demo(_ mac: DemoMac) -> TabsBackend {
        TabsBackend(client: mac.makeClient(), events: SharedEventSource(mac), socket: nil, demo: mac,
                    assetsDirectory: mac.folder.appendingPathComponent("assets", isDirectory: true),
                    uploads: MeetingUploadQueue(folder: mac.folder.appendingPathComponent("MeetingUploads", isDirectory: true)),
                    recordings: MeetingRecordingQueue(folder: mac.folder.appendingPathComponent("MeetingRecordings", isDirectory: true)))
    }

    /// `Application Support/assets`, where files live under their hash.
    static var assetsDirectory: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("assets", isDirectory: true)
    }

    /// Messages typed without a connection wait in a file in the app's own container until the Mac is back. The demo is never offline.
    var outbox: (any OutboxStoring)? { isDemo ? nil : FileOutboxStore.forToken(client.token) }

    /// The chat the phone saw last, shown at once before the Mac answers. The demo has nothing to remember.
    func chatCache(agentId: String? = nil) -> (any ChatCaching)? { isDemo ? nil : FileChatCache.forToken(client.token, agentId: agentId) }

    /// Face ID or the passcode before meeting and screen text shows. The demo's text is invented, so it opens without asking.
    var authenticator: any DeviceAuthenticating {
        if isDemo { return DemoUnlock() }
        #if DEBUG
        // UI tests launch with `--auto-unlock`, because a simulator cannot answer the system prompt.
        if ProcessInfo.processInfo.arguments.contains("--auto-unlock") { return AlwaysAllow() }
        #endif
        return LocalAuthenticator()
    }

    /// The phone's own agent. In the demo it keeps its key, settings and queue in memory and answers from `DemoAgentTransport`.
    func makePhoneAgent(network: NetworkHealth, onUnauthorized: @escaping () -> Void) -> PhoneAgentModel {
        guard let demo else { return PhoneAgentModel(client: client, events: events, network: network, onUnauthorized: onUnauthorized) }
        let keys = MemoryAgentKeyStore()
        try? keys.setKey("demo", for: .anthropic)
        try? keys.setKey("demo", for: .openai)
        return PhoneAgentModel(client: client, events: events, network: network, keys: keys, settings: PhoneAgentSettings(defaults: demo.defaults),
                               queue: MemoryInboxQueueStore(), transport: DemoAgentTransport(), fetcher: DemoAgentTools(), calendar: DemoAgentTools(),
                               onUnauthorized: onUnauthorized)
    }

    /// The voice model. A paired phone shares it with the Action button's intent; the demo's is its own and talks to `DemoVoiceChannel`.
    func makeVoice() -> VoiceModel {
        guard let demo else { return VoiceLaunch.shared.model(for: client) }
        #if DEBUG
        if DebugVoice.enabled { return VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { DemoVoiceChannel(mac: demo) }, makeMic: { PulseMicSource() }) }
        #endif
        return VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { DemoVoiceChannel(mac: demo) }, makeMic: { EngineMicSource(voiceProcessing: true) })
    }
}

/// Opens the demo's meeting and screen text without Face ID.
struct DemoUnlock: DeviceAuthenticating {
    func authenticate(reason: String) async -> Bool { true }
}
