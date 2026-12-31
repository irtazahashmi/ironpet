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
        // Voices sealed under a key this server does not have make no new key: one that opens none of them would hide that they exist.
        // The answer is fixed here, before any read, because a read of the key can run inside a database write.
        let modelId = speechHelper != nil ? HelperDiarizer.voiceModelId : VoiceStore.currentModelId
        let holdsVoices = Self.holdsVoices(database, modelId: modelId)
        let keys = VoiceKeyProvider(key: VoiceStoreKey(store: secretStore, mayCreate: { !holdsVoices }))
        let voices = VoiceStore(database: database, key: { keys.current() }, modelId: modelId)
        voices.keyReady = { keys.isLoaded }
        voices.keyProvider = keys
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

    /// Whether `known_voices` holds a row of this embedding model. Rows of another model are left alone and do not stop a key from
    /// being made, since this server could never teach or read them.
    static func holdsVoices(_ database: Database, modelId: String) -> Bool {
        ((try? database.read { try $0.rows("SELECT 1 FROM known_voices WHERE model_id = ? LIMIT 1", [modelId]) }) ?? []).isEmpty == false
    }
}
