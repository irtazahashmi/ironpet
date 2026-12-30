import Foundation
import IronPetCore
import IronPetKit

extension HostApp {
    /// Gives a Windows or Linux host speech on its own computer: transcription, spoken replies and speaker recognition through
    /// `ironpet-speech`. Nothing runs here until a request needs it, and nothing downloads until the person asks. A host that has
    /// no helper beside it, or that is the Mac's, keeps no engine, so the voice server and "not set up" behave as before.
    func wireSpeech() {
        let helper: SpeechHelperTransport
        if let injected = settings.speechHelper {
            helper = injected
        } else {
            #if os(Windows) || os(Linux)
            guard SpeechHelper.locate() != nil else { return }
            helper = SpeechHelper(spawner: spawner)
            #else
            return
            #endif
        }
        speechHelper = helper
        let keys = VoiceKey(store: secretStore, keys: apiKeys)
        // A config that names no voice provider and a host with no voice key start on the models of this computer.
        ConfigStore.shared.hostVoiceKeyIsSet = { keys.isSet }
        let models = HostSpeechModels(helper: helper)
        api.attach(speechModels: models)
        let engine = HelperSpeechEngine(helper: helper)
        OnDeviceSpeech.shared.engine = engine
        let config = ConfigStore.shared
        api.meetings.regenerator.diarizer = HelperDiarizer(helper: helper, model: { @Sendable in
            await HelperSpeechEngine.resolve(await MainActor.run { config.config.voice.transcriptionModel }, helper: helper)
        })
    }

    /// Stops the helper with the host.
    func stopSpeech() {
        speechHelper?.shutdown()
        if speechHelper != nil { ConfigStore.shared.hostVoiceKeyIsSet = nil }
    }
}
