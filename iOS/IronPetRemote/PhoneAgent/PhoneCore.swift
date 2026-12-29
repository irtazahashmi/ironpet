import IronPetKit
import Observation

/// What the phone itself runs, whether or not a computer is paired: the agent on the phone with its database, the sync loops with each
/// paired computer, and the voice model for a phone session. One of it lives as long as the app, so the phone's sessions, inbox and
/// memory are the same behind every tab.
@MainActor
final class PhoneCore {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    let voice: VoiceModel
    /// The tool channels to the paired Macs. A Mac can list and call the phone's tools only while one is open, which is while the app is in front.
    let toolLinks: PhoneToolLinks

    init(model: AppModel, agent: StandaloneAgentModel? = nil) {
        _ = SpeechModelsModel.launchedAt
        if agent == nil {
            StandaloneAgentModel.adoptPhoneAgentConfig()
            // A phone that already has chats of its own ran on its own before this version.
            StandaloneSettings.adoptPhoneAgentSwitch(hadStandaloneData: StandaloneDatabase.existingNodeID(in: StandaloneAgentModel.defaultDirectory) != nil)
        }
        let agent = agent ?? StandaloneAgentModel()
        self.agent = agent
        // The computer tools, the tool channel and the phone agent's targets reach the server only. A leaving computer syncs and goes.
        agent.macDevices = { [weak model] in model?.server.map { [$0] } ?? [] }
        let audio = MeetingAudioSync(storage: agent.meetingAudio)
        // Read at each pass, so a limit another device set reaches the next fetch.
        audio.limit = { [database = agent.database] in database.keepRecordings.maxAge }
        audio.onFetched = { [weak agent] in Task { @MainActor in agent?.meetingsModel.reload() } }
        sync = StandaloneSync(model: model, database: agent.database, audio: audio,
                              waitingScopes: { [weak agent] in agent?.sessionChats.waitingScopes($0) ?? [] }, applied: { [weak agent] in
            agent?.refreshInboxCount()
            agent?.refreshSyncedSession()
            agent?.mergeLegacyPet()
            // A limit another device set applies to this phone's audio.
            agent?.removeExpiredAudio()
        })
        // A Mac that answers 401 to a chat has removed this phone. The pairing goes the way the sync loop's own 401 sends it.
        agent.sessionChats.onUnauthorized = { [weak sync = self.sync] pairing in Task { await sync?.revoked(deviceID: pairing.deviceID) } }
        // Local housekeeping: at launch, so meetings recorded before the setting existed are covered, and then once a day while the app runs.
        agent.removeExpiredAudio()
        Task { @MainActor [weak agent] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86400))
                agent?.removeExpiredAudio()
            }
        }
        // The tools are read at each request, so a Composio sign-in or a new calendar permission shows at once. The calls run as the phone's own agent runs them.
        let nodeID = agent.database.nodeID
        toolLinks = PhoneToolLinks(host: PhoneToolHost(tools: { [weak agent] in await agent?.makeTools() ?? [] })) { device in
            IronPetClient(endpoint: device.endpoint, token: device.token, node: nodeID).openToolChannel()
        }
        toolLinks.follow(model.server.map { [$0] } ?? [])
        // The same voice code the tabs of a computer run, with a socket that runs the speech models on this phone.
        voice = VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { [weak agent] in
            agent?.makeVoiceChannel() ?? LocalVoiceChannel(transcriber: ParakeetTranscriber(), synthesizer: nil, respond: { _ in "" })
        }, makeMic: { EngineMicSource(voiceProcessing: true) }, call: VoiceCall.controller())
        // Voice mode on the phone's own agent shows the same "IronPet is listening" Live Activity as the Mac's.
        VoiceLaunch.shared.attachActivity(to: voice)
        voice.warmUp = { [weak agent] in await agent?.warmUpVoice() }
        voice.preparing = { [weak agent] in agent?.speech.whisperPreparing ?? false }
        // After a voice message the app keeps its models loaded for the time the user chose, then lets go of them and of the microphone.
        voice.keepReady = VoiceKeepAlive(engine: MutedAudioEngine(), release: { [weak agent] in await agent?.speech.releaseModels() })
        voice.keepReadySetting = { [weak agent] in agent?.settings.voice.keepVoiceReady ?? .off }
    }
}
