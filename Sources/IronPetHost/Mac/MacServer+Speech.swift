import IronPetCore
import IronPetKit

/// The on-device speech of the Mac server. `OnDeviceSpeech.shared` is what `Transcriber` and `Synthesizer` use when the voice provider is
/// on-device, so registering the engine is enough for `/v1/voice`, dictation, voice notes, Telegram voice, and for the `tts.*` frames
/// that carry a spoken reply to a client. The server plays nothing itself.
package enum MacServerSpeech {
    /// Wires the speech models and the audio decoder into `api`, and loads the chosen transcription model in the background.
    @MainActor
    package static func attach(to api: IronPetAPI) { attach(to: api, models: .shared, config: .shared) }

    @MainActor
    package static func attach(to api: IronPetAPI, models: OnDeviceVoiceModels, config: ConfigStore) {
        // Making the models object registers the engine when both models are on disk, so voice works after a restart without Settings.
        api.attach(speechModels: MacSpeechModels(models: models))
        api.voice.transcoder = MacAudioTranscoder()
        warmUp(models: models, config: config)
    }

    /// Loads the model dictation uses, so the first dictation does not wait for it. The Swift app does the same at launch.
    @MainActor
    package static func warmUp(models: OnDeviceVoiceModels, config: ConfigStore) {
        let voice = config.config.voice
        guard voice.provider == .onDevice else { return }
        Task(priority: .utility) { @MainActor in await models.warmUp(model: voice.transcriptionModel) }
    }
}
