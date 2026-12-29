import Foundation
import IronPetCore

/// Live transcription for the desktop agent: Parakeet v3, the copy that voice already loaded. Each call decodes the whole clip, which
/// takes about 40 ms for a short one, so a later word can still correct an earlier one.
package struct LiveParakeet: DesktopLiveTranscribing {
    package init() {}

    package func transcribe(_ samples: [Float]) async throws -> String {
        guard let engine = OnDeviceSpeech.shared.engine as? FluidSpeechEngine else { return "" }
        return try await engine.transcribeLive(samples: samples)
    }
}
