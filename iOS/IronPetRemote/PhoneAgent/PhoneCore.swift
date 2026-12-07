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

    init(model: AppModel, agent: StandaloneAgentModel? = nil) {
        if agent == nil {
            StandaloneAgentModel.adoptPhoneAgentConfig()
            // A phone that already has chats of its own ran on its own before this version.
            StandaloneSettings.adoptPhoneAgentSwitch(hadStandaloneData: StandaloneDatabase.existingNodeID(in: StandaloneAgentModel.defaultDirectory) != nil)
        }
        let agent = agent ?? StandaloneAgentModel()
        self.agent = agent
        sync = StandaloneSync(model: model, database: agent.database, applied: { [weak agent] in
            agent?.refreshInboxCount()
            agent?.refreshSyncedSession()
        })
        // The same voice code the tabs of a computer run, with a socket that runs the speech models on this phone.
        voice = VoiceModel(player: ReplyPlayer(engine: AudioPlayerEngine()), openChannel: { [weak agent] in
            agent?.makeVoiceChannel() ?? LocalVoiceChannel(transcriber: ParakeetTranscriber(), synthesizer: nil, respond: { _ in "" })
        }, makeMic: { EngineMicSource(voiceProcessing: true) })
    }
}
