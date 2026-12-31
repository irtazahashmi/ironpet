import Foundation

/// Why the on-device models cannot be used right now.
package enum OnDeviceSpeechError: LocalizedError, Equatable {
    case notSetUp
    /// No speech-to-text model is downloaded at all.
    case needsTranscriptionModel
    /// A feature that only Parakeet serves, such as live text, and Parakeet is not downloaded. `feature` starts a sentence.
    case needsParakeet(feature: String)
    /// The model the user chose is not downloaded, while another may be. `model` is its name.
    case modelNotDownloaded(model: String)
    case unsupported(String)
    case failed(String)
    /// The model itself cannot run, even on a short plain sentence. Its files are damaged or incomplete.
    case modelFailed(String)
    /// The model could not read this text; the model itself works.
    case textFailed(String)

    package var errorDescription: String? {
        switch self {
        case .notSetUp:
            return "On-device voice is not set up. Download the models in Settings (Models on a Mac, Voice on an iPhone)."
        case .needsTranscriptionModel:
            return "Voice input needs a speech-to-text model. Download Whisper Large v3 or Parakeet in Settings > Models."
        case .needsParakeet(let feature):
            return "\(feature) needs Parakeet. Download it in Settings > Models."
        case .modelNotDownloaded(let model):
            return "\(model) is not downloaded. Download it in Settings > Models."
        case .unsupported(let reason):
            return reason
        case .failed(let reason):
            return "On-device voice failed: \(reason)"
        case .textFailed(let reason):
            return "On-device voice failed: \(reason)"
        case .modelFailed(let reason):
            return "The on-device speech model cannot run: \(reason). Download it again in Settings (Models on a Mac, Voice on an iPhone)."
        }
    }
}
