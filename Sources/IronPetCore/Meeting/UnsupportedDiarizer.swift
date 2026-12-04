import Foundation
import IronPetKit

/// Finds no speakers. A regenerator or controller that is given no diarizer uses it, and the transcript stays by track.
package struct UnsupportedDiarizer: SpeakerDiarizing {
    package var platform = PlatformName.current

    package init() {}

    package func diarize(wav: URL) async throws -> ChunkDiarization {
        throw CapabilityError.unsupported(capability: "SpeakerDiarizing", platform: platform)
    }
}
