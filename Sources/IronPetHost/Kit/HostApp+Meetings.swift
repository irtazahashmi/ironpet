import Foundation
import IronPetCore
import IronPetKit

extension HostApp {
    /// Gives the meeting regenerator what the Mac app gives it: the host's summary agent, the cloud voice key for the transcript, and the
    /// voice store for known speakers. An uploaded or synced meeting is transcribed and summarised through it. The voice store key loads
    /// in the background and without a dialog; a locked key leaves the speakers unnamed until it is readable.
    func wireMeetings() {
        let regenerator = api.meetings.regenerator
        regenerator.spawner = spawner
        regenerator.keyCache = MeetingKeyCache(voiceKey: VoiceKey(store: secretStore, keys: apiKeys))
        let keys = VoiceKeyProvider(key: VoiceStoreKey(store: secretStore))
        let voices = VoiceStore(database: database, key: { keys.current() }, modelId: speechHelper != nil ? HelperDiarizer.voiceModelId : VoiceStore.currentModelId)
        voices.keyReady = { keys.isLoaded }
        regenerator.voiceStore = voices
        // Named voices and word terms sync to the paired devices sealed under the voice key. The key loads in the background, and the
        // catch-up logs what the log lacks once it has.
        let sync = SyncVoices(database: database, store: voices, catchUp: false)
        keys.didLoad = {
            sync.catchUp()
            Task { @MainActor in VoiceVocabulary.shared.wordList.catchUp() }
        }
        keys.warm(allowingPrompt: false)
    }
}
